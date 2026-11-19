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

    var body: some View {
        playerView(url: request.url, keyHex: request.keyHex)
    }

    /// KSVideoPlayerView (iOS 16+) porta con sé tutti i controlli:
    /// play/pause, seek, selezione traccia audio/video (le Representation del DASH),
    /// velocità, PiP e il pannello info con bitrate/buffer.
    private func playerView(url: URL, keyHex: String) -> some View {
        let options = KSOptions()
        // ═══════════ IL CUORE DELL'APP ═══════════
        // La chiave ClearKey arriva al demuxer DASH di FFmpeg (KSMEPlayer):
        //   MEPlayerItem -> avformat_open_input(url, opts["cenc_decryption_key"])
        //   -> dashdec -> mov(decryption_key) -> decifrazione CENC/CBCS al volo.
        // Nessun DRM di sistema (FairPlay/EME): identico all'approccio di Kodi.
        options.formatContextOptions["cenc_decryption_key"] = keyHex
        return KSVideoPlayerView(url: url, options: options, title: "DASH ClearKey")
            .preferredColorScheme(.dark)
    }
}

#Preview {
    ContentView()
}
