import Foundation

/// A tool call's input or output, laid out for a person to read. The activity
/// record keeps the exact text the agent sent or received, which is often one
/// long line of JSON, or JSON as a string within JSON.
enum ProjectActivityToolText {
    /// A text view stops responding when it shows millions of lines. No result
    /// of LAD's own tools comes near this length.
    static let maximumLength = 10_000_000

    /// The texts of an MCP result, or other JSON, over lines. Other text, such
    /// as an error message, stays as it is.
    static func readable(_ recorded: String) -> String { layOut(recorded) ?? recorded }

    /// Nil if the text does not begin with a JSON object or array, or is too long.
    static func layOut(_ recorded: String) -> String? {
        guard recorded.utf8.count <= maximumLength else { return nil }
        var layout = JSONTextLayout(recorded)
        guard let value = layout.next() else { return nil }
        let data = Data(layout.source[..<layout.position])
        let text = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]).flatMap(resultText) ?? value
        // LAD notes below a result what it could not keep.
        return text + String(decoding: layout.source[layout.position...], as: UTF8.self)
    }

    /// What an MCP result says: its texts, and whatever else it holds.
    private static func resultText(_ result: [String: Any]) -> String? {
        guard let content = result["content"] as? [[String: Any]], !content.isEmpty,
              content.allSatisfy({ $0["type"] is String }) else { return nil }
        let texts = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
        var parts: [String] = content.compactMap { block in
            if block["type"] as? String == "text", let text = block["text"] as? String { return readable(text) }
            // The path of LAD's image, which its result can also give.
            if block["type"] as? String == "image_path", let path = block["path"] as? String {
                return texts.contains { $0.contains(path) } ? nil : path
            }
            return json(block)
        }
        // The event's status already tells whether the call failed.
        let rest = result.filter { key, value in
            guard !["content", "isError"].contains(key), !(value is NSNull) else { return false }
            // A server repeats this as a text for clients that do not read it.
            return key != "structuredContent" || !texts.contains { text in
                (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSObject)?.isEqual(value) == true
            }
        }
        if !rest.isEmpty { parts.append(json(rest)) }
        return parts.joined(separator: "\n\n")
    }

    private static func json(_ value: [String: Any]) -> String { readable(CodexActivity.json(value)) }
}

extension ProjectActivityEvent {
    var isLADTool: Bool { category == "tool" && title.hasPrefix("lad_") }

    /// The event's input or output as Tool Activity shows and copies it. A
    /// command's output and a changed file stay exactly as they were.
    func readable(_ text: String) -> String { laidOut(text) ?? text }

    func laidOut(_ text: String) -> String? { category == "tool" ? ProjectActivityToolText.layOut(text) : nil }
}

/// Lays out JSON without changing its numbers or the order of its keys. What
/// holds only a few plain values, such as a point, stays on one line, and the
/// line breaks in a text are real ones.
private struct JSONTextLayout {
    let source: [UInt8]
    /// The end of the value that `next` laid out.
    private(set) var position = 0
    private var output: [UInt8] = []
    private var lineStart = 0
    private var depth = 0
    private static let lineLength = 72
    private static let maximumDepth = 256

    init(_ text: String) {
        source = Array(text.utf8)
        output.reserveCapacity(source.count + source.count / 4)
    }

    /// The object or array at the beginning of the text. Text can follow it on
    /// a line of its own. Nil if there is none.
    mutating func next() -> String? {
        skipSpace()
        guard isOpening(peek), container() else { return nil }
        guard position == source.count || peek == newline || peek == UInt8(ascii: "\r") else { return nil }
        return String(decoding: output, as: UTF8.self)
    }

    private let newline = UInt8(ascii: "\n"), quote = UInt8(ascii: "\""), comma = UInt8(ascii: ",")
    private var peek: UInt8? { position < source.count ? source[position] : nil }
    private func isOpening(_ byte: UInt8?) -> Bool { byte == UInt8(ascii: "{") || byte == UInt8(ascii: "[") }

    private mutating func skipSpace() {
        while let byte = peek, byte == 32 || (9...13).contains(byte) { position += 1 }
    }

    private mutating func write(_ text: StaticString) {
        output.append(contentsOf: UnsafeBufferPointer(start: text.utf8Start, count: text.utf8CodeUnitCount))
    }

    private mutating func startLine(_ indentation: Int) {
        output.append(newline)
        lineStart = output.count
        output.append(contentsOf: repeatElement(32, count: indentation))
    }

    /// An object or array, over lines unless it fits in this one.
    private mutating func container() -> Bool {
        guard depth < Self.maximumDepth else { return false }
        if inlineContainer() { return true }
        let isObject = peek == UInt8(ascii: "{"), closing = UInt8(ascii: isObject ? "}" : "]")
        output.append(source[position])
        position += 1; depth += 1
        // Plain values of an array share its lines.
        var sharesLine = false
        while true {
            skipSpace()
            if isObject || !sharesLine || isOpening(peek) {
                startLine(2 * depth)
                if isObject { guard string(), colon() else { return false } }
                sharesLine = !isObject && !isOpening(peek)
                guard isOpening(peek) ? container() : scalar() else { return false }
            } else {
                let start = position, end = output.count
                output.append(32)
                guard scalar() else { return false }
                if output.count - lineStart >= Self.lineLength || output[end...].contains(newline) {
                    output.removeSubrange(end...)
                    position = start
                    startLine(2 * depth)
                    guard scalar() else { return false }
                }
            }
            skipSpace()
            if peek == comma {
                position += 1
                output.append(comma)
                continue
            }
            guard peek == closing else { return false }
            position += 1; depth -= 1
            startLine(2 * depth)
            output.append(closing)
            return true
        }
    }

    /// Writes a container that holds only plain values and fits in the line. The
    /// outermost one does only if it is empty.
    private mutating func inlineContainer() -> Bool {
        let start = position, end = output.count, line = lineStart
        let isObject = peek == UInt8(ascii: "{"), closing = UInt8(ascii: isObject ? "}" : "]")
        output.append(source[position])
        position += 1
        skipSpace()
        var isComplete = peek == closing
        while !isComplete, depth > 0 {
            guard !isObject || (string() && colon()), !isOpening(peek), scalar(),
                  line == lineStart, output.count - lineStart < Self.lineLength else { break }
            skipSpace()
            isComplete = peek == closing
            guard peek == comma else { break }
            position += 1
            write(", ")
            skipSpace()
        }
        if isComplete {
            output.append(closing)
            position += 1
            return true
        }
        output.removeSubrange(end...)
        position = start
        lineStart = line
        return false
    }

    private mutating func colon() -> Bool {
        skipSpace()
        guard peek == UInt8(ascii: ":") else { return false }
        position += 1
        write(": ")
        skipSpace()
        return true
    }

    private mutating func scalar() -> Bool {
        if peek == quote { return string() }
        let start = position
        while let byte = peek, byte != comma, byte != UInt8(ascii: "]"), byte != UInt8(ascii: "}"), byte != 32, !(9...13).contains(byte) {
            position += 1
        }
        let token = source[start..<position]
        guard let first = token.first,
              first == UInt8(ascii: "-") || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(first)
                || token.elementsEqual("true".utf8) || token.elementsEqual("false".utf8) || token.elementsEqual("null".utf8) else { return false }
        output.append(contentsOf: token)
        return true
    }

    private mutating func string() -> Bool {
        guard peek == quote else { return false }
        let start = position
        var breaks = false
        position += 1
        while let byte = peek, byte != quote {
            position += 1
            if byte == UInt8(ascii: "\\") {
                if peek == UInt8(ascii: "n") { breaks = true }
                position += 1
            }
        }
        guard position < source.count else { return false }
        position += 1
        let token = source[start..<position]
        if breaks, let text = try? JSONDecoder().decode(String.self, from: Data(token)) { lines(of: text) }
        else { output.append(contentsOf: token) }
        return true
    }

    /// A text of several lines, set in below the value it belongs to.
    private mutating func lines(of text: String) {
        output.append(quote)
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            if index > 0 { startLine(line.isEmpty && index < lines.count - 1 ? 0 : 2 * depth + 2) }
            for scalar in line.unicodeScalars {
                if scalar.value < 32, scalar != "\t" { output.append(contentsOf: String(format: "\\u%04x", scalar.value).utf8) }
                else { output.append(contentsOf: String(scalar).utf8) }
            }
        }
        output.append(quote)
    }
}
