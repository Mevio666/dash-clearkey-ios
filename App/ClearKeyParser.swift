import Foundation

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
