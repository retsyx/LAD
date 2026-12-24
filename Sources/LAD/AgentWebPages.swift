import Foundation

/// The web pages a design task may read without network access. An address the
/// agent makes up can carry the user's data to someone else's server, so these
/// are only the pages that a web search of the design's conversation found, or
/// that the user named in it.
struct AgentWebPages: Sendable {
    /// What searches found, and where those pages moved, oldest first.
    private(set) var found: [String]
    private var named: Set<String>
    static let maximumFound = 500
    private static let maximumLength = 2_048

    init(found: [String] = [], namedIn texts: [String] = []) {
        self.found = found.compactMap(Self.address)
        named = Set(texts.flatMap(Self.addresses(in:)))
    }

    /// The address to read for one the agent asks for, when it is one of these.
    func address(for requested: String) -> String? {
        Self.address(requested).flatMap { named.contains($0) || found.contains($0) ? $0 : nil }
    }

    mutating func addFound(_ addresses: [String]) {
        let new = addresses.compactMap(Self.address)
        found.removeAll(where: new.contains)
        found = Array((found + new).suffix(Self.maximumFound))
    }

    mutating func addNamed(in text: String) { named.formUnion(Self.addresses(in: text)) }

    /// A web address as it is requested. Two that differ only in the letter
    /// case of the scheme and host, a fragment, `http` for `https`, an empty
    /// path or unescaped characters request the same page.
    static func address(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= maximumLength, let separator = text.range(of: "://"),
              ["http", "https"].contains(text[..<separator.lowerBound].lowercased()),
              !text.contains(where: { $0 == "\\" || $0.isWhitespace || $0.isNewline }) else { return nil }
        let rest = text[separator.upperBound...].prefix { $0 != "#" }
        let host = rest.prefix { $0 != "/" && $0 != "?" }
        guard !host.isEmpty, !host.contains("@") else { return nil }
        let page = rest[host.endIndex...]
        let escaped = page.utf8.map { $0 < 0x80 ? String(UnicodeScalar($0)) : String(format: "%%%02X", $0) }.joined()
        return "https://" + host.lowercased() + (escaped.hasPrefix("/") ? "" : "/") + escaped
    }

    /// The web addresses in a message, with or without a scheme.
    static func addresses(in text: String) -> [String] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        return detector.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            // As written: `URL` would escape and complete it in its own way.
            let written = String(text[range])
            return address(written) ?? (["http", "https"].contains(match.url?.scheme) ? address("https://" + written) : nil)
        }
    }

    /// The pages a web search of Claude Code found, from the search tool's own
    /// list. The rest of its result, and all of a page's, is text that a model
    /// or a website wrote. The agents a task starts report only the text, which
    /// opens with the query and that list.
    static func searchResults(_ result: Any?, text: String?, query: String) -> [String] {
        if let results = (result as? [String: Any])?["results"] as? [Any] {
            return results.flatMap { ($0 as? [String: Any])?["content"] as? [[String: Any]] ?? [] }.compactMap { $0["url"] as? String }
        }
        let opening = "Web search results for query: \"\(query)\"\n\nLinks: "
        guard let text, text.hasPrefix(opening) else { return [] }
        let list = text.dropFirst(opening.count).prefix { $0 != "\n" }
        let links = (try? JSONSerialization.jsonObject(with: Data(list.utf8))) as? [[String: Any]] ?? []
        return links.compactMap { $0["url"] as? String }
    }

    /// Where a page that Claude Code read moved, from the server's own answer:
    /// a page's text is reported with the status of a page instead.
    static func redirect(_ result: Any?) -> String? {
        guard let result = result as? [String: Any], let code = result["code"] as? Int, (300..<400).contains(code),
              let text = result["result"] as? String else { return nil }
        let label = "Redirect URL (from the server's Location header — server-supplied, not verified): "
        return text.split(separator: "\n").lazy.map { $0.drop { $0 == " " } }.first { $0.hasPrefix(label) }
            .map { String($0.dropFirst(label.count)) }
    }
}
