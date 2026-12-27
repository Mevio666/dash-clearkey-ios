import Foundation

/// Consegna a FFmpeg il manifest VOD riscritto (vedi StaticDashRewriter).
/// Passa da HTTP e non da un file perché dashdec copia User-Agent e cookie per i
/// segmenti dalla connessione del manifest. `Accept-Ranges: bytes` rende lo stream
/// "seekable" per KSPlayer: slider di posizione invece di "Live Streaming".
actor StaticDashServer {
    private let manifest: Data
    private let headers: [(name: String, value: String)]
    private let token = UUID().uuidString.lowercased()
    private var server: LocalHTTPServer?

    /// nil se il manifest non è un VOD o se FFmpeg lo apre già bene da solo.
    init?(_ upstream: UpstreamManifest) {
        let document = upstream.document
        guard document.attr("type")?.lowercased() != "dynamic",
              StaticDashRewriter.hasUnsupportedText(document) || !upstream.acceptsRanges
        else {
            return nil
        }
        manifest = StaticDashRewriter.rewrite(document, mpdURL: upstream.finalURL)
        // FFmpeg confronta il dominio alla lettera (niente punto iniziale) con "host[:porta]".
        let port = upstream.finalURL.port.map { ":\($0)" } ?? ""
        headers = [(name: "Accept-Ranges", value: "bytes")] + upstream.cookies.map { cookie in
            let domain = cookie.domain.drop { $0 == "." } + port
            return (name: "Set-Cookie", value: "\(cookie.name)=\(cookie.value); path=\(cookie.path); domain=\(domain)")
        }
    }

    /// Avvia (o riavvia) il server e restituisce l'URL del manifest. Un ascolto nuovo a
    /// ogni apertura: iOS può chiudere il socket quando l'app è sospesa.
    func open() async throws -> URL {
        close()
        let path = "/\(token)/manifest.mpd"
        let response = ProxyResponse(status: 200, contentType: "application/dash+xml", body: manifest, headers: headers)
        let server = LocalHTTPServer { request, _ in
            guard request.method == "GET" || request.method == "HEAD" else {
                return .text(405, "method not allowed")
            }
            return request.path == path ? response : .text(404, "not found")
        }
        self.server = server
        let port = try await server.start()
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else {
            throw URLError(.badURL)
        }
        return url
    }

    func close() {
        server?.stop()
        server = nil
    }
}
