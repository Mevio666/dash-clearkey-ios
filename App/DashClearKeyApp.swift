import KSPlayer
import SwiftUI

@main
struct DashClearKeyApp: App {
    init() {
        // Usa il motore FFmpeg (KSMEPlayer) fin da subito: KSAVPlayer/AVPlayer
        // non è in grado di aprire manifest DASH né di gestire il ClearKey.
        // KSMEPlayer legge l'MPD con il demuxer DASH di FFmpeg, decifra i
        // segmenti CENC/CBCS con la chiave fornita e decodifica via VideoToolbox.
        KSOptions.firstPlayerType = KSMEPlayer.self

        // ─── FIX lag video / frame droppati / A-V scollegati ───
        // MetalPlayView presenta AL MASSIMO UN frame per tick del CADisplayLink.
        // Con preferredFrame = true (default) KSPlayer abbassa il display link a
        // preferredFrameRateRange(min: fps, max: 2·fps, preferred: fps): con
        // contenuti a 30 fps su iPhone 60 Hz → 30 Hz, a 24/25 fps su ProMotion
        // → 24/25 Hz. Zero margine: ogni tick perso sul main thread lascia un
        // frame indietro rispetto al clock audio e videoClockSync inizia a
        // droppare/flushare (video in ritardo, audio intatto).
        // Con false il display link resta alla frequenza nativa del pannello
        // (60/120 Hz): ≥ 2 tick per frame, un tick perso viene assorbito.
        KSOptions.preferredFrame = false
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
