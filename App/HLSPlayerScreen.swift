import AVFoundation
import AVKit
import SwiftUI

/// Costruzione dell'AVPlayer per una sessione HLS (usata anche da Tests/avplayer).
enum HLSPlayback {
    static func makeItem(url: URL, userAgent: String?) -> AVPlayerItem {
        var options: [String: Any] = [:]
        if let userAgent {
            // Vale anche per i segmenti, scaricati da AVPlayer direttamente dalla CDN.
            options[AVURLAssetHTTPUserAgentKey] = userAgent
        }
        return AVPlayerItem(asset: AVURLAsset(url: url, options: options))
    }
}

#if os(iOS)
@MainActor
final class HLSPlayerModel: ObservableObject {
    let player = AVPlayer()
    @Published private(set) var variants: [HLSVariant] = []
    @Published private(set) var message: String?
    @Published private(set) var info = "Caricamento…"
    @Published private(set) var isLive = false
    /// Tetto di bitrate scelto nel menu; nil = automatico.
    @Published private(set) var maxBandwidth: Int?

    private let request: PlayRequest
    private let config: HLSConfig
    private var session: HLSProxySession?
    private var openID = 0

    init(request: PlayRequest, config: HLSConfig) {
        self.request = request
        self.config = config
        // Le chiavi sono su 127.0.0.1: una TV in AirPlay non potrebbe leggerle.
        player.allowsExternalPlayback = false
    }

    func openIfNeeded() async {
        if openID == 0 {
            await open()
        }
    }

    func open() async {
        openID += 1
        let id = openID
        await closeSession()
        guard id == openID else {
            return
        }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        message = nil
        info = "Caricamento…"
        let session = HLSProxySession(upstreamURL: request.url, config: config)
        self.session = session
        do {
            let url = try await session.start()
            guard id == openID else {
                await session.stop()
                return
            }
            let item = HLSPlayback.makeItem(url: url, userAgent: config.userAgent)
            item.preferredPeakBitRate = Double(maxBandwidth ?? 0)
            player.replaceCurrentItem(with: item)
            player.play()
        } catch {
            message = "Proxy locale non avviato: \(error.localizedDescription)"
        }
    }

    func close() async {
        openID += 1
        await closeSession()
    }

    private func closeSession() async {
        player.pause()
        player.replaceCurrentItem(with: nil)
        await session?.stop()
        session = nil
    }

    func select(maxBandwidth: Int?) {
        self.maxBandwidth = maxBandwidth
        player.currentItem?.preferredPeakBitRate = Double(maxBandwidth ?? 0)
    }

    func skip(_ seconds: Double) {
        let target = CMTimeAdd(player.currentTime(), CMTime(seconds: seconds, preferredTimescale: 600))
        player.seek(to: target)
    }

    /// Chiamata 1×/s dalla vista.
    func refresh() async {
        guard let session, let item = player.currentItem else {
            return
        }
        let status = await session.currentStatus()
        variants = status.variants.sorted { $0.bandwidth > $1.bandwidth }
        isLive = status.isLive
        if item.status == .failed {
            message = [status.issue, item.error.map(HLSPlayerModel.describe)].compactMap { $0 }.joined(separator: "\n")
        } else {
            message = status.issue
        }
        let height = Int(item.presentationSize.height)
        let mbps = max(0, item.accessLog()?.events.last?.indicatedBitrate ?? 0) / 1_000_000
        let ahead = item.loadedTimeRanges.map(\.timeRangeValue)
            .first { $0.containsTime(item.currentTime()) }
            .map { ($0.end - item.currentTime()).seconds } ?? 0
        info = String(format: "%dp · %.1f Mbps · buf %.0f s", height, mbps, ahead)
    }

    private static func describe(_ error: Error) -> String {
        let error = error as NSError
        let underlying = (error.userInfo[NSUnderlyingErrorKey] as? NSError).map { " / \($0.domain) \($0.code)" } ?? ""
        return "\(error.localizedDescription) (\(error.domain) \(error.code)\(underlying))"
    }
}

/// Player di sistema per HLS: decifratura, ABR, timebar e DVR sono di AVPlayer.
struct HLSPlayerScreen: View {
    @StateObject private var model: HLSPlayerModel
    @Environment(\.dismiss) private var dismiss
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    init(request: PlayRequest, config: HLSConfig) {
        _model = StateObject(wrappedValue: HLSPlayerModel(request: request, config: config))
    }

    var body: some View {
        VStack(spacing: 0) {
            VideoPlayer(player: model.player)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let message = model.message {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
            }
            bar
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        // Niente onDisappear: scatta anche quando AVKit va a schermo intero e
        // chiuderebbe lo stream. Si chiude solo con ✕ (la cover non ha swipe).
        .task { await model.openIfNeeded() }
        .onReceive(timer) { _ in
            Task { await model.refresh() }
        }
    }

    private var bar: some View {
        HStack(spacing: 16) {
            Button {
                Task { await model.close() }
                dismiss()
            } label: { Image(systemName: "xmark") }
            Button { model.skip(-10) } label: { Image(systemName: "gobackward.10") }
            Button { model.skip(10) } label: { Image(systemName: "goforward.10") }
            Spacer(minLength: 4)
            Text((model.isLive ? "LIVE · " : "") + model.info)
                .font(.system(.caption2, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Spacer(minLength: 4)
            Menu {
                Button { model.select(maxBandwidth: nil) } label: { qualityLabel("Automatica", nil) }
                ForEach(model.variants, id: \.self) { variant in
                    Button { model.select(maxBandwidth: variant.bandwidth) } label: {
                        qualityLabel(HLSPlayerScreen.title(variant), variant.bandwidth)
                    }
                }
            } label: {
                Image(systemName: "slider.horizontal.3")
            }
            Button {
                Task { await model.open() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
        }
        .font(.system(size: 19, weight: .semibold))
        .foregroundStyle(.white)
    }

    @ViewBuilder
    private func qualityLabel(_ title: String, _ bandwidth: Int?) -> some View {
        if model.maxBandwidth == bandwidth {
            Label(title, systemImage: "checkmark")
        } else {
            Text(title)
        }
    }

    private static func title(_ variant: HLSVariant) -> String {
        let mbps = String(format: "%.1f Mbps", Double(variant.bandwidth) / 1_000_000)
        return variant.height.map { "Max \($0)p · \(mbps)" } ?? "Max \(mbps)"
    }
}
#endif
