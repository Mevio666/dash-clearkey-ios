import Foundation

// Test di StaticDashRewriter (solo Foundation).
// swiftc App/MiniXML.swift App/StaticDashRewriter.swift Tests/staticdash/main.swift -o /tmp/t && /tmp/t
// Con due argomenti (file.mpd, URL) stampa il manifest riscritto: utile per provarlo con ffprobe.

let arguments = CommandLine.arguments
if arguments.count == 3 {
    let document = XElement.parse(try Data(contentsOf: URL(fileURLWithPath: arguments[1])))!
    print(String(decoding: StaticDashRewriter.rewrite(document, mpdURL: URL(string: arguments[2])!), as: UTF8.self))
    exit(0)
}

var failures = 0
func check(_ condition: Bool, _ name: String) {
    print(condition ? "ok   \(name)" : "FAIL \(name)")
    if !condition { failures += 1 }
}

let mpdURL = URL(string: "https://cdn.example/vod/film/manifest.mpd?token=a/b")!
func parse(_ body: String) -> XElement {
    XElement.parse(Data("<MPD type=\"static\">\(body)</MPD>".utf8))!
}
func bases(_ body: String) -> [String] {
    let mpd = XElement.parse(StaticDashRewriter.rewrite(parse(body), mpdURL: mpdURL))!
    return mpd.children(named: "Period").flatMap { $0.children(named: "AdaptationSet") }
        .flatMap { $0.children(named: "Representation") }
        .map { rep in rep.attr("id")! + " " + rep.children(named: "BaseURL").map(\.text).joined(separator: "|") }
}
let template = "<SegmentTemplate media=\"$Number$.m4s\"/>"
let video = "<AdaptationSet contentType=\"video\" mimeType=\"video/mp4\">\(template)<Representation id=\"v\"/></AdaptationSet>"
let vtt = "<AdaptationSet contentType=\"text\" mimeType=\"text/vtt\"><Representation id=\"t\">\(template)</Representation></AdaptationSet>"
let vttOnRep = "<AdaptationSet><Representation id=\"t\" mimeType=\"text/vtt\">\(template)</Representation></AdaptationSet>"
let mp4Text = "<AdaptationSet contentType=\"text\" mimeType=\"application/mp4\">\(template)<Representation id=\"s\" codecs=\"wvtt\"/></AdaptationSet>"
let image = "<AdaptationSet contentType=\"image\" mimeType=\"image/jpeg\">\(template)<Representation id=\"i\"/></AdaptationSet>"
let root = "https://cdn.example/vod/film/"

check(StaticDashRewriter.hasUnsupportedText(parse("<Period>\(video)\(vtt)</Period>")), "WebVTT riconosciuto")
check(StaticDashRewriter.hasUnsupportedText(parse("<Period>\(vttOnRep)</Period>")), "WebVTT sulla Representation")
check(!StaticDashRewriter.hasUnsupportedText(parse("<Period>\(video)\(mp4Text)\(image)</Period>")), "sottotitoli MP4 supportati")
check(bases("<Period>\(video)\(vtt)\(vttOnRep)\(mp4Text)\(image)</Period>") == ["v \(root)", "s \(root)"], "tolti solo testo e immagini, base senza query")
check(bases("<Period>\(video)</Period><Period>\(video)</Period>").count == 2, "tutti i Period restano")
check(bases("<BaseURL>a/</BaseURL><Period><BaseURL>b/</BaseURL>\(video)</Period>") == ["v \(root)a/b/"], "BaseURL annidati")
check(bases("<BaseURL>/x/</BaseURL><Period>\(video)</Period>") == ["v https://cdn.example/x/"], "BaseURL dalla radice")
check(bases("<BaseURL>https://altra.example/y/</BaseURL><Period>\(video)</Period>") == ["v https://altra.example/y/"], "BaseURL assoluto")
check(bases("<Period><AdaptationSet mimeType=\"video/mp4\"><Representation id=\"f\"><BaseURL>f.mp4?s=1&amp;e=2</BaseURL><SegmentBase/></Representation></AdaptationSet></Period>") == ["f \(root)f.mp4?s=1&e=2"], "file unico con query")

print(failures == 0 ? "TUTTO OK" : "\(failures) FALLITI")
exit(failures == 0 ? 0 : 1)
