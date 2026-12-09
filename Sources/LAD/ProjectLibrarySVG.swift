import Foundation

/// SVG is a format web browsers open, and it can carry scripts and web
/// content that they run. A library SVG must therefore be a plain drawing:
/// well-formed UTF-8 XML whose root is an SVG element, without script or
/// embedding elements, event handlers, script or web page URLs or transforming
/// stylesheets, and whose document type declares only plain text entities.
enum ProjectLibrarySVG {
    fileprivate static let namespace = "http://www.w3.org/2000/svg"
    fileprivate static let activeElements: Set<String> = [
        "script", "iframe", "frame", "frameset", "object", "embed", "applet", "handler", "listener", "meta", "base",
        "portal", "fencedframe"
    ]
    fileprivate static let activeURLs = [
        "javascript:", "vbscript:", "livescript:", "data:text/html", "data:application/xhtml", "data:image/svg",
        "data:text/xml", "data:application/xml", "data:text/javascript", "data:application/javascript", "data:application/ecmascript"
    ]

    /// What makes the bytes more than a plain drawing, or nil when nothing does.
    static func activeContent(_ data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8) else { return "text that isn't UTF-8" }
        guard plainDocumentTypes(text) else { return "a document type that declares more than plain text entities" }
        // The bytes are checked as UTF-8, so a declared encoding must agree.
        var head = String(decoding: data.prefix(1_024), as: UTF8.self)
        if head.hasPrefix("\u{FEFF}") { head.removeFirst() }
        if head.hasPrefix("<?xml"), let end = head.range(of: "?>") {
            let declaration = head[..<end.lowerBound].lowercased()
            if let match = declaration.range(of: #"encoding\s*=\s*["'][^"']*["']"#, options: .regularExpression) {
                let value = declaration[match].split(whereSeparator: { $0 == "\"" || $0 == "'" }).dropFirst().first ?? ""
                guard value == "utf-8" || value == "utf8" else { return "an encoding other than UTF-8" }
            }
        }
        let parser = XMLParser(data: data)
        let inspector = Inspector()
        parser.delegate = inspector
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        let parsed = parser.parse()
        if let found = inspector.found { return found }
        guard parsed, inspector.sawRoot else { return "XML that isn't well-formed" }
        return nil
    }

    /// XMLParser does not report every declaration in a document type's
    /// internal subset, such as external entities a browser may load, so
    /// each subset may only declare entities whose values are plain text,
    /// as drawing apps write namespace URIs. Every "<!DOCTYPE" is checked,
    /// including any inside comments.
    private static let plainSubset = try! NSRegularExpression(pattern:
        #"^(?:\s|<!--(?:(?!--)[\s\S])*-->|<!ENTITY\s+[A-Za-z_][A-Za-z0-9_.-]*\s+(?:"[^"<&%]*"|'[^'<&%]*')\s*>)*$"#)

    private static func plainDocumentTypes(_ text: String) -> Bool {
        var searched = text.startIndex
        while let doctype = text.range(of: "<!DOCTYPE", range: searched..<text.endIndex) {
            searched = doctype.upperBound
            var index = doctype.upperBound, quote: Character?, opening: String.Index?
            scan: while index < text.endIndex {
                let character = text[index]
                if let open = quote { if character == open { quote = nil } }
                else if character == "\"" || character == "'" { quote = character }
                else if character == ">" { break scan }
                else if character == "[" { opening = index; break scan }
                index = text.index(after: index)
            }
            guard let opening else { continue }
            guard let close = text.range(of: "]", range: text.index(after: opening)..<text.endIndex) else { return false }
            let subset = String(text[text.index(after: opening)..<close.lowerBound])
            guard plainSubset.firstMatch(in: subset, range: NSRange(subset.startIndex..., in: subset)) != nil else { return false }
        }
        return true
    }
}

private final class Inspector: NSObject, XMLParserDelegate {
    var found: String?
    var sawRoot = false

    private func stop(_ parser: XMLParser, _ reason: String) {
        if found == nil { found = reason }
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        let name = elementName.lowercased()
        if !sawRoot {
            sawRoot = true
            guard name == "svg", namespaceURI == ProjectLibrarySVG.namespace else { return stop(parser, "a root that isn't an SVG drawing") }
        }
        if ProjectLibrarySVG.activeElements.contains(name) { return stop(parser, "a \(elementName) element") }
        for (key, value) in attributes {
            let local = (key.split(separator: ":").last.map(String.init) ?? key).lowercased()
            if local.hasPrefix("on") { return stop(parser, "an event handler") }
            // Browsers ignore whitespace and control characters inside URLs.
            let compact = String(String.UnicodeScalarView(value.lowercased().unicodeScalars.filter {
                !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0)
            }))
            if ProjectLibrarySVG.activeURLs.contains(where: compact.contains) { return stop(parser, "a script or web page link") }
            if local == "attributename", compact.hasPrefix("on") || compact.hasSuffix("href") {
                return stop(parser, "an animated event handler or link")
            }
        }
    }

    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
        if target.lowercased() == "xml-stylesheet" { stop(parser, "a stylesheet that transforms it") }
    }

}
