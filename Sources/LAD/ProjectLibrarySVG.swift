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
        // The bytes are checked as UTF-8, so that must be how every reader
        // reads them: a byte order mark must agree, null characters would
        // mean UTF-16 to some, and so must a declared encoding.
        var bytes = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data
        guard !bytes.contains(0), String(data: bytes, encoding: .utf8) != nil else { return "text that isn't UTF-8" }
        // Browsers read a declaration by looser rules than XML's, so
        // anything that starts like one must be exactly one.
        if bytes.starts(with: Array("<?xml".utf8)) {
            guard let end = bytes.range(of: Data("?>".utf8)),
                  let encoding = declaredEncoding(String(decoding: bytes[..<end.upperBound], as: UTF8.self)) else {
                return "XML that isn't well-formed"
            }
            guard ["utf-8", "utf8"].contains(encoding) ||
                    (asciiEncodings.contains(encoding) && data.allSatisfy { $0 < 0x80 }) else { return "an encoding other than UTF-8" }
            bytes = bytes[end.upperBound...]
        }
        guard plainDocumentTypes(bytes) else { return "a document type that declares more than plain text entities" }
        // Under this declaration the parser can't read the text as anything
        // else, and refuses any further declaration.
        let parser = XMLParser(data: Data(#"<?xml version="1.0" encoding="UTF-8"?>"#.utf8) + bytes)
        let inspector = Inspector()
        parser.delegate = inspector
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        let parsed = parser.parse()
        if let found = inspector.found { return found }
        guard parsed, inspector.sawRoot else { return "XML that isn't well-formed" }
        return nil
    }

    /// Encodings, by their names in lowercase, that read ASCII bytes as
    /// UTF-8 does. Many drawing apps declare one and write only ASCII.
    private static let asciiEncodings: Set<String> = ["us-ascii", "ascii", "iso-8859-1", "windows-1252"]

    private static let declaration: NSRegularExpression = {
        let space = #"[ \t\r\n]"#
        return try! NSRegularExpression(pattern:
            #"^<\?xml\#(space)++version\#(space)*+=\#(space)*+(?:"1\.[0-9]+"|'1\.[0-9]+')"# +
            #"(?:\#(space)++encoding\#(space)*+=\#(space)*+(?:"([A-Za-z][A-Za-z0-9._-]*)"|'([A-Za-z][A-Za-z0-9._-]*)'))?"# +
            #"(?:\#(space)++standalone\#(space)*+=\#(space)*+(?:"(?:yes|no)"|'(?:yes|no)'))?\#(space)*+\?>$"#)
    }()

    /// The encoding an XML declaration names, in lowercase, or UTF-8 when it
    /// names none; nil when the text isn't an XML declaration.
    private static func declaredEncoding(_ text: String) -> String? {
        guard let match = declaration.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        let name = [1, 2].lazy.compactMap { Range(match.range(at: $0), in: text) }.first
        return name.map { text[$0].lowercased() } ?? "utf-8"
    }

    /// XMLParser does not report every declaration in a document type's
    /// internal subset, such as external entities a browser may load, so
    /// each subset may only declare entities whose values are plain text,
    /// as drawing apps write namespace URIs. Every "<!DOCTYPE" is checked,
    /// including any inside comments. The search is by byte: a combining
    /// mark after a delimiter makes both one character to Swift, not to XML.
    private static let plainSubset = try! NSRegularExpression(pattern:
        #"^(?:\s|<!--(?:(?!--)[\s\S])*-->|<!ENTITY\s+[A-Za-z_][A-Za-z0-9_.-]*\s+(?:"[^"<&%]*"|'[^'<&%]*')\s*>)*$"#)

    private static func plainDocumentTypes(_ bytes: Data) -> Bool {
        var searched = bytes.startIndex
        while let doctype = bytes.range(of: Data("<!DOCTYPE".utf8), in: searched..<bytes.endIndex) {
            searched = doctype.upperBound
            var quote: UInt8?, opening: Data.Index?
            scan: for index in searched..<bytes.endIndex {
                let byte = bytes[index]
                if let open = quote { if byte == open { quote = nil } }
                else if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") { quote = byte }
                else if byte == UInt8(ascii: ">") { break scan }
                else if byte == UInt8(ascii: "[") { opening = index; break scan }
            }
            guard let opening else { continue }
            guard let close = bytes[(opening + 1)...].firstIndex(of: UInt8(ascii: "]")) else { return false }
            let subset = String(decoding: bytes[(opening + 1)..<close], as: UTF8.self)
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
