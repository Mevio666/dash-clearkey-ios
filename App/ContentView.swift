import KSPlayer
import SwiftUI

// MARK: - Stream demo (Axinom — https://github.com/Axinom/dash-test-vectors)

enum DemoStream {
    static let mpd = "https://media.axprod.net/TestVectors/v7-MultiDRM-SingleKey/Manifest_ClearKey.mpd"
    static let kid = "9EB4050DE44B4802932E27D75083E266" // nel manifest: 9eb4050d-e44b-4802-932e-27d75083e266
    static let key = "166634C675823C235A4A9446FAD52E4D"
}

// MARK: - Normalizzazione KID/Key
// Accetta: hex (32 caratteri), UUID con trattini, hex con duepunti/spazi, base64 o base64url.

enum ClearKeyParser {
    static func normalize(_ raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        // 1) Prova hex (con eventuali separatori - : e spazi rimossi)
        let stripped = s
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: " ", with: "")
        if stripped.count == 32, stripped.allSatisfy(\.isHexDigit) {
            return stripped.uppercased()
        }

        // 2) Prova base64 / base64url (16 byte -> 32 hex)
        var b64 = s
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64.append("=") }
        if let data = Data(base64Encoded: b64), data.count == 16 {
            return data.map { String(format: "%02X", $0) }.joined()
        }
        return nil
    }

    /// Formatta l'hex del KID come UUID (solo per visualizzazione, come nel manifest).
    static func uuidFormat(_ hex: String) -> String {
        guard hex.count == 32 else { return hex }
        var parts: [String] = []
        parts.append(String(hex.prefix(8)))
        parts.append(String(hex.dropFirst(8).prefix(4)))
        parts.append(String(hex.dropFirst(12).prefix(4)))
        parts.append(String(hex.dropFirst(16).prefix(4)))
        parts.append(String(hex.dropFirst(20)))
        return parts.joined(separator: "-").lowercased()
    }
}

// MARK: - Richiesta di playback

struct PlayRequest: Identifiable {
    let id = UUID()
    let url: URL
    let kidHex: String?
    let keyHex: String
}

// MARK: - Opzioni di riproduzione "tuned"

/// KSOptions con selezione iniziale della traccia video sotto controllo:
/// parte da una qualità ragionevole invece che dalla massima disponibile,
/// preferendo codec H.264 (decodifica più economica). Se il bitrate non è
/// noto (`variant_bitrate` assente), non si fida dell'ordinamento: sceglie
/// la prima traccia H.264, fallback alla prima video (comportamento "auto").
/// Il valore ritornato è l'indice nell'array `tracks` (vedi MEPlayerItem.wantedVideo).
final class PlaybackOptions: KSOptions {
    var maxInitialVideoBitrate: Int64 = 2_500_000

    override func wantedVideo(tracks: [MediaPlayerTrack]) -> Int? {
        guard !tracks.isEmpty else { return nil }

        func codecName(_ track: MediaPlayerTrack) -> String {
            (track as? FFmpegAssetTrack)?.codecName ?? track.name
        }
        func isH264(_ track: MediaPlayerTrack) -> Bool {
            let c = codecName(track).lowercased()
            return c.contains("h264") || c.contains("avc")
        }

        // 1) miglior traccia H.264 entro la soglia di bitrate
        let h264Capped = tracks.indices.filter { isH264(tracks[$0]) && tracks[$0].bitRate <= maxInitialVideoBitrate }
        if let best = h264Capped.max(by: { tracks[$0].bitRate < tracks[$1].bitRate }) {
            return best
        }
        // 2) altrimenti la prima traccia H.264 disponibile
        if let first = tracks.indices.first(where: { isH264(tracks[$0]) }) {
            return first
        }
        // 3) fallback: la prima traccia video (comportamento auto di KSPlayer)
        return tracks.indices.first
    }
}

// MARK: - Schermata principale

struct ContentView: View {
    @State private var mpdText = DemoStream.mpd
    @State private var kidText = DemoStream.kid
    @State private var keyText = DemoStream.key
    @State private var playRequest: PlayRequest?
    @State private var errorMessage: String?

    private var kidHex: String? { ClearKeyParser.normalize(kidText) }
    private var keyHex: String? { ClearKeyParser.normalize(keyText) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("URL del manifest .mpd", text: $mpdText)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))
                } header: {
                    Text("Stream MPEG-DASH")
                } footer: {
                    if let kidHex {
                        Text("Schema: cenc (AES-CTR) o cbcs (AES-CBC). KID nel manifest: \(ClearKeyParser.uuidFormat(kidHex))")
                    } else {
                        Text("Manifest DASH con ContentProtection ClearKey (CENC/CBCS).")
                    }
                }

                Section {
                    keyField(title: "KID — hex / UUID / base64", text: $kidText, valid: kidHex != nil)
                    keyField(title: "Key — hex / base64", text: $keyText, valid: keyHex != nil)
                } header: {
                    Text("ClearKey")
                } footer: {
                    Text("La Key viene passata al demuxer DASH di FFmpeg tramite l'opzione cenc_decryption_key: i segmenti MP4 cifrati vengono decifrati al volo (AES-CTR per «cenc», AES-CBC per «cbcs»), come fa Kodi con InputStream Adaptive. Il KID è solo di riferimento/verifica.")
                }

                Section {
                    Button {
                        startPlayback()
                    } label: {
                        Label("Riproduci", systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                            .font(.headline)
                    }
                    .disabled(keyHex == nil)

                    Button(role: .destructive) {
                        mpdText = DemoStream.mpd
                        kidText = DemoStream.kid
                        keyText = DemoStream.key
                        errorMessage = nil
                    } label: {
                        Label("Ripristina stream demo (Axinom)", systemImage: "arrow.counterclockwise")
                            .frame(maxWidth: .infinity)
                    }
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
            }
            .navigationTitle("DASH ClearKey")
            .fullScreenCover(item: $playRequest) { request in
                PlayerScreen(request: request)
            }
        }
    }

    private func keyField(title: String, text: Binding<String>, valid: Bool) -> some View {
        HStack {
            TextField(title, text: text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(.body, design: .monospaced))
            Image(systemName: valid ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(valid ? Color.green : Color.red)
        }
    }

    private func startPlayback() {
        let urlTrim = mpdText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: urlTrim),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            errorMessage = "URL non valido: deve essere un indirizzo http(s) di un manifest .mpd"
            return
        }
        guard let keyHex else {
            errorMessage = "Key non valida: servono 32 caratteri hex (o base64 di 16 byte)"
            return
        }
        errorMessage = nil
        playRequest = PlayRequest(url: url, kidHex: kidHex, keyHex: keyHex)
    }
}

// MARK: - Schermata player

struct PlayerScreen: View {
    let request: PlayRequest

    /// Coordinator esterno: ci permette di pilotare seek/skip/reload
    /// dalla barra di controllo custom qui sotto.
    @StateObject private var coordinator = KSVideoPlayer.Coordinator()

    var body: some View {
        VStack(spacing: 0) {
            playerView(url: request.url, keyHex: request.keyHex)
                .frame(maxWidth: .infinity)
                .frame(maxHeight: .infinity)

            PlaybackBar(coordinator: coordinator)
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 8)
                .background(
                    Rectangle()
                        .fill(Color.black)
                        .ignoresSafeArea(edges: .bottom)
                )
        }
        .background(Color.black)
        .preferredColorScheme(.dark)
    }

    private func playerView(url: URL, keyHex: String) -> some View {
        let options = PlaybackOptions()
        // ═══════════ IL CUORE DELL'APP ═══════════
        // La chiave ClearKey arriva al demuxer DASH di FFmpeg (KSMEPlayer):
        //   MEPlayerItem -> avformat_open_input(url, opts["cenc_decryption_key"])
        //   -> dashdec -> mov(decryption_key) -> decifrazione CENC/CBCS al volo.
        // Nessun DRM di sistema (FairPlay/EME): identico all'approccio di Kodi.
        options.formatContextOptions["cenc_decryption_key"] = keyHex

        // ─── Anti-delay / anti-scatti ───
        // isSecondOpen: la riproduzione parte appena ci sono i primi frame
        //   decodificati, senza attendere il buffer iniziale pieno (era il delay).
        // videoAdaptable: nessun cambio qualità automatico durante la
        //   riproduzione (lo switch di Representation causava gli scatti).
        // wantedVideo (PlaybackOptions): parte da qualità ≤ 2.5 Mbps,
        //   preferendo H.264, non più dal 4K dello stream demo.
        // autoSelectEmbedSubtitle: niente sottotitoli embed auto (meno carico).
        // ─── IL FIX DECISIVO per gli scatti ───
        // asynchronousDecompression + hardwareDecode: attivano VideoToolboxDecode,
        //   cioè la decodifica HARDWARE VideoToolbox. Nel default di KSPlayer
        //   (asynchronousDecompression = false) il video viene decodificato in
        //   SOFTWARE da FFmpegDecode → 14 fps e centinaia di frame droppati,
        //   mentre l'audio (pipeline separata) resta fluido.
        options.isSecondOpen = true
        options.videoAdaptable = false
        options.autoSelectEmbedSubtitle = false
        options.preferredForwardBufferDuration = 5
        options.asynchronousDecompression = true
        options.hardwareDecode = true

        return KSVideoPlayerView(coordinator: coordinator, url: url, options: options, title: "DASH ClearKey")
    }
}

// MARK: - Barra di controllo sempre visibile

struct PlaybackBar: View {
    let coordinator: KSVideoPlayer.Coordinator
    @ObservedObject private var timeModel: ControllerTimeModel

    @State private var isScrubbing = false
    @State private var scrubPosition: Double = 0

    init(coordinator: KSVideoPlayer.Coordinator) {
        self.coordinator = coordinator
        _timeModel = ObservedObject(wrappedValue: coordinator.timemodel)
    }

    /// totalTime == 1 è il valore iniziale (stream in apertura).
    private var isLive: Bool {
        timeModel.totalTime > 2 && timeModel.totalTime < 5
    }

    private var isPreparing: Bool {
        timeModel.totalTime <= 2 && !isLive
    }

    var body: some View {
        VStack(spacing: 8) {
            if isLive {
                HStack(spacing: 10) {
                    Circle().fill(.red).frame(width: 8, height: 8)
                    Text("LIVE")
                        .font(.system(.callout, design: .rounded).weight(.bold))
                        .foregroundStyle(.white)
                    Spacer()
                    Text("— / —")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.8))
                }
            } else if isPreparing {
                HStack(spacing: 8) {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(.white)
                        .scaleEffect(0.7)
                    Text("Apertura stream…")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.8))
                    Spacer()
                }
            } else {
                HStack(spacing: 12) {
                    Text(formatTime(timeModel.currentTime))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.white)
                        .frame(minWidth: 38, alignment: .leading)
                    Slider(
                        value: Binding(
                            get: { isScrubbing ? scrubPosition : Double(timeModel.currentTime) },
                            set: { newValue in
                                isScrubbing = true
                                scrubPosition = newValue
                            }
                        ),
                        in: 0 ... Double(max(timeModel.totalTime, 1)),
                        onEditingChanged: { editing in
                            if !editing {
                                let target = scrubPosition
                                isScrubbing = false
                                coordinator.seek(time: TimeInterval(target))
                            }
                        }
                    )
                    Text(formatTime(timeModel.totalTime))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(minWidth: 38, alignment: .trailing)
                }
            }

            HStack(spacing: 22) {
                Button {
                    coordinator.skip(interval: -10)
                } label: {
                    Image(systemName: "gobackward.10")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(.white)
                }

                Button {
                    coordinator.skip(interval: 10)
                } label: {
                    Image(systemName: "goforward.10")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(.white)
                }

                Spacer()

                Button {
                    // Riapre lo stream: per il live riparte dal bordo attuale,
                    // per gli stalli ripristina la riproduzione da dove si era fermata.
                    coordinator.playerLayer?.prepareToPlay()
                } label: {
                    Label("Ricarica", systemImage: "arrow.clockwise")
                        .font(.system(.footnote, design: .rounded).weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.red.opacity(0.85)))
                }
            }
        }
    }

    private func formatTime(_ seconds: Int) -> String {
        let s = max(0, seconds)
        let h = s / 3600
        let m = (s % 3600) / 60
        let sec = s % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, sec) }
        return String(format: "%02d:%02d", m, sec)
    }
}

#Preview {
    ContentView()
}
