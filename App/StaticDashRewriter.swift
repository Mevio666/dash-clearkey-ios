import Foundation

/// Riscrittura dei manifest DASH VOD (`type="static"`) che FFmpeg 6.1 non apre da solo.
///
/// - Sottotitoli testuali (WebVTT, TTML…): dashdec apre TUTTE le tracce all'avvio e
///   se una fallisce fallisce l'intero stream. FFmpegKit 6.1.x non include il demuxer
///   `webvtt` → si tolgono. Quelli in MP4 (stpp/wvtt) passano da `mov` e restano.
/// - Immagini (thumbnail): inutili al player, si tolgono.
/// - URL: il manifest arriva da 127.0.0.1, quindi ogni Representation riceve un unico
///   BaseURL assoluto; i segmenti vanno direttamente dalla CDN a FFmpeg.
enum StaticDashRewriter {
    /// true se il manifest contiene tracce che farebbero fallire l'apertura.
    static func hasUnsupportedText(_ mpd: XElement) -> Bool {
        mpd.children(named: "Period").contains { period in
            period.children(named: "AdaptationSet").contains { set in
                set.children(named: "Representation").contains { isUnsupportedText($0, in: set) }
            }
        }
    }

    static func rewrite(_ original: XElement, mpdURL: URL) -> Data {
        let mpd = original.deepCopy()
        let mpdBase = takeBase(of: mpd, against: mpdURL)
        mpd.children.removeAll { $0.localName == "Location" }
        for period in mpd.children(named: "Period") {
            let periodBase = takeBase(of: period, against: mpdBase)
            for set in period.children(named: "AdaptationSet") {
                let setBase = takeBase(of: set, against: periodBase)
                let hadRepresentations = set.child(named: "Representation") != nil
                set.children.removeAll {
                    $0.localName == "Representation" && (isUnsupportedText($0, in: set) || isImage($0, in: set))
                }
                if hadRepresentations, set.child(named: "Representation") == nil {
                    period.children.removeAll { $0 === set }
                    continue
                }
                for representation in set.children(named: "Representation") {
                    var base = takeBase(of: representation, against: setBase)
                    let segmented = [representation, set, period].contains {
                        $0.child(named: "SegmentTemplate") != nil || $0.child(named: "SegmentList") != nil
                    }
                    // Con i segmenti conta solo la cartella; altrimenti il BaseURL è il file stesso.
                    if segmented, let directory = URL(string: "./", relativeTo: base) {
                        base = directory.absoluteURL
                    }
                    representation.children.insert(XElement(name: "BaseURL", text: base.absoluteString), at: 0)
                }
            }
        }
        return mpd.serializedDocument()
    }

    /// Toglie i BaseURL dell'elemento e restituisce il primo, risolto.
    private static func takeBase(of element: XElement, against parent: URL) -> URL {
        let text = element.child(named: "BaseURL")?.text ?? ""
        element.children.removeAll { $0.localName == "BaseURL" }
        guard !text.isEmpty, let url = URL(string: text, relativeTo: parent) else {
            return parent
        }
        return url.absoluteURL
    }

    private static func mimeType(_ representation: XElement, in set: XElement) -> String {
        (representation.attr("mimeType") ?? set.attr("mimeType") ?? "").lowercased()
    }

    private static func isUnsupportedText(_ representation: XElement, in set: XElement) -> Bool {
        let mime = mimeType(representation, in: set)
        let kind = (representation.attr("contentType") ?? set.attr("contentType") ?? "").lowercased()
        return (kind == "text" || mime.hasPrefix("text/") || mime.contains("ttml")) && !mime.hasSuffix("/mp4")
    }

    private static func isImage(_ representation: XElement, in set: XElement) -> Bool {
        mimeType(representation, in: set).hasPrefix("image/")
            || (representation.attr("contentType") ?? set.attr("contentType"))?.lowercased() == "image"
    }
}
