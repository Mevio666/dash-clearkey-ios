import Foundation

// ═══════════════════════════════════════════════════════════════════════════
// Riscrittura delle playlist HLS SAMPLE-AES per AVPlayer (nessun engine custom)
// ───────────────────────────────────────────────────────────────────────────
// AVPlayer sa già decifrare SAMPLE-AES (TS, AAC packed, fMP4 cbcs), ma con
// KEYFORMAT="com.apple.streamingkeydelivery" chiede una licenza FairPlay.
// Con KEYFORMAT="identity" legge invece i 16 byte della chiave dall'URI:
// è la procedura descritta da Apple nella TN2454. Qui si cambia SOLO il
// manifest: i segmenti restano quelli della CDN, scaricati da AVPlayer.
// Solo Foundation: testabile senza iOS (Tests/rewriter).
// ═══════════════════════════════════════════════════════════════════════════

/// Chiavi fornite dall'utente: KID → Key, più un'eventuale chiave senza KID.
struct HLSKeyRing: Sendable {
    private(set) var byKID: [String: Data] = [:]
    private(set) var anonymous: Data?

    var isEmpty: Bool { byKID.isEmpty && anonymous == nil }

    /// `kid`/`key` in qualunque formato accettato da ClearKeyParser. False se non validi.
    @discardableResult
    mutating func add(kid: String?, key: String) -> Bool {
        guard let keyHex = ClearKeyParser.normalize(key), let data = HLSKeyRing.bytes(hex: keyHex) else {
            return false
        }
        let trimmed = (kid ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            anonymous = data
            return true
        }
        guard let kidHex = ClearKeyParser.normalize(trimmed) else {
            return false
        }
        byKID[kidHex] = data
        return true
    }

    /// Una coppia `KID:KEY` per riga. Restituisce la prima riga non valida, se c'è.
    mutating func add(lines: String) -> String? {
        for raw in lines.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                continue
            }
            let parts = line.components(separatedBy: ":")
            guard parts.count == 2, !parts[0].isEmpty, add(kid: parts[0], key: parts[1]) else {
                return line
            }
        }
        return nil
    }

    /// Chiave per il KID del manifest. Un KID noto ma diverso da quelli forniti
    /// NON usa un'altra chiave a caso: meglio un errore chiaro che video corrotto.
    func key(forKID kid: String?) -> Data? {
        if let kid {
            return byKID[kid] ?? anonymous
        }
        return anonymous ?? (byKID.count == 1 ? byKID.values.first : nil)
    }

    static func bytes(hex: String) -> Data? {
        let digits = Array(hex)
        guard digits.count == 32 else {
            return nil
        }
        var data = Data()
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let byte = UInt8(String(digits[index ... index + 1]), radix: 16) else {
                return nil
            }
            data.append(byte)
        }
        return data
    }
}

/// Lista attributi `NOME=valore,NOME="valore"`; conserva ordine e virgolette.
struct HLSAttributes {
    private var items: [(name: String, raw: String)] = []

    init(_ text: String = "") {
        var name = ""
        var raw = ""
        var inValue = false
        var quoted = false
        func trimmed(_ value: String) -> String { value.trimmingCharacters(in: .whitespaces) }
        for character in text {
            if !inValue {
                if character == "=" {
                    inValue = true
                } else if character == "," {
                    name = ""
                } else {
                    name.append(character)
                }
            } else if character == ",", !quoted {
                items.append((trimmed(name), trimmed(raw)))
                name = ""
                raw = ""
                inValue = false
            } else {
                if character == "\"" {
                    quoted.toggle()
                }
                raw.append(character)
            }
        }
        if inValue {
            items.append((trimmed(name), trimmed(raw)))
        }
    }

    /// Valore senza virgolette.
    subscript(name: String) -> String? {
        guard let raw = items.first(where: { $0.name == name })?.raw else {
            return nil
        }
        if raw.count >= 2, raw.hasPrefix("\""), raw.hasSuffix("\"") {
            return String(raw.dropFirst().dropLast())
        }
        return raw
    }

    mutating func setQuoted(_ name: String, _ value: String) {
        setRaw(name, "\"\(value)\"")
    }

    mutating func setRaw(_ name: String, _ raw: String) {
        if let index = items.firstIndex(where: { $0.name == name }) {
            items[index].raw = raw
        } else {
            items.append((name, raw))
        }
    }

    var text: String {
        items.map { "\($0.name)=\($0.raw)" }.joined(separator: ",")
    }
}

struct HLSVariant: Sendable, Hashable {
    let bandwidth: Int
    let height: Int?
}

enum HLSRewriteError: LocalizedError {
    case notPlaylist
    case unsupportedMethod(String)

    var errorDescription: String? {
        switch self {
        case .notPlaylist:
            return "La risposta non è una playlist HLS"
        case let .unsupportedMethod(method):
            return "Cifratura \(method) non supportata da AVPlayer (solo SAMPLE-AES e AES-128)"
        }
    }
}

struct HLSRewriter {
    struct Output {
        var text: String
        var variants: [HLSVariant] = []
        /// true se una chiave FairPlay non ha IV né nel manifest né dall'utente.
        var missingIV = false
        var isLive = false
    }

    /// IV scelto dall'utente (32 hex), prioritario su quello del manifest.
    var ivOverride: String?
    /// URL locale di una sotto-playlist.
    var playlistURL: (URL) -> String
    /// URL locale della chiave per un KID (nil = KID non presente nel manifest).
    var keyURL: (String?) -> String

    func rewrite(_ text: String, baseURL: URL) throws -> Output {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\u{FEFF}"))) }
            .filter { !$0.isEmpty }
        guard lines.first?.hasPrefix("#EXTM3U") == true else {
            throw HLSRewriteError.notPlaylist
        }
        let isMaster = lines.contains { $0.hasPrefix("#EXT-X-STREAM-INF:") }
        return isMaster ? rewriteMaster(lines, baseURL: baseURL) : try rewriteMedia(lines, baseURL: baseURL)
    }

    // MARK: Master

    private func rewriteMaster(_ lines: [String], baseURL: URL) -> Output {
        var output = Output(text: "")
        var result: [String] = []
        for line in lines {
            guard let (tag, value) = HLSRewriter.split(line) else {
                if line.hasPrefix("#") {
                    result.append(line)
                } else if let url = HLSRewriter.resolve(line, baseURL) {
                    result.append(playlistURL(url))
                }
                continue
            }
            switch tag {
            case "#EXT-X-SESSION-KEY":
                continue // farebbe partire subito la richiesta FairPlay
            case "#EXT-X-STREAM-INF":
                let attributes = HLSAttributes(value)
                if let bandwidth = attributes["BANDWIDTH"].flatMap({ Int($0) }) {
                    let height = attributes["RESOLUTION"]?.lowercased().components(separatedBy: "x").last.flatMap { Int($0) }
                    let variant = HLSVariant(bandwidth: bandwidth, height: height)
                    if !output.variants.contains(variant) {
                        output.variants.append(variant)
                    }
                }
                result.append(line)
            case "#EXT-X-MEDIA", "#EXT-X-I-FRAME-STREAM-INF":
                var attributes = HLSAttributes(value)
                if let uri = attributes["URI"], let url = HLSRewriter.resolve(uri, baseURL) {
                    attributes.setQuoted("URI", playlistURL(url))
                }
                result.append("\(tag):\(attributes.text)")
            default:
                result.append(line)
            }
        }
        output.text = result.joined(separator: "\n") + "\n"
        return output
    }

    // MARK: Media

    /// Tag Low-Latency: rimossi, resta una playlist HLS classica valida.
    private static let lowLatencyTags: Set<String> = [
        "#EXT-X-PART", "#EXT-X-PART-INF", "#EXT-X-PRELOAD-HINT", "#EXT-X-RENDITION-REPORT", "#EXT-X-SERVER-CONTROL",
    ]

    private func rewriteMedia(_ lines: [String], baseURL: URL) throws -> Output {
        var output = Output(text: "")
        var result = ["#EXTM3U", "#EXT-X-VERSION:0"] // versione corretta alla fine
        var version = 5 // KEYFORMAT richiede ≥ 5
        var ended = false
        // Lo stesso segmento può avere più EXT-X-KEY (FairPlay, Widevine, …):
        // si raccolgono e se ne emette una sola, prima di MAP/segmento.
        var pendingKeys: [HLSAttributes] = []

        func flushKeys() throws {
            guard !pendingKeys.isEmpty else {
                return
            }
            result.append(try keyLine(pendingKeys, baseURL: baseURL, missingIV: &output.missingIV))
            pendingKeys = []
        }

        for line in lines.dropFirst() {
            if !line.hasPrefix("#") {
                try flushKeys()
                result.append(HLSRewriter.resolve(line, baseURL)?.absoluteString ?? line)
                continue
            }
            if line == "#EXT-X-ENDLIST" {
                ended = true
            }
            guard let (tag, value) = HLSRewriter.split(line) else {
                result.append(line)
                continue
            }
            switch tag {
            case "#EXT-X-VERSION":
                version = max(version, Int(value.trimmingCharacters(in: .whitespaces)) ?? version)
            case "#EXT-X-KEY":
                pendingKeys.append(HLSAttributes(value))
            case "#EXT-X-MAP":
                try flushKeys()
                var attributes = HLSAttributes(value)
                if let uri = attributes["URI"], let url = HLSRewriter.resolve(uri, baseURL) {
                    attributes.setQuoted("URI", url.absoluteString)
                }
                result.append("\(tag):\(attributes.text)")
            case _ where HLSRewriter.lowLatencyTags.contains(tag):
                continue
            default:
                result.append(line)
            }
        }
        result[1] = "#EXT-X-VERSION:\(version)"
        output.isLive = !ended
        output.text = result.joined(separator: "\n") + "\n"
        return output
    }

    private func keyLine(_ keys: [HLSAttributes], baseURL: URL, missingIV: inout Bool) throws -> String {
        if keys.contains(where: { $0["METHOD"] == "NONE" }) {
            return "#EXT-X-KEY:METHOD=NONE"
        }
        // Chiave già in chiaro (AES-128 o SAMPLE-AES identity): AVPlayer la gestisce da solo.
        if var plain = keys.first(where: {
            ["AES-128", "SAMPLE-AES"].contains($0["METHOD"] ?? "") && ($0["KEYFORMAT"] ?? "identity") == "identity"
                && $0["URI"]?.lowercased().hasPrefix("skd:") != true
        }) {
            if let uri = plain["URI"], let url = HLSRewriter.resolve(uri, baseURL) {
                plain.setQuoted("URI", url.absoluteString)
            }
            return "#EXT-X-KEY:\(plain.text)"
        }
        let sampleAES = keys.filter { $0["METHOD"] == "SAMPLE-AES" }
        guard !sampleAES.isEmpty else {
            throw HLSRewriteError.unsupportedMethod(keys.first?["METHOD"] ?? "sconosciuta")
        }
        let kid = sampleAES.compactMap { HLSRewriter.kid(in: $0) }.first
        let iv = ivOverride.map { "0x\($0)" } ?? sampleAES.compactMap { HLSRewriter.iv(in: $0) }.first
        var attributes = HLSAttributes()
        attributes.setRaw("METHOD", "SAMPLE-AES")
        attributes.setQuoted("URI", keyURL(kid))
        attributes.setQuoted("KEYFORMAT", "identity")
        if let iv {
            attributes.setRaw("IV", iv)
        } else {
            missingIV = true
        }
        return "#EXT-X-KEY:\(attributes.text)"
    }

    // MARK: KID / IV

    /// KID (hex maiuscolo) da KEYID=, `skd://…keyId=…`, `skd://<base64 JSON>` o da
    /// un UUID/32 hex contenuto nell'URI.
    static func kid(in attributes: HLSAttributes) -> String? {
        if let keyID = attributes["KEYID"] {
            let hex = keyID.lowercased().hasPrefix("0x") ? String(keyID.dropFirst(2)) : keyID
            if let kid = ClearKeyParser.normalize(hex) {
                return kid
            }
        }
        guard let uri = attributes["URI"], !uri.lowercased().hasPrefix("data:") else {
            return nil
        }
        if let range = uri.range(of: "[?&](keyid|kid)=[^&#]+", options: [.regularExpression, .caseInsensitive]) {
            let value = uri[range].drop { $0 != "=" }.dropFirst()
            if let kid = ClearKeyParser.normalize(String(value).removingPercentEncoding ?? String(value)) {
                return kid
            }
        }
        if let json = skdJSON(uri) {
            for name in ["keyid", "kid"] {
                if let kid = json[name].flatMap({ ClearKeyParser.normalize($0) }) {
                    return kid
                }
            }
        }
        let pattern = "(?<![0-9a-f])([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|[0-9a-f]{32})(?![0-9a-f])"
        return uri.range(of: pattern, options: [.regularExpression, .caseInsensitive])
            .flatMap { ClearKeyParser.normalize(String(uri[$0])) }
    }

    static func iv(in attributes: HLSAttributes) -> String? {
        if let value = attributes["IV"] {
            let hex = value.lowercased().hasPrefix("0x") ? String(value.dropFirst(2)) : value
            // Il manifest può omettere gli zeri iniziali.
            if !hex.isEmpty, hex.count <= 32, hex.allSatisfy(\.isHexDigit) {
                return "0x" + String(repeating: "0", count: 32 - hex.count) + hex.uppercased()
            }
            return ClearKeyParser.normalize(value).map { "0x\($0)" }
        }
        return attributes["URI"].flatMap { skdJSON($0) }?["iv"]
            .flatMap { ClearKeyParser.normalize($0) }.map { "0x\($0)" }
    }

    /// `skd://<base64 di un JSON>`: valori stringa con nomi in minuscolo.
    private static func skdJSON(_ uri: String) -> [String: String]? {
        guard uri.lowercased().hasPrefix("skd://") else {
            return nil
        }
        var base64 = String(uri.dropFirst(6))
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 {
            base64.append("=")
        }
        guard let data = Data(base64Encoded: base64),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        var result: [String: String] = [:]
        for (name, value) in object {
            if let value = value as? String {
                result[name.lowercased()] = value
            }
        }
        return result
    }

    // MARK: Utilità

    /// "#TAG:valore" → (tag, valore); nil per tag senza valore, commenti e URI.
    private static func split(_ line: String) -> (tag: String, value: String)? {
        guard line.hasPrefix("#EXT"), let colon = line.firstIndex(of: ":") else {
            return nil
        }
        return (String(line[..<colon]), String(line[line.index(after: colon)...]))
    }

    private static func resolve(_ uri: String, _ base: URL) -> URL? {
        if let url = URL(string: uri, relativeTo: base) {
            return url.absoluteURL
        }
        let allowed = CharacterSet.urlQueryAllowed.union(CharacterSet(charactersIn: "#%"))
        return uri.addingPercentEncoding(withAllowedCharacters: allowed)
            .flatMap { URL(string: $0, relativeTo: base)?.absoluteURL }
    }
}
