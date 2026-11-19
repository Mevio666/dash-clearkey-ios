import Foundation

/// DOM XML minimale: quanto basta per leggere un MPD, modificarlo e
/// riserializzarlo (usato dal proxy live, vedi LiveDashProxy.swift).
/// - nomi qualificati conservati così come sono ("cenc:pssh");
/// - testo conservato solo se non è solo spazi (BaseURL, ecc.);
/// - attributi in ordine alfabetico (XMLParser li consegna in un dizionario).
final class XElement {
    var name: String
    var attributes: [(name: String, value: String)]
    var children: [XElement]
    var text: String

    init(name: String, attributes: [(name: String, value: String)] = [], children: [XElement] = [], text: String = "") {
        self.name = name
        self.attributes = attributes
        self.children = children
        self.text = text
    }

    /// Nome senza prefisso di namespace ("cenc:pssh" → "pssh").
    var localName: String {
        if let colon = name.lastIndex(of: ":") {
            return String(name[name.index(after: colon)...])
        }
        return name
    }

    func attr(_ key: String) -> String? {
        attributes.first { $0.name == key }?.value
    }

    func setAttr(_ key: String, _ value: String?) {
        if let index = attributes.firstIndex(where: { $0.name == key }) {
            if let value {
                attributes[index].value = value
            } else {
                attributes.remove(at: index)
            }
        } else if let value {
            attributes.append((name: key, value: value))
        }
    }

    func children(named local: String) -> [XElement] {
        children.filter { $0.localName == local }
    }

    func child(named local: String) -> XElement? {
        children.first { $0.localName == local }
    }

    /// Rimuove ricorsivamente tutti i discendenti con questi nomi locali.
    func removeDescendants(named locals: Set<String>) {
        children.removeAll { locals.contains($0.localName) }
        for child in children {
            child.removeDescendants(named: locals)
        }
    }

    func deepCopy() -> XElement {
        XElement(name: name, attributes: attributes, children: children.map { $0.deepCopy() }, text: text)
    }

    // MARK: Serializzazione

    func serializedDocument() -> Data {
        var out = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        write(into: &out)
        return Data(out.utf8)
    }

    private func write(into out: inout String) {
        out += "<"
        out += name
        for attribute in attributes {
            out += " "
            out += attribute.name
            out += "=\""
            out += XElement.escape(attribute.value)
            out += "\""
        }
        if children.isEmpty, text.isEmpty {
            out += "/>"
            return
        }
        out += ">"
        out += XElement.escape(text)
        for child in children {
            child.write(into: &out)
        }
        out += "</"
        out += name
        out += ">"
    }

    static func escape(_ value: String) -> String {
        var result = ""
        result.reserveCapacity(value.count)
        for character in value {
            switch character {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            default: result.append(character)
            }
        }
        return result
    }

    // MARK: Parsing

    static func parse(_ data: Data) -> XElement? {
        let builder = XElementBuilder()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        parser.shouldResolveExternalEntities = false
        parser.delegate = builder
        guard parser.parse() else {
            return nil
        }
        return builder.root
    }
}

private final class XElementBuilder: NSObject, XMLParserDelegate {
    var root: XElement?
    private var stack: [XElement] = []

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:])
    {
        let attributes = attributeDict
            .map { (name: $0.key, value: $0.value) }
            .sorted { $0.name < $1.name }
        let element = XElement(name: qName ?? elementName, attributes: attributes)
        if let parent = stack.last {
            parent.children.append(element)
        } else {
            root = element
        }
        stack.append(element)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        stack.last?.text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard let element = stack.popLast() else {
            return
        }
        let trimmed = element.text.trimmingCharacters(in: .whitespacesAndNewlines)
        element.text = trimmed
    }
}
