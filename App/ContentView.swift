import CoreMedia
import KSPlayer
import SwiftUI

// MARK: - Stream demo (Axinom — https://github.com/Axinom/dash-test-vectors)

enum DemoStream {
    static let mpd = "https://media.axprod.net/TestVectors/v7-MultiDRM-SingleKey/Manifest_ClearKey.mpd"
    static let kid = "9EB4050DE44B4802932E27D75083E266" // nel manifest: 9eb4050d-e44b-4802-932e-27d75083e266
    static let key = "166634C675823C235A4A9446FAD52E4D"
}

// MARK: - Richiesta di playback

struct PlayRequest: Identifiable {
    let id = UUID()
    let url: URL
    let kidHex: String?
    let keyHex: String
    /// Presente solo per HLS: si usa AVPlayer invece di KSPlayer.
    var hls: HLSConfig?
}

// MARK: - Opzioni di riproduzione "tuned"

/// KSOptions con la scelta della traccia video sotto controllo.
/// Tutte le qualità sono disponibili (menu «Qualità» nella barra in basso):
/// - se l'utente ne ha scelta una (`preferredVideoBitrate`) si apre quella;
/// - altrimenti la migliore H.264 fino a 1080p (oltre non serve sullo schermo
///   del telefono); se non ci sono H.264 la migliore fino a 1080p di qualunque
///   codec. Bitrate da `variant_bitrate` del manifest.
/// Il valore ritornato è l'indice nell'array `tracks` (vedi MEPlayerItem.wantedVideo).
final class PlaybackOptions: KSOptions {
    static let automaticMaxHeight: Int32 = 1080

    /// Qualità scelta nel menu (bitrate della Representation); nil = automatica.
    var preferredVideoBitrate: Int64?

    override func wantedVideo(tracks: [MediaPlayerTrack]) -> Int? {
        guard !tracks.isEmpty else { return nil }
        if let preferred = preferredVideoBitrate,
           let chosen = tracks.indices.min(by: { abs(tracks[$0].bitRate - preferred) < abs(tracks[$1].bitRate - preferred) })
        {
            return chosen
        }
        let h264 = tracks.indices.filter { PlaybackOptions.isH264(tracks[$0]) }
        let candidates = h264.isEmpty ? Array(tracks.indices) : h264
        let withinHeight = candidates.filter {
            let height = PlaybackOptions.height(of: tracks[$0])
            return height == 0 || height <= PlaybackOptions.automaticMaxHeight
        }
        let pool = withinHeight.isEmpty ? candidates : withinHeight
        // A parità di bitrate (o bitrate ignoto) max(by:) tiene la prima: ordine del manifest.
        return pool.max { tracks[$0].bitRate < tracks[$1].bitRate }
    }

    static func isH264(_ track: MediaPlayerTrack) -> Bool {
        let codec = ((track as? FFmpegAssetTrack)?.codecName ?? track.name).lowercased()
        return codec.contains("h264") || codec.contains("avc")
    }

    /// Altezza in pixel della traccia video (0 se non nota).
    static func height(of track: MediaPlayerTrack) -> Int32 {
        guard let description = track.formatDescription else {
            return 0
        }
        return CMVideoFormatDescriptionGetDimensions(description).height
    }

    /// Capacità della coda di frame video DECODIFICATI (MEPlayerItem.createCodec).
    /// Default KSPlayer: 16 per il VOD ma solo 4 per il live (~160 ms a 25 fps):
    /// basta un'attesa di rete sul confine di segmento DASH o un picco di decode
    /// e la coda si svuota → il video si ferma mentre l'audio va avanti, poi
    /// videoClockSync scarta i frame arrivati tardi. 16 anche sul live
    /// (~0,6 s di cuscinetto, latenza live trascurabile per un'app di test).
    override func videoFrameMaxCount(fps: Float, naturalSize: CGSize, isLive: Bool) -> UInt8 {
        16
    }
}

// MARK: - Schermata principale

struct ContentView: View {
    @State private var mpdText = DemoStream.mpd
    @State private var kidText = DemoStream.kid
    @State private var keyText = DemoStream.key
    @State private var extraKeysText = ""
    @State private var ivText = ""
    @State private var userAgentText = ""
    @State private var playRequest: PlayRequest?
    @State private var errorMessage: String?

    private var kidHex: String? { ClearKeyParser.normalize(kidText) }
    private var keyHex: String? { ClearKeyParser.normalize(keyText) }

    private var isHLS: Bool {
        let text = mpdText.trimmingCharacters(in: .whitespacesAndNewlines)
        return URL(string: text)?.path.lowercased().hasSuffix(".m3u8") == true
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("URL del manifest .mpd o .m3u8", text: $mpdText)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))
                } header: {
                    Text(isHLS ? "Stream HLS" : "Stream MPEG-DASH")
                } footer: {
                    if isHLS {
                        Text("HLS SAMPLE-AES: riprodotto da AVPlayer, si riscrive solo il manifest.")
                    } else if let kidHex {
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
                    Text(isHLS ? "La Key (16 byte) viene data ad AVPlayer con KEYFORMAT=identity. Il KID deve essere quello del manifest; lascialo vuoto per usare la Key con qualunque KID." : "La Key viene passata al demuxer DASH di FFmpeg tramite l'opzione cenc_decryption_key: i segmenti MP4 cifrati vengono decifrati al volo (AES-CTR per «cenc», AES-CBC per «cbcs»), come fa Kodi con InputStream Adaptive. Il KID è solo di riferimento/verifica.")
                }

                if isHLS {
                    Section {
                        TextField("IV — hex (solo se manca nel manifest)", text: $ivText)
                        TextField("User-Agent (facoltativo)", text: $userAgentText)
                        TextField("Altre chiavi, una KID:KEY per riga", text: $extraKeysText, axis: .vertical)
                            .lineLimit(1 ... 6)
                    } header: {
                        Text("Opzioni HLS")
                    } footer: {
                        Text("Le altre chiavi servono se il KID cambia durante il live.")
                    }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(.body, design: .monospaced))
                }

                Section {
                    Button {
                        startPlayback()
                    } label: {
                        Label("Riproduci", systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                            .font(.headline)
                    }
                    .disabled(keyHex == nil && !isHLS)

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
                if let hls = request.hls {
                    HLSPlayerScreen(request: request, config: hls)
                } else {
                    PlayerScreen(request: request)
                }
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
            errorMessage = "URL non valido: deve essere un indirizzo http(s) di un manifest .mpd o .m3u8"
            return
        }
        if isHLS {
            startHLS(url: url)
            return
        }
        guard let keyHex else {
            errorMessage = "Key non valida: servono 32 caratteri hex (o base64 di 16 byte)"
            return
        }
        errorMessage = nil
        playRequest = PlayRequest(url: url, kidHex: kidHex, keyHex: keyHex)
    }

    private func startHLS(url: URL) {
        var config = HLSConfig()
        // Key vuota = stream HLS in chiaro o con chiave già nel manifest.
        if !keyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !config.keys.add(kid: kidText, key: keyText)
        {
            errorMessage = "KID o Key non validi: servono 32 caratteri hex (o base64 di 16 byte)"
            return
        }
        if let line = config.keys.add(lines: extraKeysText) {
            errorMessage = "Riga non valida nelle altre chiavi: \(line)"
            return
        }
        let iv = ivText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !iv.isEmpty {
            guard let hex = ClearKeyParser.normalize(iv.lowercased().hasPrefix("0x") ? String(iv.dropFirst(2)) : iv) else {
                errorMessage = "IV non valido: servono 32 caratteri hex"
                return
            }
            config.ivOverride = hex
        }
        let userAgent = userAgentText.trimmingCharacters(in: .whitespacesAndNewlines)
        config.userAgent = userAgent.isEmpty ? nil : userAgent
        errorMessage = nil
        playRequest = PlayRequest(url: url, kidHex: kidHex, keyHex: keyHex ?? "", hls: config)
    }
}

// MARK: - Risoluzione dello stream (diretto o via proxy live)

/// Per i manifest LIVE con SegmentTimeline il player non apre l'URL originale ma
/// il proxy locale (LiveDashProxy.swift), che aggira i bug live di FFmpeg 6.1 e
/// rende possibile il timeshift. I VOD che FFmpeg non aprirebbe (sottotitoli WebVTT)
/// o che risulterebbero "Live Streaming" (CDN senza richieste Range) passano da
/// StaticDashServer, che riscrive solo il manifest. Per tutto il resto URL diretto.
struct ResolvedStream {
    let playURL: URL
    var live: LiveStreamHandle?
    var vod: StaticDashServer?

    static func resolve(_ url: URL) async -> ResolvedStream {
        guard let manifest = await UpstreamManifest.fetch(url) else {
            return ResolvedStream(playURL: url)
        }
        if let vod = StaticDashServer(manifest) {
            guard let playURL = try? await vod.open() else {
                return ResolvedStream(playURL: url)
            }
            return ResolvedStream(playURL: playURL, vod: vod)
        }
        guard let session = LiveDashSession.create(upstream: url, manifest: manifest),
              let handle = try? await LiveDashProxy.shared.register(session)
        else {
            return ResolvedStream(playURL: url)
        }
        return ResolvedStream(playURL: handle.manifestURL(generation: handle.initialGeneration), live: handle)
    }
}

// MARK: - Schermata player

struct PlayerScreen: View {
    let request: PlayRequest

    /// Coordinator esterno: pilota skip/reload dalla barra transport qui sotto.
    @StateObject private var coordinator = KSVideoPlayer.Coordinator()
    @State private var resolved: ResolvedStream?
    @State private var timeshift: LiveTimeshiftModel?
    /// Qualità scelta nel menu (bitrate); nil = automatica. Sopravvive alle riaperture.
    @State private var preferredVideoBitrate: Int64?

    var body: some View {
        VStack(spacing: 0) {
            // ─── UNA sola timebar ───
            // VOD: i controlli integrati di KSVideoPlayerView (VideoTimeShowView:
            //   slider di seek quando lo stream è seekable; appare toccando il video).
            // LIVE: il demuxer non è seekable → la barra integrata mostra solo
            //   "Live Streaming"; se il manifest ha timeShiftBufferDepth ≥ 60 s
            //   compare automaticamente la TimeshiftBar qui sotto (unica timebar).
            Group {
                if let resolved {
                    playerView(url: resolved.playURL, keyHex: request.keyHex)
                } else {
                    VStack(spacing: 12) {
                        ProgressView()
                            .tint(.white)
                        Text("Analisi del manifest…")
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.8))
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(maxHeight: .infinity)

            if let timeshift {
                TimeshiftBar(model: timeshift, coordinator: coordinator) { delay in
                    reopen(liveDelay: delay)
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
            }

            // Barra transport minima: NON è una timebar (niente slider né tempo),
            // tiene solo ±10s, HUD e «Ricarica».
            transportBar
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
        .task {
            guard resolved == nil else {
                return
            }
            let result = await ResolvedStream.resolve(request.url)
            if let live = result.live, live.supportsTimeshift {
                timeshift = LiveTimeshiftModel(handle: live)
            }
            resolved = result
        }
        .onDisappear {
            if let live = resolved?.live {
                Task {
                    await LiveDashProxy.shared.unregister(token: live.token)
                }
            }
            if let vod = resolved?.vod {
                Task {
                    await vod.close()
                }
            }
        }
    }

    /// Riapre lo stream da zero (stop → replace → play), come fa KSPlayerLayer
    /// quando cambia URL: il vecchio item viene chiuso (interrompe anche le letture
    /// in attesa al bordo live) e ne nasce uno nuovo con opzioni fresche.
    /// Live: nuova "generazione" del proxy con il ritardo voluto (nil = al live).
    /// VOD: riparte dall'inizio (come il vecchio «Ricarica»).
    @MainActor
    private func reopen(liveDelay: Double?, videoBitrate: Int64? = nil) {
        guard let layer = coordinator.playerLayer else {
            return
        }
        let options = PlayerScreen.makeOptions(keyHex: request.keyHex, preferredVideoBitrate: videoBitrate ?? preferredVideoBitrate)
        if let vod = resolved?.vod {
            Task { @MainActor in
                let url = (try? await vod.open()) ?? request.url
                layer.stop()
                layer.player.replace(url: url, options: options)
                layer.play()
            }
            return
        }
        guard let live = resolved?.live else {
            layer.stop()
            layer.player.replace(url: layer.url, options: options)
            layer.play()
            return
        }
        timeshift?.prepareForReopen(delay: liveDelay)
        let model = timeshift
        Task { @MainActor in
            let generation = await live.session.beginOpen(delay: liveDelay)
            model?.didBeginOpen(generation: generation)
            layer.stop()
            layer.player.replace(url: live.manifestURL(generation: generation), options: options)
            layer.play()
        }
    }

    /// Cambio qualità dal menu.
    /// VOD: cambio nativo di KSPlayer (select → seek alla posizione corrente).
    /// Live: il select nativo fa un seek che FFmpeg 6.1 rifiuta sui live (svuota il
    /// buffer e salta avanti fino a ~30 s) → riapertura pulita allo STESSO ritardo
    /// dal live con la nuova qualità (come per il timeshift).
    @MainActor
    private func selectQuality(bitRate: Int64) {
        preferredVideoBitrate = bitRate
        guard resolved?.live != nil else {
            if let player = coordinator.playerLayer?.player,
               let track = player.tracks(mediaType: .video).first(where: { $0.bitRate == bitRate })
            {
                player.select(track: track)
            }
            return
        }
        let delay = (timeshift?.isAtLive ?? true) ? nil : timeshift?.delay
        reopen(liveDelay: delay, videoBitrate: bitRate)
    }

    /// ±10 s: sul VOD è un seek; sul live con timeshift è una riapertura con
    /// ritardo ±10 s (FFmpeg 6.1 non fa seek sui live).
    @MainActor
    private func skip(_ seconds: Double) {
        if resolved?.live == nil {
            coordinator.skip(interval: Int(seconds))
            return
        }
        guard let timeshift, let delay = timeshift.delay else {
            return
        }
        let target = delay - seconds
        reopen(liveDelay: target <= timeshift.minDelay ? nil : target)
    }

    private var transportBar: some View {
        HStack(spacing: 16) {
            Button {
                skip(-10)
            } label: {
                Image(systemName: "gobackward.10")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.white)
            }

            Button {
                skip(10)
            } label: {
                Image(systemName: "goforward.10")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.white)
            }

            Spacer(minLength: 8)

            StatsHUD(coordinator: coordinator)

            Spacer(minLength: 8)

            QualityMenu(coordinator: coordinator) { bitRate in
                selectQuality(bitRate: bitRate)
            }

            Button {
                // Riapre lo stream: per il live riparte dal bordo live,
                // per il VOD dall'inizio.
                reopen(liveDelay: nil)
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

    private func playerView(url: URL, keyHex: String) -> some View {
        KSVideoPlayerView(
            coordinator: coordinator,
            url: url,
            options: PlayerScreen.makeOptions(keyHex: keyHex, preferredVideoBitrate: preferredVideoBitrate),
            title: "DASH ClearKey"
        )
    }

    static func makeOptions(keyHex: String, preferredVideoBitrate: Int64?) -> PlaybackOptions {
        let options = PlaybackOptions()
        options.preferredVideoBitrate = preferredVideoBitrate
        // ═══════════ IL CUORE DELL'APP ═══════════
        // La chiave ClearKey arriva al demuxer DASH di FFmpeg (KSMEPlayer):
        //   MEPlayerItem -> avformat_open_input(url, opts["cenc_decryption_key"])
        //   -> dashdec -> mov(decryption_key) -> decifrazione CENC/CBCS al volo.
        // Nessun DRM di sistema (FairPlay/EME): identico all'approccio di Kodi.
        options.formatContextOptions["cenc_decryption_key"] = keyHex

        // ─── Anti-delay / anti-scatti ───
        // (isSecondOpen / pre-buffer: vedi sotto, "Avvio con pre-buffer breve")
        // videoAdaptable: nessun cambio qualità automatico durante la
        //   riproduzione (lo switch di Representation causava gli scatti).
        // wantedVideo (PlaybackOptions): qualità scelta nel menu, altrimenti la
        //   migliore H.264 fino a 1080p.
        // autoSelectEmbedSubtitle: niente sottotitoli embed auto (meno carico).
        //
        // ─── Decoder (v4: elimina il LOOP; il lag/drop residuo era a valle,
        //     nel display link → vedi KSOptions.preferredFrame in DashClearKeyApp) ───
        // hardwareDecode = true  +  asynchronousDecompression = FALSE.
        //
        // Perché NON asynchronousDecompression=true (era la v3, causava il loop):
        //   con quel flag a true, makeDecode instrada su VideoToolboxDecode, il
        //   decoder VideoToolbox "fatto in casa" di KSPlayer che NON riordina i
        //   frame — imposta frame.timestamp = packet.timestamp e si fida della
        //   coda ordinata. Sui flussi DASH (segmenti .m4s con B-frame e PTS che
        //   ripartono sui confini di segmento) i timestamp finiscono fuori ordine
        //   → il video "si blocca / si ripete su un pezzo" oppure scatta. È lo
        //   stesso motivo per cui KSPlayer tiene questo flag a false di default
        //   ("some videos have wrong packet PTS order").
        //
        // Con asynchronousDecompression=false la decodifica passa da FFmpegDecode:
        //   FFmpeg riordina correttamente i frame (B-frame / confini di segmento) e,
        //   poiché hardwareDecode=true, in createContext aggancia l'hwaccel
        //   VideoToolbox di FFmpeg (get_format → AV_PIX_FMT_VIDEOTOOLBOX) quando
        //   disponibile, con fallback software pulito. Niente più loop, fps pieni.
        //   Il crollo a 14 fps della v2 era la selezione traccia (4K/HEVC), non la
        //   via software in sé (con hwaccel VideoToolbox anche 1080p è leggero).
        //
        // ─── Avvio con pre-buffer breve (anti-desync iniziale) ───
        // isSecondOpen=true faceva partire la riproduzione con appena 2 frame
        // video in coda: al primo download di segmento la coda si svuotava subito
        // → video indietro rispetto all'audio fin dall'inizio, drop a raffica.
        // Ora: isSecondOpen=false + preferredForwardBufferDuration=2 → parte
        // dopo ~2 s di A/V bufferizzati (e ribufferizza a 2 s se la rete crolla).
        // Il delay della v1 era dovuto al 4K decodificato in software.
        options.isSecondOpen = false
        options.preferredForwardBufferDuration = 2
        options.videoAdaptable = false
        options.autoSelectEmbedSubtitle = false
        options.hardwareDecode = true
        options.asynchronousDecompression = false
        return options
    }
}

// MARK: - Diagnostica di riproduzione

/// HUD compatta sempre visibile, aggiornata 1×/s. Vista separata: si ridisegna
/// solo questo testo, non tutto PlayerScreen/KSVideoPlayerView (main thread libero
/// per il display link). `coordinator` è un `let` semplice, non osservato.
struct StatsHUD: View {
    let coordinator: KSVideoPlayer.Coordinator
    @State private var stats = PlaybackStats()
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        Text(stats.summary)
            .font(.system(.caption2, design: .monospaced))
            .foregroundStyle(.white.opacity(0.75))
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .onReceive(timer) { _ in refresh() }
    }

    @MainActor
    private func refresh() {
        guard let player = coordinator.playerLayer?.player, let info = player.dynamicInfo else {
            return
        }
        stats = PlaybackStats(
            fps: info.displayFPS,
            dropped: info.droppedVideoFrameCount + info.droppedVideoPacketCount,
            avSyncMs: Int((info.audioVideoSyncDiff * 1000).rounded()),
            bufferAhead: max(0, player.playableTime - player.currentPlaybackTime)
        )
    }
}

/// Valori letti da KSPlayer (`player.dynamicInfo`), gli stessi del pannello ⚙ → info.
/// avSyncMs = tempo del prossimo frame video − clock audio: vicino a 0 / positivo
/// = sincronizzato; molto negativo (< −160 ms circa) = video in ritardo → drop.
struct PlaybackStats {
    var fps: Double = 0
    var dropped: UInt32 = 0
    var avSyncMs: Int = 0
    var bufferAhead: Double = 0

    var summary: String {
        String(format: "%2.0f fps · drop %u · A/V %+ld ms · buf %.1f s", fps, dropped, avSyncMs, bufferAhead)
    }
}

#Preview {
    ContentView()
}
