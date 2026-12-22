import AVFoundation
import CoreVideo
import Foundation

// Prova reale su macOS: AVPlayer + il proxy dell'app sulle fixture SAMPLE-AES.
// Confronta i colori delle barre SMPTE in entrambe le metà (chiave 1 e chiave 2);
// il controllo negativo con chiavi errate NON deve dare l'immagine giusta.

let kids = ["0f0e0d0c0b0a09080706050403020100", "1f1e1d1c1b1a19181716151413121110"]
let keys = ["00112233445566778899aabbccddeeff", "ffeeddccbbaa99887766554433221100"]

/// Le 7 barre superiori hanno luma decrescente (bianco → blu).
func looksLikeBars(_ buffer: CVPixelBuffer) -> Bool {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
    let stride = CVPixelBufferGetBytesPerRow(buffer)
    let bytes = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
    let expected: [[Double]] = [[180, 180, 180], [180, 180, 16], [16, 180, 180], [16, 180, 16], [180, 16, 180], [180, 16, 16], [16, 16, 180]]
    var worst = 0.0
    for bar in 0 ..< 7 {
        var sum = [0.0, 0.0, 0.0], count = 0.0
        let center = width * (2 * bar + 1) / 14
        for y in height / 6 ..< height / 2 {
            for x in center - width / 40 ..< center + width / 40 {
                let pixel = bytes + y * stride + x * 4
                for channel in 0 ..< 3 { sum[channel] += Double(pixel[2 - channel]) }
                count += 1
            }
        }
        for channel in 0 ..< 3 { worst = max(worst, abs(sum[channel] / count - expected[bar][channel])) }
    }
    print("    scarto colore massimo: \(Int(worst))")
    return worst < 50
}

@MainActor
func play(_ name: String, port: String, ring: HLSKeyRing) async -> (good: [Bool], reached: Double) {
    let config = HLSConfig(keys: ring, ivOverride: nil, userAgent: "FixtureUA/1.0")
    let session = HLSProxySession(upstreamURL: URL(string: "http://127.0.0.1:\(port)/\(name)")!, config: config)
    guard let url = try? await session.start() else { return ([], 0) }
    let item = HLSPlayback.makeItem(url: url, userAgent: config.userAgent)
    let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    item.add(output)
    let player = AVPlayer(playerItem: item)
    player.isMuted = true
    player.play()
    var good: [Bool] = []
    var targets = [2.0, 9.0]
    let deadline = Date().addingTimeInterval(45)
    while Date() < deadline, let target = targets.first, item.status != .failed {
        try? await Task.sleep(nanoseconds: 100_000_000)
        let time = item.currentTime()
        if time.seconds >= target, let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
            good.append(looksLikeBars(buffer))
            targets.removeFirst()
        }
    }
    let reached = item.currentTime().seconds
    let audio = item.tracks.contains { $0.assetTrack?.mediaType == .audio }
    print("  \(name): stato \(item.status.rawValue), tempo \(reached), audio \(audio), quadri buoni \(good)")
    if let error = item.error { print("  errore: \(error)") }
    for event in item.errorLog()?.events ?? [] { print("  log: \(event.errorStatusCode) \(event.errorComment ?? "")") }
    if let issue = await session.currentStatus().issue { print("  avviso: \(issue)") }
    player.replaceCurrentItem(with: nil)
    await session.stop()
    return (good, reached)
}

@main
struct Main {
    static func main() async {
        let port = CommandLine.arguments[1]
        var right = HLSKeyRing(), wrong = HLSKeyRing()
        for index in 0 ..< 2 {
            right.add(kid: kids[index], key: keys[index])
            wrong.add(kid: kids[index], key: String(repeating: "42", count: 16))
        }
        var ok = true
        for name in ["master.m3u8", "master_aac.m3u8"] {
            print("chiavi giuste, \(name)")
            ok = await play(name, port: port, ring: right).good == [true, true] && ok
        }
        print("controllo negativo: chiavi errate")
        ok = await !play("master.m3u8", port: port, ring: wrong).good.contains(true) && ok
        print(ok ? "TUTTO OK" : "FALLITO")
        exit(ok ? 0 : 1)
    }
}
