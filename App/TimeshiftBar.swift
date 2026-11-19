import KSPlayer
import SwiftUI

// MARK: - Modello del timeshift live

/// Posizione nella finestra di timeshift del manifest live (timeShiftBufferDepth).
/// Tempi in secondi di media (stessa scala della SegmentTimeline):
///   windowStart … liveEdge  = finestra disponibile sulla CDN (es. 2 ore)
///   position                = inizio dell'apertura corrente + tempo riprodotto
/// FFmpeg 6.1 non può fare seek sui live: spostarsi = riaprire lo stream con un
/// altro ritardo dal live (LiveDashSession.beginOpen), vedi PlayerScreen.reopen.
@MainActor
final class LiveTimeshiftModel: ObservableObject {
    let handle: LiveStreamHandle

    @Published private(set) var windowStart: Double = 0
    @Published private(set) var liveEdge: Double = 0
    @Published private(set) var position: Double?
    @Published private(set) var minDelay: Double = 12
    @Published private(set) var segmentSeconds: Double = 4

    /// Ritardo richiesto mentre la nuova apertura non è ancora partita.
    private var pendingDelay: Double?
    private var expectedGeneration: Int

    init(handle: LiveStreamHandle) {
        self.handle = handle
        expectedGeneration = handle.initialGeneration
    }

    /// Ampiezza della finestra (secondi).
    var span: Double {
        max(1, liveEdge - windowStart)
    }

    /// Secondi dietro il live.
    var delay: Double? {
        if let pendingDelay {
            return pendingDelay
        }
        return position.map { max(0, liveEdge - $0) }
    }

    var isAtLive: Bool {
        guard let delay else {
            return true
        }
        return delay <= minDelay + segmentSeconds + 1
    }

    func prepareForReopen(delay: Double?) {
        pendingDelay = delay ?? minDelay
        position = nil
    }

    func didBeginOpen(generation: Int) {
        expectedGeneration = generation
    }

    func refresh(playbackTime: TimeInterval?) async {
        let snapshot = await handle.session.snapshot()
        windowStart = snapshot.windowStart
        liveEdge = snapshot.liveEdge
        minDelay = snapshot.minDelay
        segmentSeconds = snapshot.segmentSeconds
        guard snapshot.generation >= expectedGeneration, let openStart = snapshot.openStart else {
            return
        }
        position = openStart + max(0, playbackTime ?? 0)
        pendingDelay = nil
    }
}

// MARK: - Barra timeshift (unica timebar per i live con timeshift)

/// Mostrata solo se il manifest è dinamico e ha timeShiftBufferDepth ≥ 60 s.
/// La timebar integrata di KSPlayer sui live mostra solo "Live Streaming"
/// (stream non seekable), quindi qui non c'è duplicato.
struct TimeshiftBar: View {
    @ObservedObject var model: LiveTimeshiftModel
    let coordinator: KSVideoPlayer.Coordinator
    /// Ritardo dal live desiderato in secondi; nil = torna al live.
    let onSeek: @MainActor (Double?) -> Void

    @State private var dragValue: Double?
    private let timer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.white)
                .frame(minWidth: 72, alignment: .leading)

            Slider(
                value: Binding(
                    get: { dragValue ?? currentValue },
                    set: { dragValue = $0 }
                ),
                in: 0 ... model.span,
                onEditingChanged: { editing in
                    guard !editing, let value = dragValue else {
                        return
                    }
                    dragValue = nil
                    let targetDelay = model.span - value
                    onSeek(targetDelay <= model.minDelay + model.segmentSeconds ? nil : targetDelay)
                }
            )
            .tint(.red)

            Button {
                onSeek(nil)
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(model.isAtLive ? Color.red : Color.gray)
                        .frame(width: 7, height: 7)
                    Text("LIVE")
                        .font(.system(.caption, design: .rounded).weight(.bold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().stroke(Color.white.opacity(0.5)))
            }
        }
        .onReceive(timer) { _ in
            let playbackTime = coordinator.playerLayer?.player.currentPlaybackTime
            Task {
                await model.refresh(playbackTime: playbackTime)
            }
        }
    }

    /// Valore dello slider: 0 = inizio finestra, span = bordo live.
    private var currentValue: Double {
        guard let delay = model.delay else {
            return model.span
        }
        return min(max(0, model.span - delay), model.span)
    }

    private var label: String {
        if let dragValue {
            return "-" + TimeshiftBar.format(model.span - dragValue)
        }
        if model.isAtLive {
            return "● LIVE"
        }
        return "-" + TimeshiftBar.format(model.delay ?? 0)
    }

    static func format(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }
}
