import CoreMedia
import KSPlayer
import SwiftUI

/// Una voce del menu «Qualità» (una Representation video del manifest).
struct QualityOption: Identifiable, Equatable {
    let id: Int32
    let bitRate: Int64
    let height: Int32
    let isCurrent: Bool
    let label: String
    let shortLabel: String

    init(track: MediaPlayerTrack) {
        id = track.trackID
        bitRate = track.bitRate
        height = PlaybackOptions.height(of: track)
        isCurrent = track.isEnabled
        let resolution = height > 0 ? "\(height)p" : "Video \(track.trackID)"
        var label = resolution
        if bitRate > 0 {
            label += String(format: " · %.1f Mbps", Double(bitRate) / 1_000_000)
        }
        if !PlaybackOptions.isH264(track) {
            let codec = ((track as? FFmpegAssetTrack)?.codecName ?? track.name).uppercased()
            label += " · \(codec)"
        }
        self.label = label
        shortLabel = resolution
    }
}

/// Menu con TUTTE le qualità video del manifest, dalla più alta alla più bassa.
/// La scelta la gestisce PlayerScreen.selectQuality (VOD: select nativo,
/// live: riapertura allo stesso ritardo). Si aggiorna 1×/s: le tracce
/// esistono solo dopo l'apertura dello stream.
struct QualityMenu: View {
    let coordinator: KSVideoPlayer.Coordinator
    let onSelect: @MainActor (Int64) -> Void

    @State private var options: [QualityOption] = []
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        Menu {
            ForEach(options) { option in
                Button {
                    onSelect(option.bitRate)
                } label: {
                    if option.isCurrent {
                        Label(option.label, systemImage: "checkmark")
                    } else {
                        Text(option.label)
                    }
                }
            }
        } label: {
            Text(options.first { $0.isCurrent }?.shortLabel ?? "Qualità")
                .font(.system(.footnote, design: .rounded).weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Capsule().stroke(Color.white.opacity(0.5)))
        }
        .disabled(options.isEmpty)
        .onReceive(timer) { _ in
            refresh()
        }
    }

    @MainActor
    private func refresh() {
        guard let tracks = coordinator.playerLayer?.player.tracks(mediaType: .video) else {
            return
        }
        let fresh = tracks.map { QualityOption(track: $0) }.sorted {
            ($0.height, $0.bitRate) > ($1.height, $1.bitRate)
        }
        if fresh != options {
            options = fresh
        }
    }
}
