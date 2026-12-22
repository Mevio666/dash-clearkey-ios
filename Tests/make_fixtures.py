#!/usr/bin/env python3
"""Crea in Tests/fixtures/ un piccolo HLS SAMPLE-AES sintetico, segnalato come
FairPlay (skd://) ma con chiavi di prova note. Cifratura scritta da zero dalla
specifica Apple "MPEG-2 Stream Encryption Format for HTTP Live Streaming".

  master.m3u8       audio in MPEG-TS     master_aac.m3u8   audio AAC packed (ID3)
Le chiavi ruotano a metà. Richiede ffmpeg (libx264, aac) e `cryptography`.
"""
import pathlib, re, subprocess, tempfile
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

OUT = pathlib.Path(__file__).parent / "fixtures"
KEYS = [  # (KID, KEY, IV)
    ("0f0e0d0c0b0a09080706050403020100", "00112233445566778899aabbccddeeff", "a30fe123ecbf1be323a775a119c553bc"),
    ("1f1e1d1c1b1a19181716151413121110", "ffeeddccbbaa99887766554433221100", "0123456789abcdef0123456789abcdef"),
]
SECONDS, COUNT = 2, 6


def cbc(data, key, iv):
    enc = Cipher(algorithms.AES(key), modes.CBC(iv)).encryptor()
    return enc.update(data) + enc.finalize()


def add_epb(nal):
    out, zeros = bytearray(), 0
    for b in nal:
        if zeros >= 2 and b <= 3:
            out.append(3)
            zeros = 0
        out.append(b)
        zeros = zeros + 1 if b == 0 else 0
    return bytes(out)


def encrypt_nal(nal, key, iv):
    if nal[0] & 31 not in (1, 5) or len(nal) <= 48:
        return nal
    data, spots, pos = bytearray(nal), [], 32
    while pos < len(data):
        if len(data) - pos > 16:
            spots.append(pos)
            pos += 16
        pos += min(144, len(data) - pos)
    cipher = cbc(b"".join(bytes(data[p:p + 16]) for p in spots), key, iv)
    for i, p in enumerate(spots):
        data[p:p + 16] = cipher[i * 16:i * 16 + 16]
    return add_epb(data)


def encrypt_h264(es, key, iv):
    out, starts = bytearray(), [m.start() for m in re.finditer(b"\0\0\1", es)]
    out += es[:starts[0]]
    for i, s in enumerate(starts):
        end = starts[i + 1] if i + 1 < len(starts) else len(es)
        nal = es[s + 3:end]
        body = nal.rstrip(b"\0")  # zeri del prossimo start code a 4 byte
        out += b"\0\0\1" + encrypt_nal(body, key, iv) + nal[len(body):]
    return bytes(out)


def encrypt_aac(es, key, iv):
    out, pos = bytearray(es), 0
    while pos + 7 <= len(es):
        assert es[pos] == 0xFF and es[pos + 1] & 0xF0 == 0xF0
        size = (es[pos + 3] & 3) << 11 | es[pos + 4] << 3 | es[pos + 5] >> 5
        start = pos + (7 if es[pos + 1] & 1 else 9) + 16
        length = max(0, pos + size - start) // 16 * 16
        if length:
            out[start:start + length] = cbc(es[start:start + length], key, iv)
        pos += size
    return bytes(out)


def audio_setup(adts):
    obj, rate = (adts[2] >> 6) + 1, adts[2] >> 2 & 15
    chan = (adts[2] & 1) << 2 | adts[3] >> 6
    asc = (obj << 11 | rate << 7 | chan << 3).to_bytes(2, "big")
    return b"zaac" + b"\0\0" + b"\1" + bytes([len(asc)]) + asc


def crc32(data):
    crc = 0xFFFFFFFF
    for b in data:
        crc ^= b << 24
        for _ in range(8):
            crc = (crc << 1 ^ (0x04C11DB7 if crc & 0x80000000 else 0)) & 0xFFFFFFFF
    return crc.to_bytes(4, "big")


def packets(ts):
    for i in range(0, len(ts), 188):
        p = ts[i:i + 188]
        start = 4 + (1 + p[4] if p[3] & 0x20 else 0)
        yield p, (p[1] & 31) << 8 | p[2], bool(p[1] & 0x40), p[start:] if p[3] & 0x10 else b""


def encrypt_ts(ts, key, iv):
    """Cifra i PES e ricostruisce i pacchetti TS (PCR conservato)."""
    pmt_pid, streams = None, {}
    for _, pid, pusi, load in packets(ts):
        if pid == 0 and pusi:
            pmt_pid = (load[11] & 31) << 8 | load[12]
        elif pid == pmt_pid and pusi and not streams:
            sec = load[1:]
            end, pos = 3 + ((sec[1] & 15) << 8 | sec[2]) - 4, 12 + ((sec[10] & 15) << 8 | sec[11])
            while pos < end:
                streams[(sec[pos + 1] & 31) << 8 | sec[pos + 2]] = sec[pos]
                pos += 5 + ((sec[pos + 3] & 15) << 8 | sec[pos + 4])
    pes, order = {}, []
    for p, pid, pusi, load in packets(ts):
        if pid in streams:
            if pusi:
                has_pcr = p[3] & 0x20 and p[4] and p[5] & 0x10
                pes[pid] = [pid, p[5:12] if has_pcr else b"", bytearray()]
                order.append(pes[pid])
            pes[pid][2] += load
    counters, out = {}, bytearray()

    def packet(pid, pusi, payload, adaptation=None):
        cc = counters[pid] = (counters.get(pid, -1) + 1) & 15
        room = 184 - len(payload)
        if adaptation is not None or room:
            body = adaptation or b""
            if room == 1:
                field = b"\0"
            else:
                body = body or b"\0"
                field = bytes([room - 1]) + body + b"\xff" * (room - 1 - len(body))
            return bytes([0x47, pusi << 6 | pid >> 8, pid & 255, 0x30 | cc]) + field + payload
        return bytes([0x47, pusi << 6 | pid >> 8, pid & 255, 0x10 | cc]) + payload

    section_loop, setup = b"", None
    for pid, kind in streams.items():
        if kind == 0x1B:
            desc = b"\x0f\x04zavc"
            section_loop += bytes([0xDB, 0xE0 | pid >> 8, pid & 255, 0xF0, len(desc)]) + desc
        else:
            first = next(bytes(b) for q, _, b in order if q == pid)
            setup = audio_setup(first[9 + first[8]:])
            reg = b"apad" + setup
            desc = b"\x0f\x04aacd" + bytes([5, len(reg)]) + reg
            section_loop += bytes([0xCF, 0xE0 | pid >> 8, pid & 255, 0xF0, len(desc)]) + desc
    pcr = next(iter(streams))
    sec = b"\0\1\xc1\0\0" + bytes([0xE0 | pcr >> 8, pcr & 255, 0xF0, 0]) + section_loop
    sec = b"\2" + (0xB000 | len(sec) + 4).to_bytes(2, "big") + sec
    pat = b"\0\xb0\x0d\0\1\xc1\0\0\0\1" + bytes([0xE0 | pmt_pid >> 8, pmt_pid & 255])
    for pid, s in ((0, pat), (pmt_pid, sec)):
        out += packet(pid, 1, (b"\0" + s + crc32(s)).ljust(184, b"\xff"))
    for pid, pcr_field, data in order:
        data = bytes(data)
        head = 9 + data[8]
        video = streams[pid] == 0x1B
        es = (encrypt_h264 if video else encrypt_aac)(data[head:], key, iv)
        size = 0 if video else head - 6 + len(es)
        data = data[:4] + size.to_bytes(2, "big") + data[6:head] + es
        first = True
        while data:
            field = pcr_field if first and pcr_field else None
            room = 184 - (1 + len(field) if field else 0)
            out += packet(pid, first, data[:room], field)
            data, first = data[room:], False
    return bytes(out)


def packed_aac(adts, pts, key, iv):
    def priv(owner, value):
        body = owner + b"\0" + value
        return b"PRIV" + len(body).to_bytes(4, "big") + b"\0\0" + body
    frames = priv(b"com.apple.streaming.transportStreamTimestamp", pts.to_bytes(8, "big"))
    frames += priv(b"com.apple.streaming.audioDescription", audio_setup(adts))
    n = len(frames)
    size = bytes([n >> 21 & 127, n >> 14 & 127, n >> 7 & 127, n & 127])
    return b"ID3\4\0\0" + size + frames + encrypt_aac(adts, key, iv)


def first_pts(ts):
    for _, _, pusi, load in packets(ts):
        if pusi and load[:3] == b"\0\0\1":
            b = load[9:14]
            return (b[0] >> 1 & 7) << 30 | b[1] << 22 | (b[2] >> 1) << 15 | b[3] << 7 | b[4] >> 1


def playlist(names):
    lines = ["#EXTM3U", "#EXT-X-VERSION:5", f"#EXT-X-TARGETDURATION:{SECONDS + 1}",
             "#EXT-X-MEDIA-SEQUENCE:0", "#EXT-X-PLAYLIST-TYPE:VOD"]
    for i, name in enumerate(names):
        if i % (COUNT // 2) == 0:
            kid, _, iv = KEYS[i // (COUNT // 2)]
            lines.append(f'#EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://?contentId=demo&keyId={kid}",'
                         f'KEYFORMAT="com.apple.streamingkeydelivery",KEYFORMATVERSIONS="1",IV=0x{iv}')
        lines += [f"#EXTINF:{SECONDS:.4f},", name]
    return "\n".join(lines + ["#EXT-X-ENDLIST", ""])


def main():
    OUT.mkdir(exist_ok=True)
    for old in OUT.iterdir():
        old.unlink()
    with tempfile.TemporaryDirectory() as tmp:
        tmp = pathlib.Path(tmp)
        total = SECONDS * COUNT
        hls = ["-f", "hls", "-hls_time", str(SECONDS), "-hls_list_size", "0", "-hls_segment_filename"]
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i",
                        f"smptebars=s=320x180:r=25:d={total},noise=alls=14:allf=t,format=yuv420p", "-c:v", "libx264",
                        "-profile:v", "main", "-b:v", "220k", "-maxrate", "260k", "-bufsize", "260k", "-g", "50",
                        "-keyint_min", "50", "-sc_threshold", "0", *hls, tmp / "v%d.ts", tmp / "v.m3u8"], check=True)
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", f"sine=440:r=48000:d={total}",
                        "-c:a", "aac", "-b:a", "64k", "-ac", "2", *hls, tmp / "a%d.ts", tmp / "a.m3u8"], check=True)
        for i in range(COUNT):
            _, key, iv = (bytes.fromhex(x) for x in KEYS[i // (COUNT // 2)])
            for kind in "va":
                (OUT / f"{kind}{i}.ts").write_bytes(encrypt_ts((tmp / f"{kind}{i}.ts").read_bytes(), key, iv))
            raw = (tmp / f"a{i}.ts").read_bytes()
            adts = subprocess.run(["ffmpeg", "-v", "error", "-i", tmp / f"a{i}.ts", "-c", "copy", "-f", "adts", "-"],
                                  check=True, capture_output=True).stdout
            (OUT / f"p{i}.aac").write_bytes(packed_aac(adts, first_pts(raw), key, iv))
    for kind, ext in (("v", "ts"), ("a", "ts"), ("p", "aac")):
        (OUT / f"{kind}.m3u8").write_text(playlist([f"{kind}{i}.{ext}" for i in range(COUNT)]))
    for name, audio in (("master", "a"), ("master_aac", "p")):
        (OUT / f"{name}.m3u8").write_text(
            '#EXTM3U\n#EXT-X-VERSION:5\n'
            f'#EXT-X-SESSION-KEY:METHOD=SAMPLE-AES,URI="skd://?keyId={KEYS[0][0]}",KEYFORMAT="com.apple.streamingkeydelivery",KEYFORMATVERSIONS="1"\n'
            f'#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Audio",DEFAULT=YES,AUTOSELECT=YES,URI="{audio}.m3u8"\n'
            '#EXT-X-STREAM-INF:BANDWIDTH=450000,CODECS="avc1.4d400d,mp4a.40.2",RESOLUTION=320x180,FRAME-RATE=25,AUDIO="aud"\nv.m3u8\n')


if __name__ == "__main__":
    main()
