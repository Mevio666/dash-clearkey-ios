import Foundation

/// Parametri HLS scelti nel form.
struct HLSConfig: Sendable {
    var keys = HLSKeyRing()
    var ivOverride: String?
    var userAgent: String?
}

/// Una sessione = un server su 127.0.0.1 che consegna ad AVPlayer SOLO playlist
/// riscritte e chiavi. I segmenti vanno direttamente dalla CDN ad AVPlayer.
/// Un server per apertura: iOS può chiudere il socket quando l'app è sospesa,
/// così «Ricarica» riparte sempre da un ascolto nuovo.
actor HLSProxySession {
    struct Status: Sendable {
        var variants: [HLSVariant] = []
        var issue: String?
        var isLive = false
    }

    private let upstreamURL: URL
    private let config: HLSConfig
    /// Segreto nel percorso: altre app sul telefono non possono leggere le chiavi.
    private let token = UUID().uuidString.lowercased()
    private var server: LocalHTTPServer?
    private var base = ""
    private var playlists: [URL] = []
    private var status = Status()
    private var fetchIssue: String?
    private var keyIssue: String?
    private var ivIssue: String?

    init(upstreamURL: URL, config: HLSConfig) {
        self.upstreamURL = upstreamURL
        self.config = config
    }

    /// Avvia il server e restituisce l'URL da dare ad AVPlayer.
    func start() async throws -> URL {
        let server = LocalHTTPServer { [weak self] request, _ in
            await self?.handle(request) ?? .text(410, "closed")
        }
        self.server = server
        let port = try await server.start()
        base = "http://127.0.0.1:\(port)/\(token)"
        guard let url = URL(string: localPlaylist(upstreamURL)) else {
            throw URLError(.badURL)
        }
        return url
    }

    func stop() {
        server?.stop()
        server = nil
    }

    func currentStatus() -> Status {
        var result = status
        result.issue = keyIssue ?? fetchIssue ?? ivIssue
        return result
    }

    private func localPlaylist(_ url: URL) -> String {
        let index: Int
        if let known = playlists.firstIndex(of: url) {
            index = known
        } else {
            index = playlists.count
            playlists.append(url)
        }
        return "\(base)/p/\(index).m3u8"
    }

    private func handle(_ request: ProxyRequest) async -> ProxyResponse {
        guard request.method == "GET" || request.method == "HEAD" else {
            return .text(405, "method not allowed")
        }
        let path = request.path.components(separatedBy: "?").first ?? request.path
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count == 3, parts[0] == token else {
            return .text(404, "not found")
        }
        switch parts[1] {
        case "p":
            guard let index = Int(parts[2].replacingOccurrences(of: ".m3u8", with: "")), playlists.indices.contains(index) else {
                return .text(404, "unknown playlist")
            }
            return await servePlaylist(playlists[index])
        case "k":
            return serveKey(kid: parts[2] == "none" ? nil : parts[2])
        default:
            return .text(404, "not found")
        }
    }

    private func serveKey(kid: String?) -> ProxyResponse {
        guard let key = config.keys.key(forKID: kid) else {
            keyIssue = kid.map { "Manca la Key per il KID \(ClearKeyParser.uuidFormat($0))" }
                ?? "Il manifest non indica il KID: inserisci una sola Key"
            return .text(404, "no key")
        }
        return ProxyResponse(status: 200, contentType: "application/octet-stream", body: key)
    }

    private func servePlaylist(_ url: URL) async -> ProxyResponse {
        let response = await UpstreamHTTP.get(url, userAgent: config.userAgent)
        guard response.status == 200 else {
            fetchIssue = response.status == 0 ? "Manifest non raggiungibile" : "Il server del manifest risponde \(response.status)"
            return .text(response.status == 0 ? 502 : response.status, "upstream \(response.status)")
        }
        let base = base
        let rewriter = HLSRewriter(
            ivOverride: config.ivOverride,
            playlistURL: { self.localPlaylist($0) },
            keyURL: { "\(base)/k/\($0 ?? "none")" }
        )
        do {
            let output = try rewriter.rewrite(String(decoding: response.data, as: UTF8.self), baseURL: response.finalURL)
            if !output.variants.isEmpty {
                status.variants = output.variants
            } else {
                status.isLive = output.isLive
            }
            fetchIssue = nil
            if output.missingIV {
                ivIssue = "Il manifest non contiene l'IV: se il video è corrotto inserisci quello della licenza"
            }
            return ProxyResponse(status: 200, contentType: "application/vnd.apple.mpegurl", body: Data(output.text.utf8))
        } catch {
            fetchIssue = error.localizedDescription
            return .text(502, "rewrite failed")
        }
    }
}
