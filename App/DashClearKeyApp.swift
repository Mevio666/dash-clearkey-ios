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
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
