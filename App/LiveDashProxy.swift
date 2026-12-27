import Foundation
import Network

// ═══════════════════════════════════════════════════════════════════════════
// Proxy locale per DASH LIVE (SegmentTemplate + SegmentTimeline)
// ───────────────────────────────────────────────────────────────────────────
// PERCHÉ: il demuxer DASH di FFmpeg 6.1 (FFmpegKit 6.1, legato a KSPlayer
// 2.3.4) ha due bug sui live con SegmentTimeline, corretti upstream solo a
// novembre 2026 ("keep timeline position in ticks on manifest refresh",
// "compute segment bounds after refreshing manifest"):
//  1. refresh_manifest() passa il numero ASSOLUTO del segmento ($Number$ ≈
//     4 755 836) a get_segment_start_time_based_on_timeline(), che conta da 0:
//     il cur_seq_no diventa un indice relativo, get_current_fragment() lo vede
//     "old fragment" e lo riporta a "fine timeline − 60 s". Il refresh avviene a
//     OGNI segmento: durante la lettura anticipata il player riscarica segmenti
//     già letti → video e audio "tornano indietro" insieme, scatti.
//  2. un segmento non ancora pubblicato (404 al bordo live) viene SALTATO
//     (read_data: cur_seq_no++ ; goto restart) → buchi e altri scatti.
//  In più dash_read_seek() rifiuta il seek sui live → nessun timeshift.
//
// COME: FFmpeg legge http://127.0.0.1:<porta>/<token>/<gen>/manifest.mpd.
// Il proxy scarica l'MPD originale e lo riscrive così che la logica (buggata)
// di 6.1 diventi corretta:
//  • startNumber = 0 e inizio timeline CONGELATO per la sessione → numero
//    relativo e assoluto coincidono, il refresh mappa sempre sullo stesso
//    segmento (verificato con una simulazione delle funzioni C di 6.1);
//  • un SegmentTemplate per OGNI Representation, con la propria fine timeline:
//    - se la Representation non ha ancora chiesto segmenti: fine scelta in modo
//      che "fine − 60 s" (calc_cur_seg_no) cada sul segmento del ritardo voluto
//      → è così che si fa il TIMESHIFT (riapertura con un altro ritardo);
//    - dopo: fine ≥ ultimo segmento richiesto + 20 → FFmpeg non può superarla;
//  • i segmenti vengono richiesti al proxy (m/<template>/<rep>/<n>), tradotti
//    nel numero/URL reale della CDN e, al bordo live, ATTESI finché non sono
//    pubblicati invece di restituire 404.
// Ogni riapertura usa una nuova "generazione" <gen> nel percorso: le richieste
// ritardatarie della sessione precedente ricevono 410 e non sporcano lo stato.
// ═══════════════════════════════════════════════════════════════════════════

// MARK: - HTTP verso la CDN

enum UpstreamHTTP {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 60
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: configuration)
    }()

    static func get(_ url: URL, userAgent: String? = nil) async -> (status: Int, data: Data, finalURL: URL, http: HTTPURLResponse?) {
        var request = URLRequest(url: url)
        if let userAgent {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        do {
            let (data, response) = try await session.data(for: request)
            let http = response as? HTTPURLResponse
            return (http?.statusCode ?? 0, data, http?.url ?? url, http)
        } catch {
            return (0, Data(), url, nil)
        }
    }
}

// MARK: - Server HTTP locale minimale (solo 127.0.0.1)

struct ProxyRequest: Sendable {
    let method: String
    let path: String
}

struct ProxyResponse: Sendable {
    var status: Int
    var contentType: String
    var body: Data
    var headers: [(name: String, value: String)] = []

    static func text(_ status: Int, _ message: String) -> ProxyResponse {
        ProxyResponse(status: status, contentType: "text/plain; charset=utf-8", body: Data(message.utf8))
    }
}

/// Diventa "chiusa" quando il client (FFmpeg) chiude la connessione:
/// serve a interrompere le attese al bordo live quando il player si ferma.
final class ConnectionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    func markClosed() {
        lock.lock()
        closed = true
        lock.unlock()
    }
}

private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done {
            return false
        }
        done = true
        return true
    }
}

final class LocalHTTPServer: @unchecked Sendable {
    typealias Handler = @Sendable (ProxyRequest, ConnectionProbe) async -> ProxyResponse

    private let queue = DispatchQueue(label: "DashClearKey.LocalHTTPServer")
    private let handler: Handler
    private var listener: NWListener?

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    /// Avvia l'ascolto su 127.0.0.1 (porta scelta dal sistema) e la restituisce.
    func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        let once = ResumeOnce()
        let port: UInt16 = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.claim() {
                        continuation.resume(returning: listener.port?.rawValue ?? 0)
                    }
                case let .failed(error):
                    if once.claim() {
                        continuation.resume(throwing: error)
                    }
                case .cancelled:
                    if once.claim() {
                        continuation.resume(throwing: CancellationError())
                    }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        guard port != 0 else {
            throw URLError(.cannotConnectToHost)
        }
        return port
    }

    /// Smette di ascoltare e libera la porta.
    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func accept(_ connection: NWConnection) {
        let probe = ConnectionProbe()
        connection.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled:
                probe.markClosed()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveHead(connection, probe: probe, buffer: Data())
    }

    private func receiveHead(_ connection: NWConnection, probe: ConnectionProbe, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var buffer = buffer
            if let data {
                buffer.append(data)
            }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer.subdata(in: buffer.startIndex ..< end.lowerBound), as: UTF8.self)
                let requestLine = head.components(separatedBy: "\r\n").first ?? ""
                let parts = requestLine.components(separatedBy: " ")
                let request = ProxyRequest(method: parts.first ?? "GET", path: parts.count > 1 ? parts[1] : "/")
                self.watchForClose(connection, probe: probe)
                let handler = self.handler
                Task {
                    let response = await handler(request, probe)
                    self.send(response, for: request, on: connection)
                }
            } else if isComplete || error != nil || buffer.count > 64 * 1024 {
                probe.markClosed()
                connection.cancel()
            } else {
                self.receiveHead(connection, probe: probe, buffer: buffer)
            }
        }
    }

    /// Una receive sempre pendente: si completa quando FFmpeg chiude la connessione.
    private func watchForClose(_ connection: NWConnection, probe: ConnectionProbe) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] _, _, isComplete, error in
            if isComplete || error != nil {
                probe.markClosed()
            } else {
                self?.watchForClose(connection, probe: probe)
            }
        }
    }

    private func send(_ response: ProxyResponse, for request: ProxyRequest, on connection: NWConnection) {
        var head = "HTTP/1.1 \(response.status) \(LocalHTTPServer.reason(response.status))\r\n"
        head += "Content-Type: \(response.contentType)\r\n"
        head += "Content-Length: \(response.body.count)\r\n"
        head += "Cache-Control: no-cache\r\n"
        for header in response.headers {
            head += "\(header.name): \(header.value)\r\n"
        }
        head += "Connection: close\r\n\r\n"
        var data = Data(head.utf8)
        if request.method != "HEAD" {
            data.append(response.body)
        }
        connection.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 410: return "Gone"
        case 502: return "Bad Gateway"
        default: return "Status"
        }
    }
}

// MARK: - Manifest originale

/// MPD scaricato una volta sola per decidere come aprirlo (live, VOD o diretto).
struct UpstreamManifest {
    let document: XElement
    let finalURL: URL
    let acceptsRanges: Bool
    let cookies: [HTTPCookie]

    static func fetch(_ url: URL) async -> UpstreamManifest? {
        let response = await UpstreamHTTP.get(url)
        guard response.status == 200, let document = XElement.parse(response.data), document.localName == "MPD" else {
            return nil
        }
        let fields = response.http?.allHeaderFields as? [String: String] ?? [:]
        return UpstreamManifest(
            document: document,
            finalURL: response.finalURL,
            acceptsRanges: response.http?.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased().hasPrefix("bytes") == true,
            cookies: HTTPCookie.cookies(withResponseHeaderFields: fields, for: response.finalURL)
        )
    }
}

// MARK: - Modello dell'MPD

struct SegmentRef: Sendable {
    let t: Int64
    let d: Int64
}

/// Struttura dell'MPD originale: i SegmentTemplate (con SegmentTimeline) e le
/// Representation che li usano, in ordine di documento (stabile tra i refresh).
struct MPDLayout {
    struct TemplateDef {
        let isVideo: Bool
        let media: String
        let initialization: String?
        let timescale: Int64
        let presentationTimeOffset: Int64
        let segments: [(number: Int64, ref: SegmentRef)]
    }

    struct RepRef {
        let template: Int
        let id: String
        let bandwidth: Int64
        let isVideo: Bool
        let base: URL
    }

    var templates: [TemplateDef]
    var reps: [RepRef]

    /// nil se l'MPD non è nella forma supportata (SegmentTemplate completo con
    /// SegmentTimeline per ogni Representation, niente r = -1).
    static func make(from mpd: XElement, mpdURL: URL) -> MPDLayout? {
        guard let period = mpd.children(named: "Period").last else {
            return nil
        }
        let mpdBase = resolve(mpd.child(named: "BaseURL"), against: mpdURL)
        let periodBase = resolve(period.child(named: "BaseURL"), against: mpdBase)
        var templates: [TemplateDef] = []
        var templateIndexByElement: [ObjectIdentifier: Int] = [:]
        var reps: [RepRef] = []
        for adaptationSet in period.children(named: "AdaptationSet") {
            let setBase = resolve(adaptationSet.child(named: "BaseURL"), against: periodBase)
            let setIsVideo = isVideo(adaptationSet)
            for representation in adaptationSet.children(named: "Representation") {
                guard let id = representation.attr("id"), !id.isEmpty else {
                    return nil
                }
                let repIsVideo = setIsVideo || isVideo(representation)
                let templateElement = representation.child(named: "SegmentTemplate")
                    ?? adaptationSet.child(named: "SegmentTemplate")
                    ?? period.child(named: "SegmentTemplate")
                guard let templateElement else {
                    return nil
                }
                let key = ObjectIdentifier(templateElement)
                let index: Int
                if let existing = templateIndexByElement[key] {
                    index = existing
                } else {
                    guard let definition = templateDef(templateElement, isVideo: repIsVideo) else {
                        return nil
                    }
                    index = templates.count
                    templates.append(definition)
                    templateIndexByElement[key] = index
                }
                reps.append(RepRef(
                    template: index,
                    id: id,
                    bandwidth: Int64(representation.attr("bandwidth") ?? "") ?? 0,
                    isVideo: repIsVideo,
                    base: resolve(representation.child(named: "BaseURL"), against: setBase)
                ))
            }
        }
        guard !reps.isEmpty else {
            return nil
        }
        return MPDLayout(templates: templates, reps: reps)
    }

    private static func resolve(_ baseURLElement: XElement?, against base: URL) -> URL {
        guard let text = baseURLElement?.text, !text.isEmpty, let url = URL(string: text, relativeTo: base) else {
            return base
        }
        return url.absoluteURL
    }

    private static func isVideo(_ element: XElement) -> Bool {
        let kind = (element.attr("contentType") ?? "") + " " + (element.attr("mimeType") ?? "")
        return kind.lowercased().contains("video") || element.attr("width") != nil
    }

    private static func templateDef(_ element: XElement, isVideo: Bool) -> TemplateDef? {
        guard let media = element.attr("media"), let timeline = element.child(named: "SegmentTimeline") else {
            return nil
        }
        let timescale = max(1, Int64(element.attr("timescale") ?? "") ?? 1)
        let presentationTimeOffset = Int64(element.attr("presentationTimeOffset") ?? "") ?? 0
        var number = Int64(element.attr("startNumber") ?? "") ?? 1
        var time: Int64 = 0
        var segments: [(number: Int64, ref: SegmentRef)] = []
        for entry in timeline.children(named: "S") {
            if let value = entry.attr("t"), let parsed = Int64(value) {
                time = parsed
            }
            guard let duration = Int64(entry.attr("d") ?? ""), duration > 0 else {
                return nil
            }
            let repeatCount = Int64(entry.attr("r") ?? "") ?? 0
            guard repeatCount >= 0, repeatCount < 200_000 else {
                return nil // r = -1 (ripeti fino al prossimo S) non supportato
            }
            for _ in 0 ... repeatCount {
                segments.append((number: number, ref: SegmentRef(t: time, d: duration)))
                number += 1
                time += duration
            }
        }
        guard !segments.isEmpty else {
            return nil
        }
        return TemplateDef(
            isVideo: isVideo,
            media: media,
            initialization: element.attr("initialization"),
            timescale: timescale,
            presentationTimeOffset: presentationTimeOffset,
            segments: segments
        )
    }
}

/// Stato accumulato di un SegmentTemplate (unione di tutti i manifest letti).
struct TimelineTemplateState {
    let isVideo: Bool
    var media: String
    var initialization: String?
    let timescale: Int64
    let presentationTimeOffset: Int64
    /// Numero assoluto che diventa il segmento 0 per FFmpeg (congelato per la sessione).
    let frozenStart: Int64
    var segments: [Int64: SegmentRef]
    var firstListed: Int64
    var lastListed: Int64
    var lastListedChangedAt: Date

    init(_ definition: MPDLayout.TemplateDef) {
        isVideo = definition.isVideo
        media = definition.media
        initialization = definition.initialization
        timescale = definition.timescale
        presentationTimeOffset = definition.presentationTimeOffset
        frozenStart = definition.segments.first?.number ?? 0
        var segments: [Int64: SegmentRef] = [:]
        for entry in definition.segments {
            segments[entry.number] = entry.ref
        }
        self.segments = segments
        firstListed = definition.segments.first?.number ?? 0
        lastListed = definition.segments.last?.number ?? 0
        lastListedChangedAt = Date()
    }

    mutating func merge(_ definition: MPDLayout.TemplateDef) {
        media = definition.media
        initialization = definition.initialization
        for entry in definition.segments where entry.number >= frozenStart {
            segments[entry.number] = entry.ref
        }
        if let first = definition.segments.first?.number {
            firstListed = max(frozenStart, first)
        }
        if let last = definition.segments.last?.number, last > lastListed {
            lastListed = last
            lastListedChangedAt = Date()
        }
    }

    /// Segmento n: dalla timeline nota, altrimenti estrapolato con l'ultima durata.
    func segment(_ number: Int64) -> SegmentRef {
        if let known = segments[number] {
            return known
        }
        if number > lastListed, let last = segments[lastListed] {
            return SegmentRef(t: last.t + last.d * (number - lastListed), d: last.d)
        }
        if let first = segments[frozenStart] {
            return SegmentRef(t: first.t - first.d * (frozenStart - number), d: first.d)
        }
        return SegmentRef(t: 0, d: timescale)
    }

    func seconds(_ ticks: Int64) -> Double {
        Double(ticks - presentationTimeOffset) / Double(timescale)
    }

    func ticks(_ seconds: Double) -> Int64 {
        Int64((seconds * Double(timescale)).rounded(.down)) + presentationTimeOffset
    }

    /// Numero del segmento che contiene l'istante (secondi di media).
    func number(containing seconds: Double) -> Int64 {
        let target = ticks(seconds)
        let last = segment(lastListed)
        if target >= last.t {
            return lastListed + (target - last.t) / max(1, last.d)
        }
        var low = frozenStart
        var high = lastListed
        if target < segment(low).t {
            return low
        }
        while high - low > 1 {
            let middle = low + (high - low) / 2
            if segment(middle).t <= target {
                low = middle
            } else {
                high = middle
            }
        }
        return low
    }

    var segmentSeconds: Double {
        Double(segment(lastListed).d) / Double(timescale)
    }

    var listedEdgeSeconds: Double {
        let last = segment(lastListed)
        return seconds(last.t + last.d)
    }

    var windowStartSeconds: Double {
        seconds(segment(firstListed).t)
    }
}

enum DashTemplate {
    /// Sostituisce $RepresentationID$, $Number$, $Time$, $Bandwidth$ (anche con
    /// formato tipo $Number%05d$) e $$ in un template SegmentTemplate.
    static func fill(_ template: String, representationID: String, number: Int64, time: Int64, bandwidth: Int64) -> String {
        var output = ""
        var index = template.startIndex
        while index < template.endIndex {
            let character = template[index]
            guard character == "$" else {
                output.append(character)
                index = template.index(after: index)
                continue
            }
            let afterDollar = template.index(after: index)
            guard let close = template[afterDollar...].firstIndex(of: "$") else {
                output += template[index...]
                break
            }
            let token = String(template[afterDollar ..< close])
            if token.isEmpty {
                output += "$"
            } else {
                let pieces = token.split(separator: "%", maxSplits: 1).map(String.init)
                let name = pieces[0]
                let format = pieces.count > 1 ? pieces[1] : nil
                switch name {
                case "RepresentationID":
                    output += representationID
                case "Number":
                    output += formatted(number, format)
                case "Time":
                    output += formatted(time, format)
                case "Bandwidth":
                    output += formatted(bandwidth, format)
                default:
                    output += "$" + token + "$"
                }
            }
            index = template.index(after: close)
        }
        return output
    }

    private static func formatted(_ value: Int64, _ format: String?) -> String {
        let text = String(value)
        guard let format, format.hasSuffix("d") else {
            return text
        }
        let width = Int(format.dropLast().drop { $0 == "0" }) ?? 0
        return text.count >= width ? text : String(repeating: "0", count: width - text.count) + text
    }

    /// Durata ISO 8601 (es. "PT2H", "PT3.84S", "P1DT2H30M") in secondi.
    static func isoDuration(_ value: String?) -> Double? {
        guard var text = value?.uppercased(), text.hasPrefix("P") else {
            return nil
        }
        text.removeFirst()
        var total = 0.0
        var number = ""
        var inTimePart = false
        for character in text {
            if character == "T" {
                inTimePart = true
                continue
            }
            if character.isNumber || character == "." {
                number.append(character)
                continue
            }
            guard let amount = Double(number) else {
                return nil
            }
            number = ""
            switch character {
            case "Y": total += amount * 365 * 86400
            case "M": total += inTimePart ? amount * 60 : amount * 30 * 86400
            case "W": total += amount * 7 * 86400
            case "D": total += amount * 86400
            case "H": total += amount * 3600
            case "S": total += amount
            default: return nil
            }
        }
        return total
    }
}

// MARK: - Sessione live

actor LiveDashSession {
    struct Snapshot: Sendable {
        let generation: Int
        let windowStart: Double
        let liveEdge: Double
        /// Inizio (secondi di media) del primo segmento dell'apertura corrente.
        let openStart: Double?
        let minDelay: Double
        let segmentSeconds: Double
    }

    nonisolated let upstreamURL: URL
    nonisolated let timeShiftDepth: Double

    private var document: XElement
    private var layout: MPDLayout
    private var templates: [TimelineTemplateState]
    private var fetchedAt: Date
    private let minimumUpdatePeriod: Double
    private var refreshTask: Task<Void, Never>?

    // Stato dell'apertura corrente (una "generazione" per ogni riapertura)
    private var generation = 1
    private var requestedDelay: Double?
    private var openTargets: [Int: Int64]?
    private var openStart: Double?
    private var maxRequested: [String: Int64] = [:]
    private var initCache: [String: Data] = [:]

    private init(upstreamURL: URL, document: XElement, layout: MPDLayout) {
        self.upstreamURL = upstreamURL
        self.document = document
        self.layout = layout
        templates = layout.templates.map { TimelineTemplateState($0) }
        timeShiftDepth = DashTemplate.isoDuration(document.attr("timeShiftBufferDepth")) ?? 0
        minimumUpdatePeriod = DashTemplate.isoDuration(document.attr("minimumUpdatePeriod")) ?? 2
        fetchedAt = Date()
    }

    /// Crea la sessione solo per MPD dinamici con SegmentTimeline; altrimenti nil
    /// (VOD: vedi StaticDashServer; per il resto il player apre l'URL originale).
    static func create(upstream: URL, manifest: UpstreamManifest) -> LiveDashSession? {
        let document = manifest.document
        guard document.attr("type")?.lowercased() == "dynamic",
              let layout = MPDLayout.make(from: document, mpdURL: manifest.finalURL)
        else {
            return nil
        }
        return LiveDashSession(upstreamURL: upstream, document: document, layout: layout)
    }

    func currentGeneration() -> Int {
        generation
    }

    /// Prepara una nuova apertura con il ritardo dal live indicato (nil = al live).
    /// Restituisce la generazione da usare nell'URL del manifest.
    func beginOpen(delay: Double?) -> Int {
        generation += 1
        requestedDelay = delay
        openTargets = nil
        openStart = nil
        maxRequested = [:]
        return generation
    }

    func snapshot() async -> Snapshot {
        await ensureFresh(maxAge: max(2, minimumUpdatePeriod))
        let video = templates[videoTemplateIndex]
        return Snapshot(
            generation: generation,
            windowStart: video.windowStartSeconds,
            liveEdge: liveEdge(now: Date()),
            openStart: openStart,
            minDelay: minDelay,
            segmentSeconds: segmentSeconds
        )
    }

    // MARK: Richieste HTTP dal player

    func handle(_ components: [String], probe: ConnectionProbe) async -> ProxyResponse {
        guard let first = components.first, let requestGeneration = Int(first) else {
            return .text(404, "not found")
        }
        guard requestGeneration == generation else {
            return .text(410, "stale generation")
        }
        let rest = Array(components.dropFirst())
        let kind = rest.first ?? ""
        switch kind {
        case "manifest.mpd":
            await ensureFresh(maxAge: max(1, minimumUpdatePeriod / 2))
            guard requestGeneration == generation else {
                return .text(410, "stale generation")
            }
            return ProxyResponse(status: 200, contentType: "application/dash+xml", body: servedManifest(now: Date()))
        case "i":
            guard rest.count >= 3, let index = Int(rest[1]), templates.indices.contains(index) else {
                return .text(404, "bad init path")
            }
            let repID = rest[2].removingPercentEncoding ?? rest[2]
            return await fetchInit(template: index, repID: repID)
        case "m":
            guard rest.count >= 4, let index = Int(rest[1]), templates.indices.contains(index),
                  let relative = Int64(rest[3]), relative >= 0
            else {
                return .text(404, "bad media path")
            }
            let repID = rest[2].removingPercentEncoding ?? rest[2]
            return await fetchMedia(template: index, repID: repID, relative: relative, generation: requestGeneration, probe: probe)
        default:
            return .text(404, "not found")
        }
    }

    private func fetchInit(template index: Int, repID: String) async -> ProxyResponse {
        guard let url = cdnURL(template: index, repID: repID, number: nil) else {
            return .text(404, "unknown representation")
        }
        if let cached = initCache[url.absoluteString] {
            return ProxyResponse(status: 200, contentType: "video/mp4", body: cached)
        }
        for attempt in 0 ..< 3 {
            let response = await UpstreamHTTP.get(url)
            if response.status == 200 {
                initCache[url.absoluteString] = response.data
                return ProxyResponse(status: 200, contentType: "video/mp4", body: response.data)
            }
            if attempt < 2 {
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        return .text(502, "init unavailable")
    }

    private func fetchMedia(template index: Int, repID: String, relative: Int64, generation requestGeneration: Int, probe: ConnectionProbe) async -> ProxyResponse {
        let number = templates[index].frozenStart + relative
        maxRequested[repID] = max(maxRequested[repID] ?? number, number)
        guard let url = cdnURL(template: index, repID: repID, number: number) else {
            return .text(404, "unknown representation")
        }
        // Solo al bordo live si aspetta la pubblicazione; più indietro un errore è un errore.
        let mayWait = number >= templates[index].lastListed - 1
        let deadline = Date().addingTimeInterval(max(20, 5 * segmentSeconds))
        while true {
            if probe.isClosed || requestGeneration != generation {
                return .text(410, "cancelled")
            }
            let response = await UpstreamHTTP.get(url)
            if response.status == 200 {
                return ProxyResponse(status: 200, contentType: "video/mp4", body: response.data)
            }
            let retryable = response.status == 0 || response.status == 404 || response.status == 412
                || response.status == 425 || response.status >= 500
            if retryable, mayWait || response.status == 0 || response.status >= 500, Date() < deadline {
                try? await Task.sleep(nanoseconds: 500_000_000)
                continue
            }
            return .text(response.status == 0 ? 502 : response.status, "upstream \(response.status)")
        }
    }

    private func cdnURL(template index: Int, repID: String, number: Int64?) -> URL? {
        guard let rep = layout.reps.first(where: { $0.id == repID && $0.template == index }) else {
            return nil
        }
        let template = templates[index]
        let pattern: String
        if number == nil {
            guard let initialization = template.initialization else {
                return nil
            }
            pattern = initialization
        } else {
            pattern = template.media
        }
        let segmentNumber = number ?? 0
        let filled = DashTemplate.fill(
            pattern,
            representationID: repID,
            number: segmentNumber,
            time: template.segment(segmentNumber).t,
            bandwidth: rep.bandwidth
        )
        return URL(string: filled, relativeTo: rep.base)?.absoluteURL
    }

    // MARK: Manifest riscritto

    private func servedManifest(now: Date) -> Data {
        let targets = resolvedOpenTargets(now: now)
        let mpd = document.deepCopy()
        mpd.removeDescendants(named: ["Location", "PatchLocation", "BaseURL", "UTCTiming", "ContentProtection",
                                      "ProducerReferenceTime", "EventStream", "InbandEventStream"])
        mpd.setAttr("xsi:schemaLocation", nil)
        if mpd.attr("xmlns") == nil {
            mpd.setAttr("xmlns", "urn:mpeg:dash:schema:mpd:2011")
        }
        let periods = mpd.children(named: "Period")
        if let lastPeriod = periods.last, periods.count > 1 {
            mpd.children.removeAll { $0.localName == "Period" && $0 !== lastPeriod }
        }
        guard let period = mpd.children(named: "Period").last else {
            return mpd.serializedDocument()
        }
        period.children.removeAll { $0.localName == "SegmentTemplate" }
        var repIndex = 0
        for adaptationSet in period.children(named: "AdaptationSet") {
            adaptationSet.children.removeAll { $0.localName == "SegmentTemplate" }
            var removed = Set<ObjectIdentifier>()
            for representation in adaptationSet.children(named: "Representation") {
                defer { repIndex += 1 }
                guard repIndex < layout.reps.count else {
                    removed.insert(ObjectIdentifier(representation))
                    continue
                }
                let ref = layout.reps[repIndex]
                representation.children.removeAll { $0.localName == "SegmentTemplate" }
                representation.children.insert(segmentTemplateElement(for: ref, targets: targets), at: 0)
            }
            adaptationSet.children.removeAll { removed.contains(ObjectIdentifier($0)) }
        }
        return mpd.serializedDocument()
    }

    private func segmentTemplateElement(for ref: MPDLayout.RepRef, targets: [Int: Int64]) -> XElement {
        let template = templates[ref.template]
        var attributes: [(name: String, value: String)] = [
            (name: "timescale", value: String(template.timescale)),
            (name: "presentationTimeOffset", value: String(template.presentationTimeOffset)),
            (name: "startNumber", value: "0"),
            (name: "media", value: "m/\(ref.template)/$RepresentationID$/$Number$"),
        ]
        if template.initialization != nil {
            attributes.append((name: "initialization", value: "i/\(ref.template)/$RepresentationID$"))
        }
        let last = servedLast(template: ref.template, repID: ref.id, targets: targets)
        let timeline = XElement(name: "SegmentTimeline", children: timelineEntries(template: ref.template, through: last))
        return XElement(name: "SegmentTemplate", attributes: attributes, children: [timeline])
    }

    /// Ultimo segmento (assoluto) da elencare per questa Representation.
    private func servedLast(template index: Int, repID: String, targets: [Int: Int64]) -> Int64 {
        let template = templates[index]
        let target = targets[index] ?? template.lastListed
        // FFmpeg 6.1 (calc_cur_seg_no) parte dal primo segmento con inizio > fine − 60 s:
        // la fine va messa nell'intervallo [inizio(target−1), inizio(target)) + 60 s.
        let limit = template.segment(target).t + 60 * template.timescale
        var last = target
        while true {
            let next = template.segment(last + 1)
            if next.t + next.d < limit {
                last += 1
            } else {
                break
            }
        }
        if let requested = maxRequested[repID] {
            last = max(last, requested + 20)
        }
        return last
    }

    private func timelineEntries(template index: Int, through last: Int64) -> [XElement] {
        let template = templates[index]
        var entries: [XElement] = []
        var runStart: SegmentRef?
        var runCount: Int64 = 0
        var expectedNext: Int64 = 0
        var number = template.frozenStart
        while number <= last {
            let segment = template.segment(number)
            if let start = runStart, segment.d == start.d, segment.t == expectedNext {
                runCount += 1
            } else {
                if let start = runStart {
                    entries.append(timelineEntry(start, count: runCount))
                }
                runStart = segment
                runCount = 1
            }
            expectedNext = segment.t + segment.d
            number += 1
        }
        if let start = runStart {
            entries.append(timelineEntry(start, count: runCount))
        }
        return entries
    }

    private func timelineEntry(_ start: SegmentRef, count: Int64) -> XElement {
        var attributes: [(name: String, value: String)] = [
            (name: "t", value: String(start.t)),
            (name: "d", value: String(start.d)),
        ]
        if count > 1 {
            attributes.append((name: "r", value: String(count - 1)))
        }
        return XElement(name: "S", attributes: attributes)
    }

    /// Segmento di partenza per ogni template, fissato alla prima richiesta del
    /// manifest di questa apertura: tutte le Representation partono allineate.
    private func resolvedOpenTargets(now: Date) -> [Int: Int64] {
        if let openTargets {
            return openTargets
        }
        let targetTime = liveEdge(now: now) - clampedDelay(requestedDelay, now: now)
        let video = templates[videoTemplateIndex]
        let videoTarget = max(video.frozenStart + 1, video.number(containing: targetTime))
        let anchor = video.seconds(video.segment(videoTarget).t)
        var targets: [Int: Int64] = [:]
        for (index, template) in templates.enumerated() {
            guard index != videoTemplateIndex else {
                targets[index] = videoTarget
                continue
            }
            // Audio & co.: il segmento con l'inizio PIÙ VICINO a quello video.
            // (Con "quello che contiene l'istante" l'audio, che qui inizia 8 ms dopo
            // il video, partiva un segmento prima: 3,8 s di scarto A/V all'avvio,
            // misurato con ffmpeg sul live reale.)
            let containing = template.number(containing: anchor)
            let following = containing + 1
            let distanceContaining = abs(template.seconds(template.segment(containing).t) - anchor)
            let distanceFollowing = abs(template.seconds(template.segment(following).t) - anchor)
            let best = distanceFollowing < distanceContaining ? following : containing
            targets[index] = max(template.frozenStart + 1, best)
        }
        openTargets = targets
        openStart = anchor
        return targets
    }

    // MARK: Tempo e ritardo

    private var videoTemplateIndex: Int {
        templates.firstIndex { $0.isVideo } ?? 0
    }

    private var segmentSeconds: Double {
        templates[videoTemplateIndex].segmentSeconds
    }

    /// Ritardo minimo dal bordo live: 3 segmenti (come il liveDelay di dash.js).
    private var minDelay: Double {
        max(6, 3 * segmentSeconds)
    }

    private func liveEdge(now: Date) -> Double {
        let video = templates[videoTemplateIndex]
        let sinceChange = max(0, now.timeIntervalSince(video.lastListedChangedAt))
        return video.listedEdgeSeconds + min(sinceChange, video.segmentSeconds)
    }

    private func clampedDelay(_ requested: Double?, now: Date) -> Double {
        let minimum = minDelay
        let window = liveEdge(now: now) - templates[videoTemplateIndex].windowStartSeconds
        let maximum = max(minimum, window - 2 * segmentSeconds)
        guard let requested else {
            return minimum
        }
        return min(max(requested, minimum), maximum)
    }

    // MARK: Refresh dell'MPD originale

    private func ensureFresh(maxAge: Double) async {
        if Date().timeIntervalSince(fetchedAt) < maxAge {
            return
        }
        if let refreshTask {
            await refreshTask.value
            return
        }
        let task = Task { await self.refreshUpstream() }
        refreshTask = task
        await task.value
        refreshTask = nil
    }

    private func refreshUpstream() async {
        let response = await UpstreamHTTP.get(upstreamURL)
        defer { fetchedAt = Date() }
        guard response.status == 200,
              let document = XElement.parse(response.data),
              let layout = MPDLayout.make(from: document, mpdURL: response.finalURL),
              layout.templates.count == templates.count,
              layout.reps.map(\.id) == self.layout.reps.map(\.id)
        else {
            return
        }
        self.document = document
        self.layout = layout
        for (index, definition) in layout.templates.enumerated() {
            templates[index].merge(definition)
        }
    }
}

// MARK: - Registro delle sessioni + server condiviso

struct LiveStreamHandle: Sendable {
    let session: LiveDashSession
    let token: String
    let baseURL: URL
    let supportsTimeshift: Bool
    let initialGeneration: Int

    func manifestURL(generation: Int) -> URL {
        URL(string: "\(generation)/manifest.mpd", relativeTo: baseURL)?.absoluteURL ?? baseURL
    }
}

actor LiveDashProxy {
    static let shared = LiveDashProxy()

    private var sessions: [String: LiveDashSession] = [:]
    private var server: LocalHTTPServer?
    private var startTask: Task<UInt16, Error>?

    func register(_ session: LiveDashSession) async throws -> LiveStreamHandle {
        let port = try await serverPort()
        let token = UUID().uuidString.lowercased()
        sessions[token] = session
        guard let baseURL = URL(string: "http://127.0.0.1:\(port)/\(token)/") else {
            throw URLError(.badURL)
        }
        let generation = await session.currentGeneration()
        return LiveStreamHandle(
            session: session,
            token: token,
            baseURL: baseURL,
            supportsTimeshift: session.timeShiftDepth >= 60,
            initialGeneration: generation
        )
    }

    func unregister(token: String) {
        sessions[token] = nil
    }

    private func serverPort() async throws -> UInt16 {
        if let startTask {
            return try await startTask.value
        }
        let task = Task<UInt16, Error> {
            let server = LocalHTTPServer { request, probe in
                await LiveDashProxy.shared.route(request, probe: probe)
            }
            let port = try await server.start()
            self.server = server
            return port
        }
        startTask = task
        do {
            return try await task.value
        } catch {
            startTask = nil
            throw error
        }
    }

    func route(_ request: ProxyRequest, probe: ConnectionProbe) async -> ProxyResponse {
        guard request.method == "GET" || request.method == "HEAD" else {
            return .text(405, "method not allowed")
        }
        let path = request.path.components(separatedBy: "?").first ?? request.path
        let components = path.split(separator: "/").map(String.init)
        guard components.count >= 2, let session = sessions[components[0]] else {
            return .text(404, "unknown session")
        }
        return await session.handle(Array(components.dropFirst()), probe: probe)
    }
}
