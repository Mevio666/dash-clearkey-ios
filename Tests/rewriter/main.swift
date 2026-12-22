import Foundation

// Test di HLSRewriter/HLSKeyRing (solo Foundation).
// swiftc App/ClearKeyParser.swift App/HLSRewriter.swift Tests/rewriter/main.swift -o /tmp/t && /tmp/t

var failures = 0
func check(_ condition: Bool, _ name: String) {
    print(condition ? "ok   \(name)" : "FAIL \(name)")
    if !condition { failures += 1 }
}

let base = URL(string: "https://cdn.example/live/ch/stream.m3u8?p=tv")!
let kid = "0f0e0d0c0b0a09080706050403020100"
func rewriter(iv: String? = nil) -> HLSRewriter {
    HLSRewriter(ivOverride: iv, playlistURL: { "local:" + $0.absoluteString }, keyURL: { "key:" + ($0 ?? "none") })
}
func media(_ body: String, iv: String? = nil) throws -> HLSRewriter.Output {
    try rewriter(iv: iv).rewrite("#EXTM3U\r\n#EXT-X-VERSION:3\r\n" + body, baseURL: base)
}
let fairPlay = "KEYFORMAT=\"com.apple.streamingkeydelivery\",KEYFORMATVERSIONS=\"1\""

let live = try media("#EXT-X-MEDIA-SEQUENCE:7\r\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://?contentId=247Ch&keyId=\(kid)\",\(fairPlay),IV=0xA30FE123ECBF1BE323A775A119C553BC\r\n#EXTINF:1.92,\r\nseg/1.ts\r\n")
check(live.text.contains("#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"key:\(kid.uppercased())\",KEYFORMAT=\"identity\",IV=0xA30FE123ECBF1BE323A775A119C553BC\n"), "FairPlay → identity con IV")
check(live.text.contains("\nhttps://cdn.example/live/ch/seg/1.ts\n"), "segmento assoluto")
check(live.text.contains("#EXT-X-VERSION:5\n") && live.isLive && !live.missingIV, "versione, live")

let wrapped = try media("#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://https://lic.example/v1/license?contentId=a,b&keyId=0f0e0d0c-0b0a-0908-0706-050403020100\",\(fairPlay)\n#EXTINF:2,\na.aac\n#EXT-X-ENDLIST")
check(wrapped.text.contains("key:\(kid.uppercased())") && wrapped.missingIV && !wrapped.isLive, "URL licenza nello skd, IV mancante")
check(try media("#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://x\",\(fairPlay)\n#EXTINF:2,\na.ts", iv: String(repeating: "A", count: 32)).text.contains("URI=\"key:none\",KEYFORMAT=\"identity\",IV=0xAAAA"), "IV dell'utente, KID assente")

let json = Data(#"{"KeyId":"Dw4NDAsKCQgHBgUEAwIBAA==","IV":"ow/hI+y/G+Mjp3WhGcVTvA=="}"#.utf8).base64EncodedString()
let fromJSON = try media("#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://\(json)\",\(fairPlay)\n#EXTINF:2,\na.ts").text
check(fromJSON.contains("key:\(kid.uppercased())") && fromJSON.contains("IV=0xA30FE123ECBF1BE323A775A119C553BC"), "skd base64 JSON")

let multi = try media("#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://a\",\(fairPlay),IV=0x1\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"data:text/plain;base64,AAAA\",KEYID=0x\(kid),KEYFORMAT=\"urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed\"\n#EXT-X-MAP:URI=\"init.mp4\"\n#EXTINF:2,\na.m4s\n#EXT-X-KEY:METHOD=NONE\n#EXTINF:2,\nb.m4s").text
check(multi.components(separatedBy: "#EXT-X-KEY:METHOD=SAMPLE-AES").count == 2 && multi.contains("key:\(kid.uppercased())"), "più DRM → una sola chiave")
check(multi.contains("IV=0x00000000000000000000000000000001"), "IV corto completato")
check(multi.contains("#EXT-X-MAP:URI=\"https://cdn.example/live/ch/init.mp4\"") && multi.contains("#EXT-X-KEY:METHOD=NONE"), "MAP e METHOD=NONE")

check(try media("#EXT-X-KEY:METHOD=AES-128,URI=\"k.bin\"\n#EXTINF:2,\na.ts").text.contains("METHOD=AES-128,URI=\"https://cdn.example/live/ch/k.bin\""), "AES-128 invariato")
check((try? media("#EXT-X-KEY:METHOD=SAMPLE-AES-CTR,URI=\"skd://a\"\n#EXTINF:2,\na.m4s")) == nil, "CTR rifiutato")
check((try? rewriter().rewrite("<html>", baseURL: base)) == nil, "HTML rifiutato")

let master = try rewriter().rewrite("#EXTM3U\n#EXT-X-SESSION-KEY:METHOD=SAMPLE-AES,URI=\"skd://a\"\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a\",NAME=\"Ita, stereo\",URI=\"a.m3u8\"\n#EXT-X-STREAM-INF:BANDWIDTH=2000,RESOLUTION=1280x720,CODECS=\"avc1,mp4a\"\nv.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=2000,RESOLUTION=1280x720\nv.m3u8", baseURL: base)
check(!master.text.contains("SESSION-KEY") && master.text.contains("\nlocal:https://cdn.example/live/ch/v.m3u8\n"), "master: SESSION-KEY tolto, varianti locali")
check(master.text.contains("NAME=\"Ita, stereo\",URI=\"local:https://cdn.example/live/ch/a.m3u8\""), "master: audio locale")
check(master.variants == [HLSVariant(bandwidth: 2000, height: 720)], "master: varianti")

var ring = HLSKeyRing()
check(ring.add(kid: kid, key: String(repeating: "11", count: 16)) && ring.key(forKID: kid.uppercased())?.count == 16, "chiave per KID")
check(ring.key(forKID: "FF") == nil && ring.key(forKID: nil) != nil, "KID diverso rifiutato")
check(ring.add(lines: "\(kid):\(kid)\n\nerrata") == "errata", "righe KID:KEY")

print(failures == 0 ? "TUTTO OK" : "\(failures) FALLITI")
exit(failures == 0 ? 0 : 1)
