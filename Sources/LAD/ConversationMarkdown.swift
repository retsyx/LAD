import AppKit
import CoreText
import SwiftUI

/// Formats an agent's markdown message for the conversation, or a library's
/// markdown document.
///
/// In a message, every line break and blank line stays where the agent wrote
/// it, so a message without markdown reads exactly as written. A document
/// reflows: a paragraph's lines join, as a markdown reader shows them, and
/// blocks are a blank line apart at most. Lines that are only syntax, such
/// as code fences and table delimiter rows, take no space.
///
/// A long document is formatted in pieces at once, which show exactly as
/// the whole would (`MarkdownPieces`). Formatting runs on any thread.
enum ConversationMarkdown {
    static let listIndent: CGFloat = 20
    static let headingSizes: [CGFloat] = [16, 14, 13]
    /// Only web and mail links open from the conversation.
    static let linkSchemes: Set<String> = ["http", "https", "mailto"]

    /// `pieceLength` is the length, in UTF-16 units, a reflowed document's
    /// pieces reach before the next safe place to split. A document in
    /// pieces hands its first piece's text to `opening` before formatting
    /// the rest; the whole text starts with it.
    static func format(_ markdown: String, reflowing: Bool = false, pieceLength: Int = 16_384,
                       opening: ((NSAttributedString) -> Void)? = nil) -> NSAttributedString {
        // The parser ends lines at CR and CRLF as well as LF; the writer
        // finds the same lines only at LF.
        let markdown = markdown.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let source = MarkdownSource(markdown)
        guard source.reading.isWithinLimits(reflowing: reflowing) else { return ConversationText.plain(markdown) }
        let pieces = reflowing ? MarkdownPieces.split(source, length: pieceLength) : [1..<(source.lines.count + 1)]
        guard pieces.count > 1 else {
            return format(source, lines: pieces[0], reflowing: reflowing, final: true)?.output ?? ConversationText.plain(markdown)
        }
        let results = UnsafeMutableBufferPointer<MarkdownWriter.Result?>.allocate(capacity: pieces.count)
        results.initialize(repeating: nil)
        defer { results.deinitialize(); results.deallocate() }
        results[0] = format(source, lines: pieces[0], reflowing: true, final: false)
        if let first = results[0], let opening { opening(first.output) }
        DispatchQueue.concurrentPerform(iterations: pieces.count - 1) { index in
            results[index + 1] = format(source, lines: pieces[index + 1], reflowing: true, final: index + 2 == pieces.count, follows: true)
        }
        guard results.allSatisfy({ $0 != nil }) else {
            return format(source, lines: 1..<(source.lines.count + 1), reflowing: true, final: true)?.output ?? ConversationText.plain(markdown)
        }
        // A piece starts with the blank line before it; its line break takes the previous line's attributes.
        let output = NSMutableAttributedString()
        for (index, result) in results.enumerated() {
            guard let result else { continue }
            if index > 0, let line = results[index - 1]?.line { output.append(NSAttributedString(string: "\n", attributes: line)) }
            output.append(result.output)
        }
        return output
    }

    /// Formats source lines, counted from 1; nil when they have no markdown
    /// structure, or a line has too much of it to lay out. `final` lines end the text; `follows` lines start with the
    /// blank line that separates them from earlier ones.
    private static func format(_ source: MarkdownSource, lines: Range<Int>, reflowing: Bool, final: Bool,
                               follows: Bool = false) -> MarkdownWriter.Result? {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false, interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible,
            languageCode: nil, appliesSourcePositionAttributes: true)
        guard let parsed = try? AttributedString(markdown: source.text(of: lines), options: options) else { return nil }
        let units = MarkdownUnit.units(in: parsed, source: source, lines: lines)
        guard !units.isEmpty else { return nil }
        var writer = MarkdownWriter(source: source, reflowing: reflowing, final: final, follows: follows)
        writer.write(units)
        return writer.lineRuns.most <= MarkdownReading.lineRuns ? writer.result : nil
    }
}

/// Where a reflowed document splits into pieces that format alone exactly
/// as they do in the whole document: before a line that starts a top-level
/// paragraph, heading, table, code fence or HTML block after a blank line,
/// outside fenced code and multi-line HTML. Lines after a blank line that
/// are indented, or start a list item or a quote, may continue the block
/// before. Link reference definitions apply anywhere in a document, so a
/// document with them stays whole.
enum MarkdownPieces {
    static func split(_ source: MarkdownSource, length: Int) -> [Range<Int>] {
        let lines = source.lines
        guard lines.count > 1, source.text.length > length else { return [1..<(lines.count + 1)] }
        var pieces = [Range<Int>](), start = 1
        var fence: (marker: UInt8, count: Int)?, htmlEnd: [String]?, afterBlank = false
        for number in 1...lines.count {
            let line = lines[number - 1]
            if isReferenceDefinition(line) { return [1..<(lines.count + 1)] }
            if let open = fence {
                if closes(line, open) { fence = nil }
                afterBlank = false
                continue
            }
            if let ends = htmlEnd {
                let lowered = line.lowercased()
                if ends.contains(where: lowered.contains) { htmlEnd = nil }
                afterBlank = false
                continue
            }
            if afterBlank, startsPiece(line), NSMaxRange(source.line(number - 1)) - source.line(start).location >= length {
                pieces.append(start..<number)
                start = number
            }
            fence = opensFence(line)
            htmlEnd = fence == nil ? opensHTML(line) : nil
            afterBlank = line.allSatisfy { $0 == " " || $0 == "\t" }
        }
        pieces.append(start..<(lines.count + 1))
        return pieces
    }

    private static func startsPiece(_ line: Substring) -> Bool {
        guard let first = line.utf8.first, first != 0x20, first != 0x09, first != UInt8(ascii: ">") else { return false }
        let bytes = Array(line.utf8.prefix(12))
        // A bullet or an ordinal and its delimiter, then a space, a tab or the line's end.
        var marker = 0
        if [UInt8(ascii: "-"), UInt8(ascii: "*"), UInt8(ascii: "+")].contains(first) { marker = 1 }
        else {
            let digits = bytes.prefix { (48...57).contains($0) }.count
            if digits > 0, digits < bytes.count, bytes[digits] == UInt8(ascii: ".") || bytes[digits] == UInt8(ascii: ")") { marker = digits + 1 }
        }
        return marker == 0 || (marker < bytes.count && bytes[marker] != 0x20 && bytes[marker] != 0x09)
    }

    /// Up to three spaces, then text from `[` to `]:`.
    private static func isReferenceDefinition(_ line: Substring) -> Bool {
        let content = indented(line)
        return content?.first == UInt8(ascii: "[") && line.contains("]:")
    }

    /// The line after up to three spaces, or nil when more indent it.
    private static func indented(_ line: Substring) -> Substring.UTF8View.SubSequence? {
        let content = line.utf8.drop { $0 == 0x20 }
        return line.utf8.count - content.count <= 3 ? content : nil
    }

    /// Up to three spaces, then at least three backticks or tildes; backticks
    /// with no backtick after them.
    private static func opensFence(_ line: Substring) -> (marker: UInt8, count: Int)? {
        guard let bytes = indented(line), let marker = bytes.first,
              marker == UInt8(ascii: "`") || marker == UInt8(ascii: "~") else { return nil }
        let count = bytes.prefix { $0 == marker }.count
        guard count >= 3 else { return nil }
        if marker == UInt8(ascii: "`"), bytes.dropFirst(count).contains(marker) { return nil }
        return (marker, count)
    }

    private static func closes(_ line: Substring, _ open: (marker: UInt8, count: Int)) -> Bool {
        guard let bytes = indented(line) else { return false }
        let count = bytes.prefix { $0 == open.marker }.count
        return count >= open.count && bytes.dropFirst(count).allSatisfy { $0 == 0x20 || $0 == 0x09 }
    }

    /// The ends of an HTML block that may hold blank lines, which the line
    /// starts and doesn't end.
    private static func opensHTML(_ line: Substring) -> [String]? {
        guard let bytes = indented(line), bytes.first == UInt8(ascii: "<") else { return nil }
        let lowered = String(Substring(bytes)).lowercased()
        var ends: [String]?
        for tag in ["pre", "script", "style", "textarea"] where lowered.hasPrefix("<\(tag)") {
            let next = lowered.dropFirst(tag.count + 1).first
            if next == nil || next == ">" || next == " " || next == "\t" { ends = ["</pre>", "</script>", "</style>", "</textarea>"] }
        }
        if ends == nil {
            if lowered.hasPrefix("<!--") { ends = ["-->"] }
            else if lowered.hasPrefix("<?") { ends = ["?>"] }
            else if lowered.hasPrefix("<![cdata[") { ends = ["]]>"] }
            else if lowered.hasPrefix("<!"), lowered.dropFirst(2).first?.isLetter == true { ends = [">"] }
        }
        guard let ends else { return nil }
        return ends.contains(where: lowered.dropFirst(2).contains) ? nil : ends
    }
}

extension NSAttributedString.Key {
    /// Where displayed text came from in an agent's markdown.
    static let markdownOrigin = NSAttributedString.Key("LADMarkdownOrigin")
}

/// Limits that keep crafted markdown from stopping LAD, each several times
/// what a reply uses. AppKit's time to lay out nested quotes, and the
/// parser's to read them or a table's columns, grow with the square of their
/// number, and past these no pane has room for the text. The marks past them
/// are read as text, so what they would lay out shows as written.
struct MarkdownReading {
    static let quoteLevels = 16
    static let tableColumns = 32
    /// Core Text searches all of a line's runs for each of its characters.
    /// Text with more in a line shows as written.
    static let lineRuns = 10_000
    /// A message with more to format shows as written.
    static let messageRuns = 100_000
    static let messageCells = 25_000

    /// The markdown with each mark past the limits replaced by a control
    /// character of the same length that it has nowhere else, so that places
    /// in one are the same places in the other; nil when nothing is replaced.
    private(set) var text: NSString?
    private var replaced: [(mark: String, standIn: String)] = []
    /// About how many styled runs and nested blocks, and table cells, the text shows.
    private(set) var runs = 0
    private(set) var cells = 0
    private let length: Int

    /// A document is formatted off the main thread and laid out as it is
    /// scrolled, so only cells its rows leave out can make it too long.
    func isWithinLimits(reflowing: Bool) -> Bool {
        reflowing ? cells <= max(length, Self.messageCells) : runs <= Self.messageRuns && cells <= Self.messageCells
    }

    /// Text from the parser, as the markdown has it.
    func restored(_ text: String) -> String {
        replaced.reduce(text) { $0.contains($1.standIn) ? $0.replacingOccurrences(of: $1.standIn, with: $1.mark) : $0 }
    }

    init(_ markdown: String) {
        var bytes = Array(markdown.utf8)
        length = bytes.count
        let quote = UInt8(ascii: ">"), dash = UInt8(ascii: "-"), pipe = UInt8(ascii: "|")
        let blank = Set(" \t\u{0B}\u{0C}".utf8), bullets = Set("-+*".utf8), delimiters = Set("|-: \t\u{0B}\u{0C}".utf8)
        // Each can start or end a run, besides a line break.
        var marks = [Bool](repeating: false, count: 256), used = [Bool](repeating: false, count: 256)
        for byte in "*_~`[<&\\:.".utf8 { marks[Int(byte)] = true }
        var deepQuotes: [Int] = [], wideTables: [Int] = []
        var start = 0, columns = 0
        while start < bytes.count {
            var end = start
            while end < bytes.count, bytes[end] != 0x0A {
                used[Int(bytes[end])] = true
                if marks[Int(bytes[end])] { runs += 1 }
                end += 1
            }
            runs += 2
            // The quote marks and list markers the line starts with.
            var index = start, levels = 0
            while index < end {
                if bytes[index] == quote {
                    levels += 1
                    runs += 1
                    if levels > Self.quoteLevels { deepQuotes.append(index) }
                    index += 1
                } else if blank.contains(bytes[index]) {
                    index += 1
                } else {
                    let digits = bytes[index..<end].prefix { (48...57).contains($0) }.count
                    let marker = index + digits
                    guard marker < end, digits == 0 ? bullets.contains(bytes[marker]) : bytes[marker] == 0x2E || bytes[marker] == 0x29,
                          marker + 1 == end || blank.contains(bytes[marker + 1]) else { break }
                    runs += 1
                    index = marker + 1
                }
            }
            // A table has a row of dashes below its header, then a row on
            // each line up to a blank one.
            let content = bytes[index..<end]
            if content.isEmpty {
                columns = 0
            } else if content.allSatisfy(delimiters.contains), let last = content.lastIndex(of: dash), content.contains(where: { $0 == pipe || $0 == 0x3A }) {
                let cells = content.split(separator: pipe).filter { !$0.allSatisfy(blank.contains) }
                columns = cells.count <= Self.tableColumns ? cells.count : 0
                if columns == 0 { wideTables.append(last) }
            }
            cells += columns
            start = end + 1
        }
        guard !deepQuotes.isEmpty || !wideTables.isEmpty else { return }
        let unused = (1...31).filter { $0 != 0x0A && $0 != 0x0D && !used[$0] && !blank.contains(UInt8($0)) }
        guard unused.count > 1 else {
            // No text has every control character.
            cells = .max
            return
        }
        for (places, mark, standIn) in [(deepQuotes, ">", UInt8(unused[0])), (wideTables, "-", UInt8(unused[1]))] where !places.isEmpty {
            for place in places { bytes[place] = standIn }
            replaced.append((mark, String(UnicodeScalar(standIn))))
        }
        text = String(decoding: bytes, as: UTF8.self) as NSString
    }
}

/// An agent's markdown, with its lines located so displayed text can be
/// traced back to it.
final class MarkdownSource {
    let text: NSString
    /// The text's UTF-16 units, which offsets count.
    let units: [UInt16]
    let lines: [Substring]
    /// What the parser reads of it.
    let reading: MarkdownReading
    private let lineStarts: [Int]

    init(_ markdown: String) {
        text = markdown as NSString
        units = Array(markdown.utf16)
        reading = MarkdownReading(markdown)
        lines = markdown.split(separator: "\n", omittingEmptySubsequences: false)
        lineStarts = lines.map { $0.startIndex.utf16Offset(in: markdown) }
    }

    /// Lines, from 1, without the last one's line break, as the parser reads them.
    func text(of lines: Range<Int>) -> String {
        guard !lines.isEmpty else { return "" }
        let start = line(lines.lowerBound).location
        return (reading.text ?? text).substring(with: NSRange(location: start, length: NSMaxRange(line(lines.upperBound - 1)) - start))
    }

    /// A line, from 1, without its line break.
    func line(_ number: Int) -> NSRange {
        guard number >= 1, number <= lines.count else { return NSRange(location: text.length, length: 0) }
        return NSRange(location: lineStarts[number - 1], length: lines[number - 1].utf16.count)
    }

    func lineNumber(at offset: Int) -> Int {
        var low = 0, high = lineStarts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if lineStarts[middle] <= offset { low = middle } else { high = middle - 1 }
        }
        return low + 1
    }

    /// Blank, or blank inside a block quote.
    static func isBlank(_ line: Substring) -> Bool {
        line.allSatisfy { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == ">" }
    }

    /// The row of dashes below a table's header, also in a block quote.
    static func isDelimiterRow(_ line: Substring) -> Bool { line.contains("-") && line.allSatisfy { " \t|:->".contains($0) } }

    /// The list markers at the start of a line, as their delimiters: "."
    /// or ")" for an ordered item, "" for a bullet; and the rest of the line
    /// after them and any block quote markers.
    func containers(ofLine number: Int) -> (delimiters: [String], rest: Substring) {
        guard number >= 1, number <= lines.count else { return ([], "") }
        var rest = lines[number - 1][...]
        var delimiters: [String] = []
        while true {
            rest = rest.drop { $0 == " " || $0 == "\t" || $0 == ">" }
            let digits = rest.prefix { $0.isASCII && $0.isNumber }
            let marker = rest.dropFirst(digits.count)
            guard let delimiter = marker.first, digits.isEmpty ? "-+*".contains(delimiter) : ".)".contains(delimiter),
                  marker.dropFirst().first.map({ $0 == " " || $0 == "\t" }) ?? true else { return (delimiters, rest) }
            delimiters.append(digits.isEmpty ? "" : String(delimiter))
            rest = marker.dropFirst()
        }
    }

    /// A line's indentation, list markers and block quote markers.
    func marks(ofLine number: Int) -> String { String(lines[number - 1].dropLast(containers(ofLine: number).rest.count)) }
}

/// Markdown syntax around displayed text, such as `**` or a code fence,
/// restored when copying only part of what it wraps.
final class MarkdownWrapper {
    let open: String
    let close: String
    /// The wrapped text in the source.
    let content: NSRange
    /// Code, whose text copies as shown when a selection stays inside it.
    let literal: Bool
    /// Marks that must be beside text, not a space, such as `**`.
    let delimits: Bool
    /// The brackets of an address in `<>`, which mean nothing apart.
    let brackets: (open: NSRange, close: NSRange)?
    /// The end of a link whose address is elsewhere in the source.
    let reference: NSRange?
    var isImage: Bool { open == "![" }

    init(open: String, close: String, content: NSRange, literal: Bool = false, delimits: Bool = false,
         brackets: (open: NSRange, close: NSRange)? = nil, reference: NSRange? = nil) {
        self.open = open
        self.close = close
        self.content = content
        self.literal = literal
        self.delimits = delimits
        self.brackets = brackets
        self.reference = reference
    }
}

/// A table row in the source, for copying the rows a selection crosses.
final class MarkdownTableRow {
    let line: NSRange
    /// The header and delimiter rows that make a body row a table.
    let header: String?

    init(line: NSRange, header: String?) {
        self.line = line
        self.header = header
    }
}

/// Where a piece of displayed text came from in its agent's markdown.
final class MarkdownOrigin: NSObject {
    let source: MarkdownSource
    /// Where the text is, in order; empty when it wasn't found.
    let places: [MarkdownPlace]
    /// Where the piece starts in the text its places count from.
    let start: Int
    /// The first line of the block the text is in.
    let block: Int
    /// Outermost first.
    let wrappers: [MarkdownWrapper]
    let cell: (row: MarkdownTableRow, column: Int)?
    /// List markers on a line of their own, above a code block or table.
    let isMarker: Bool

    init(source: MarkdownSource, places: [MarkdownPlace], start: Int = 0, block: Int, wrappers: [MarkdownWrapper] = [],
         cell: (row: MarkdownTableRow, column: Int)? = nil, isMarker: Bool = false) {
        self.source = source
        self.places = places
        self.start = start
        self.block = block
        self.wrappers = wrappers
        self.cell = cell
        self.isMarker = isMarker
    }
}

/// One level of markdown structure, outermost first in a path.
private struct MarkdownNode {
    let kind: PresentationIntent.Kind
    let identity: Int
}

/// Inline text and its markdown styling.
struct MarkdownRun {
    var text: String
    var inline: InlinePresentationIntent
    var link: URL?
    var image: URL?
    /// Where the text is in the source, without the syntax around it
    /// (`MarkdownTracer`); empty when it wasn't found.
    var places: [MarkdownPlace] = []
    /// The marks that start the bold, emphasized and struck text starting here.
    var marks = ""
    /// The backticks around inline code, with the spaces that aren't shown.
    var code: (open: String, close: String)?
    /// How the link is written, and the marks around it.
    var linkStyle = LinkStyle.address
    var linkOpen: NSRange?
    var linkClose: NSRange?

    enum LinkStyle {
        /// The address itself, with or without `<>`.
        case address, bracketedAddress
        /// Text and its address, or the name of an address elsewhere.
        case text, reference
    }

    var isBreak: Bool { !inline.isDisjoint(with: [.softBreak, .lineBreak]) }

    /// The mark the source has for a style that starts here.
    func mark(of style: InlinePresentationIntent) -> String {
        let underscores = marks.count { $0 == "_" }
        switch style {
        case .stronglyEmphasized: return underscores >= 2 ? "__" : "**"
        case .emphasized: return underscores % 2 == 1 ? "_" : "*"
        default: return marks.count { $0 == "~" } == 1 ? "~" : "~~"
        }
    }

    /// Where a style that starts here is among those that do, outermost first.
    func order(of style: InlinePresentationIntent) -> Int {
        marks.firstIndex(of: mark(of: style).first!).map { marks.distance(from: marks.startIndex, to: $0) } ?? 0
    }

    /// The run without the text it starts with.
    func dropping(_ length: Int) -> MarkdownRun {
        var run = self
        run.text = String(text.dropFirst(length))
        run.places = places.compactMap { place in
            let start = max(place.shown.location, length)
            let shown = NSRange(location: start - length, length: NSMaxRange(place.shown) - start)
            guard shown.length > 0 else { return nil }
            let cut = place.exact ? place.source.length - shown.length : 0
            return MarkdownPlace(shown: shown, source: NSRange(location: place.source.location + cut, length: place.source.length - cut), exact: place.exact)
        }
        return run
    }
}

/// A paragraph, heading, code block, table cell or thematic break.
private struct MarkdownBlock {
    var path: [MarkdownNode]
    var runs: [MarkdownRun] = []
    var lines: ClosedRange<Int>?
    /// The line the parser gives the first text; it can be wrong.
    var firstLine: Int?

    var leaf: MarkdownNode { path[path.count - 1] }
}

private struct MarkdownTable {
    var path: [MarkdownNode]
    var identity: Int
    var columns: [PresentationIntent.TableColumn]
    /// Row 0 is the header. The parser leaves out empty cells.
    var cells: [Int: [Int: [MarkdownRun]]] = [:]
    var lines: ClosedRange<Int>?
    /// The line the parser's places give the header; it can be wrong.
    var firstLine: Int?
}

private enum MarkdownUnit {
    case block(MarkdownBlock)
    case table(MarkdownTable)

    var path: [MarkdownNode] {
        switch self {
        case .block(let block): return block.path
        case .table(let table): return table.path
        }
    }

    var lines: ClosedRange<Int>? {
        get {
            switch self {
            case .block(let block): return block.lines
            case .table(let table): return table.lines
            }
        }
        set {
            switch self {
            case .block(var block): block.lines = newValue; self = .block(block)
            case .table(var table): table.lines = newValue; self = .table(table)
            }
        }
    }

    /// The units of source parsed from some of its lines.
    static func units(in parsed: AttributedString, source: MarkdownSource, lines span: Range<Int>) -> [MarkdownUnit] {
        var units: [MarkdownUnit] = []
        for block in blocks(in: parsed, source: source, after: span.lowerBound - 1) {
            guard let index = block.path.firstIndex(where: { if case .table = $0.kind { return true }; return false }),
                  case .table(let columns) = block.path[index].kind else {
                units.append(.block(block))
                continue
            }
            let identity = block.path[index].identity
            var table: MarkdownTable
            if case .table(let last)? = units.last, last.identity == identity {
                table = last
                units.removeLast()
            } else {
                table = MarkdownTable(path: Array(block.path[..<index]), identity: identity, columns: columns)
            }
            var row = 0, column = 0
            for node in block.path[index...] {
                switch node.kind {
                case .tableRow(let rowIndex): row = rowIndex
                case .tableCell(let columnIndex): column = columnIndex
                default: break
                }
            }
            table.cells[row, default: [:]][column] = block.runs
            table.lines = merge(table.lines, block.lines)
            // The delimiter row follows the header.
            if let line = block.firstLine { table.firstLine = row == 0 ? line : line - row - 1 }
            units.append(.table(table))
        }
        // A thematic break carries no source position: it is the first
        // nonblank line after the preceding block.
        let lines = source.lines
        var next = span.lowerBound, tracer = MarkdownTracer(source: source, lines: span)
        for index in units.indices {
            if units[index].lines == nil,
               let line = (next...max(next, lines.count)).first(where: { $0 <= lines.count && !MarkdownSource.isBlank(lines[$0 - 1]) }) {
                units[index].lines = line...line
            }
            units[index].trace(in: source, from: next, with: &tracer)
            if let lines = units[index].lines { next = lines.upperBound + 1 }
        }
        return units
    }

    private static func blocks(in parsed: AttributedString, source: MarkdownSource, after skipped: Int) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var html = 0, breaks = 0
        for run in parsed.runs {
            // Innermost first.
            let components = run.presentationIntent?.components ?? []
            var text = source.reading.restored(String(parsed[run.range].characters))
            // An HTML block has no intent, and its text ends with the line
            // break the next line shows.
            if components.isEmpty {
                html -= 1
                if text.hasSuffix("\n") { text.removeLast() }
            }
            // A block can hold as many runs as the text has characters, so
            // no run reads or copies the runs or the path before it.
            let identity = components.first?.identity ?? html
            if blocks.isEmpty || blocks[blocks.count - 1].leaf.identity != identity {
                let path = components.isEmpty ? [MarkdownNode(kind: .paragraph, identity: html)]
                    : components.reversed().map { MarkdownNode(kind: $0.kind, identity: $0.identity) }
                blocks.append(MarkdownBlock(path: path))
                breaks = 0
            }
            let last = blocks.count - 1
            let piece = MarkdownRun(text: text, inline: run.inlinePresentationIntent ?? [], link: run.link, image: run.imageURL)
            if piece.isBreak { breaks += 1 }
            if let position = run.markdownSourcePosition, position.startLine > 0 {
                let startLine = position.startLine + skipped, endLine = position.endLine + skipped
                if blocks[last].firstLine == nil { blocks[last].firstLine = startLine - breaks }
                // A position ending at column 0 ends with the previous line's break.
                blocks[last].lines = merge(blocks[last].lines, startLine...max(startLine, position.endColumn == 0 ? endLine - 1 : endLine))
            }
            blocks[last].runs.append(piece)
        }
        return blocks
    }

    /// Finds the unit's text and lines in the source, from the first line it
    /// can start on. The parser gives an address that starts a block no
    /// place, counts a paragraph directly above a table from line 0, and puts
    /// the table's header on the paragraph's first line.
    private mutating func trace(in source: MarkdownSource, from next: Int, with tracer: inout MarkdownTracer) {
        let context = MarkdownContext(path)
        let quotes = context.quotes.count, items = context.items.count
        switch self {
        case .block(var block):
            var heading: Int?
            switch block.leaf.kind {
            case .codeBlock, .thematicBreak: return
            case .header(let level): heading = level
            default: break
            }
            tracer.find(from: next, parsed: block.firstLine) { tracer, line in
                guard let end = tracer.trace(&block.runs, line: line, quotes: quotes, items: items, heading: heading) else { return false }
                block.lines = line...end
                return true
            }
            self = .block(block)
        case .table(var table):
            tracer.find(from: next, parsed: table.firstLine) { tracer, header in
                guard header < source.lines.count, MarkdownSource.isDelimiterRow(source.lines[header]) else { return false }
                var cells = table.cells
                for (row, columns) in table.cells {
                    // The delimiter row follows the header, which is row 0.
                    let line = row == 0 ? header : header + row + 1
                    let traced = tracer.trace(columns, line: line, quotes: quotes, items: row == 0 ? items : 0)
                    if row == 0, traced == nil { return false }
                    cells[row] = traced ?? columns
                }
                table.cells = cells
                table.lines = header...min(header + 1 + (cells.keys.max() ?? 0), source.lines.count)
                return true
            }
            self = .table(table)
        }
    }

    private static func merge(_ first: ClosedRange<Int>?, _ second: ClosedRange<Int>?) -> ClosedRange<Int>? {
        guard let first else { return second }
        guard let second else { return first }
        return min(first.lowerBound, second.lowerBound)...max(first.upperBound, second.upperBound)
    }
}

/// The containers a block sits in.
private struct MarkdownContext {
    var quotes: [Int] = []
    var listLevel = 0
    /// Outermost first.
    var items: [(identity: Int, ordinal: Int, ordered: Bool, level: Int)] = []

    init(_ path: [MarkdownNode]) {
        var ordered = false
        for node in path {
            switch node.kind {
            case .blockQuote: quotes.append(node.identity)
            case .orderedList: ordered = true; listLevel += 1
            case .unorderedList: ordered = false; listLevel += 1
            case .listItem(let ordinal): items.append((node.identity, ordinal, ordered, listLevel))
            default: break
            }
        }
    }

    /// The indent of text in the innermost list item.
    var listIndent: CGFloat { CGFloat(listLevel) * ConversationMarkdown.listIndent }
}

private struct MarkdownWriter {
    /// The text, and the attributes its last line's break takes.
    struct Result {
        let output: NSAttributedString
        let line: [NSAttributedString.Key: Any]?
    }

    private static let cellPadding: CGFloat = 8
    /// The rows in each part of a long table (`ConversationTable`).
    private static let tableRowsPerPart = 10
    let output = NSMutableAttributedString()
    private let source: MarkdownSource
    private let reflowing: Bool
    private let final: Bool
    private let follows: Bool
    /// Words measured for table columns, by text and font.
    private var wordWidths: [WordKey: CGFloat] = [:]
    /// Fonts and paragraph styles made so far, which are slow to make.
    private var fonts: [FontKey: NSFont] = [:]
    private var styles: [StyleKey: NSParagraphStyle] = [:]
    private var lines: [Substring] { source.lines }
    /// The current line's paragraph attributes; its line break takes them.
    private var line: [NSAttributedString.Key: Any]?
    /// The styled runs in the current line, and the most in any line.
    private(set) var lineRuns = (current: 0, most: 0)
    private var quoteBlocks: [Int: NSTextBlock] = [:]
    private var markedItems: Set<Int> = []

    private struct WordKey: Hashable {
        let word: String
        let font: NSFont
    }

    private struct FontKey: Hashable {
        let base: NSFont
        let code: Bool
        let traits: UInt32
    }

    private struct StyleKey: Hashable {
        let listLevel: Int
        let markerLevel: Int?
        let spacing: CGFloat
        let alignment: Int
        let quotes: [Int]
        let blocks: [ObjectIdentifier]
    }

    init(source: MarkdownSource, reflowing: Bool, final: Bool = true, follows: Bool = false) {
        self.source = source
        self.reflowing = reflowing
        self.final = final
        self.follows = follows
    }

    var result: Result { Result(output: output, line: line) }

    mutating func write(_ units: [MarkdownUnit]) {
        let first = units.compactMap(\.lines).first?.lowerBound ?? 1
        if !reflowing { writeBlankLines(1..<first, quotes: []) }
        if follows { startLine(paragraph(MarkdownContext([])), font: ConversationText.font) }
        var previous: MarkdownUnit?
        let last = units.compactMap(\.lines).last?.upperBound ?? lines.count
        let after = (last + 1)..<max(last + 1, lines.count + 1)
        let trailing = reflowing ? 0 : after.filter { MarkdownSource.isBlank(lines[$0 - 1]) }.count
        for (index, unit) in units.enumerated() {
            if let previous, let before = previous.lines?.upperBound, let after = unit.lines?.lowerBound, before < after {
                let shared = zip(MarkdownContext(previous.path).quotes, MarkdownContext(unit.path).quotes)
                    .prefix { pair in pair.0 == pair.1 }.map { $0.0 }
                writeBlankLines((before + 1)..<after, quotes: shared)
            }
            let final = final && index == units.count - 1 && trailing == 0
            switch unit {
            case .block(let block): write(block, final: final)
            case .table(let table): write(table)
            }
            previous = unit
        }
        if !reflowing { writeBlankLines(after, quotes: []) }
    }

    private mutating func writeBlankLines(_ range: Range<Int>, quotes: [Int]) {
        var context = MarkdownContext([])
        context.quotes = quotes
        let blank = range.filter { $0 >= 1 && $0 <= lines.count && MarkdownSource.isBlank(lines[$0 - 1]) }
        for _ in blank.prefix(reflowing ? 1 : blank.count) {
            startLine(paragraph(context), font: ConversationText.font)
        }
    }

    // MARK: Blocks

    private mutating func write(_ block: MarkdownBlock, final: Bool) {
        let context = MarkdownContext(block.path)
        switch block.leaf.kind {
        case .codeBlock:
            writeItemStart(context, line: block.lines?.lowerBound)
            writeCode(block, context: context, final: final)
        case .thematicBreak:
            writeItemStart(context, line: block.lines?.lowerBound)
            writeRule(context)
        case .header(let level):
            let size = level <= ConversationMarkdown.headingSizes.count ? ConversationMarkdown.headingSizes[level - 1] : ConversationText.font.pointSize
            writeText(block, context: context, font: .systemFont(ofSize: size, weight: .bold))
        default:
            writeText(block, context: context, font: ConversationText.font)
        }
    }

    private mutating func writeText(_ block: MarkdownBlock, context: MarkdownContext, font: NSFont) {
        var runs = block.runs
        var start = startItems(context, line: block.lines?.lowerBound)
        if var items = start, context.items.last?.ordered == false, let check = Self.taskMarker(runs.first?.text) {
            items.markers[items.markers.count - 1] = check.marker
            start = items
            runs[0] = runs[0].dropping(check.length)
        }
        startLine(paragraph(context, markerLevel: start?.level), font: font)
        if let start { append(start.markers.map { "\t\($0)\t" }.joined(), font: font, context: context) }
        let wrappers = Self.wrappers(of: runs)
        for (index, run) in runs.enumerated() {
            if run.isBreak {
                // A reflowed line break that isn't hard shows as the space the parser gives it.
                if reflowing, !run.inline.contains(.lineBreak) { append(run.text, font: font, context: context, run: run) }
                else { startLine(paragraph(context), font: font) }
                continue
            }
            var start = 0
            for (line, piece) in run.text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                if line > 0 { startLine(paragraph(context), font: font) }
                append(String(piece), font: font, context: context, run: run,
                       origin: MarkdownOrigin(source: source, places: run.places, start: start, block: block.lines?.lowerBound ?? 0,
                                              wrappers: wrappers[index]))
                start += piece.utf16.count + 1
            }
        }
    }

    /// The inline syntax around each run: bold, emphasis, strikethrough,
    /// code and links, each spanning the consecutive runs it styles.
    private static func wrappers(of runs: [MarkdownRun]) -> [[MarkdownWrapper]] {
        var wrappers = Array(repeating: [(order: Int, wrapper: MarkdownWrapper)](), count: runs.count)
        func wrap(_ order: (MarkdownRun) -> Int, _ key: (MarkdownRun) -> String?, _ make: (String, MarkdownRun, NSRange) -> MarkdownWrapper) {
            var index = 0
            while index < runs.count {
                guard let value = key(runs[index]) else { index += 1; continue }
                var last = index
                while last + 1 < runs.count, key(runs[last + 1]) == value { last += 1 }
                let places = runs[index...last].lazy.flatMap(\.places)
                if let first = places.first, let end = runs[index...last].last(where: { !$0.places.isEmpty })?.places.last {
                    let wrapper = make(value, runs[index], NSRange(location: first.source.location, length: NSMaxRange(end.source) - first.source.location))
                    for styled in index...last { wrappers[styled].append((order(runs[index]), wrapper)) }
                }
                index = last + 1
            }
        }
        // The parser leaves out the styles inside a link.
        wrap({ _ in 10 }, { $0.linkStyle == .address ? nil : $0.link?.absoluteString }) { address, run, content in
            if run.linkStyle == .bracketedAddress {
                return MarkdownWrapper(open: "", close: "", content: content,
                                       brackets: run.linkOpen.flatMap { open in run.linkClose.map { (open, $0) } })
            }
            return MarkdownWrapper(open: "[", close: "](\(address))", content: content,
                                   reference: run.linkStyle == .reference ? run.linkClose : nil)
        }
        wrap({ _ in 11 }, { $0.image?.absoluteString }) { MarkdownWrapper(open: "![", close: "](\($0))", content: $2) }
        for style in [InlinePresentationIntent.stronglyEmphasized, .emphasized, .strikethrough] {
            wrap({ $0.order(of: style) }, { $0.inline.contains(style) ? "" : nil }) {
                MarkdownWrapper(open: $1.mark(of: style), close: $1.mark(of: style), content: $2, delimits: true)
            }
        }
        // HTML shows as written, as code does.
        wrap({ _ in 0 }, { $0.inline.contains(.blockHTML) ? "" : nil }) { MarkdownWrapper(open: $0, close: $0, content: $2, literal: true) }
        wrap({ _ in 12 }, { $0.code?.open }) { MarkdownWrapper(open: $0, close: $1.code?.close ?? $0, content: $2, literal: true) }
        // Wider syntax encloses narrower syntax that starts with it.
        return wrappers.map { wrappers in
            wrappers.sorted {
                let (first, second) = ($0.wrapper.content, $1.wrapper.content)
                return (first.location, -first.length, $0.order) < (second.location, -second.length, $1.order)
            }.map(\.wrapper)
        }
    }

    /// The markers of the list items a block starts, outermost first, and
    /// the list level of the first. An item starts with its first block,
    /// which may also start items nested in it.
    private mutating func startItems(_ context: MarkdownContext, line number: Int?) -> (markers: [String], level: Int)? {
        let items = context.items.filter { !markedItems.contains($0.identity) }
        guard let first = items.first else { return nil }
        markedItems.formUnion(items.map(\.identity))
        // The markers written on the line end with the starting items'.
        let delimiters = number.map { source.containers(ofLine: $0).delimiters } ?? []
        let markers = items.enumerated().map { index, item in
            guard item.ordered else { return ["•", "◦", "▪"][min(item.level, 3) - 1] }
            let written = delimiters.count - items.count + index
            return "\(item.ordinal)\(delimiters.indices.contains(written) && !delimiters[written].isEmpty ? delimiters[written] : ".")"
        }
        return (markers, first.level)
    }

    /// Shows the markers of the items a code block, table or rule starts on
    /// a line of their own, which stands for the source line holding them.
    private mutating func writeItemStart(_ context: MarkdownContext, line number: Int?) {
        guard let start = startItems(context, line: number) else { return }
        startLine(paragraph(context, markerLevel: start.level), font: ConversationText.font)
        append(start.markers.map { "\t\($0)\t" }.joined(), font: ConversationText.font, context: context,
               origin: number.map { number in
                   let marks = NSRange(location: 0, length: start.markers.reduce(0) { $0 + $1.utf16.count + 2 })
                   return MarkdownOrigin(source: source, places: [MarkdownPlace(shown: marks, source: source.line(number), exact: false)],
                                         block: number, isMarker: true)
               })
    }

    private static func taskMarker(_ text: String?) -> (marker: String, length: Int)? {
        guard let text else { return nil }
        if text.hasPrefix("[ ] ") { return ("☐", 4) }
        if text.hasPrefix("[x] ") || text.hasPrefix("[X] ") { return ("☑", 4) }
        return nil
    }

    private mutating func writeCode(_ block: MarkdownBlock, context: MarkdownContext, final: Bool) {
        var code = block.runs.map(\.text).joined()
        if code.hasSuffix("\n") { code.removeLast() }
        let box = ConversationCodeBlock()
        box.backgroundColor = ConversationText.codeBackground
        box.setContentWidth(100, type: .percentageValueType)
        box.setWidth(context.listIndent, type: .absoluteValueType, for: .margin, edge: .minX)
        box.setWidth(10, type: .absoluteValueType, for: .padding, edge: .minX)
        box.setWidth(10, type: .absoluteValueType, for: .padding, edge: .maxX)
        box.setWidth(ConversationText.codePadding, type: .absoluteValueType, for: .padding, edge: .minY)
        // Line spacing follows every line except the message's last.
        box.setWidth(ConversationText.codePadding - (final ? 0 : ConversationText.codeLineSpacing),
                     type: .absoluteValueType, for: .padding, edge: .maxY)
        let style = paragraph(MarkdownContext(quotesOf: context), spacing: ConversationText.codeLineSpacing, blocks: [box])
        let font = ConversationText.codeFont
        let lines = code.split(separator: "\n", omittingEmptySubsequences: false)
        let sourceLines = codeLines(block, shown: lines)
        for (index, line) in lines.enumerated() {
            startLine(style, font: font)
            append(String(line), font: font, context: context, origin: sourceLines.flatMap { lines in
                guard index < lines.numbers.count else { return nil }
                return codeOrigin(line, line: lines.numbers[index], block: block.lines?.lowerBound ?? 0, wrapper: lines.wrapper)
            })
        }
    }

    /// The source lines of a code block's text, and its fences.
    private func codeLines(_ block: MarkdownBlock, shown: [Substring]) -> (numbers: [Int], wrapper: MarkdownWrapper)? {
        guard let span = block.lines else { return nil }
        // A fence may follow the markers of the list items and quotes it is in.
        func fence(_ number: Int) -> (marks: String, line: String)? {
            let (_, rest) = source.containers(ofLine: number)
            guard rest.hasPrefix("```") || rest.hasPrefix("~~~") else { return nil }
            // Later lines have their quote marks, and no list marker.
            let markers = lines[number - 1].dropLast(rest.count).map { $0 == ">" || $0 == "\t" ? $0 : " " }
            return (String(rest.prefix { $0 == "`" || $0 == "~" }), String(markers) + rest)
        }
        // Indented code may show a fence's marks.
        let isIndented = span.count == shown.count && lines[span.lowerBound - 1].hasSuffix(shown[0])
        let opening = isIndented ? nil : fence(span.lowerBound)
        // The closing fence copies with the markers of its containers.
        let closing = opening != nil && span.upperBound > span.lowerBound && fence(span.upperBound) != nil ?
            String(lines[span.upperBound - 1]) : nil
        let first = span.lowerBound + (opening == nil ? 0 : 1)
        let last = span.upperBound - (closing == nil ? 0 : 1)
        let numbers = first <= last ? Array(first...last) : []
        let content = numbers.isEmpty ? NSRange(location: source.line(first).location, length: 0) :
            NSRange(location: source.line(first).location, length: NSMaxRange(source.line(last)) - source.line(first).location)
        let wrapper = MarkdownWrapper(open: opening.map { $0.line + "\n" } ?? "", close: opening.map { "\n" + (closing ?? $0.marks) } ?? "",
                                      content: content, literal: true)
        return (Array(numbers.prefix(shown.count)), wrapper)
    }

    /// A code line shown without the indentation it has in the source.
    private func codeOrigin(_ shown: Substring, line number: Int, block: Int, wrapper: MarkdownWrapper) -> MarkdownOrigin {
        let line = source.line(number), written = lines[number - 1]
        let all = NSRange(location: 0, length: shown.utf16.count)
        func content(_ text: Substring) -> Substring { text.drop { $0 == " " || $0 == "\t" } }
        var places: [MarkdownPlace] = []
        if written.hasSuffix(shown) {
            places = [MarkdownPlace(shown: all, source: NSRange(location: NSMaxRange(line) - all.length, length: all.length), exact: true)]
        } else if source.containers(ofLine: number).rest.hasSuffix(content(shown)) {
            // A tab the parser shows as spaces.
            places = [MarkdownPlace(shown: all, source: line, exact: false)]
        }
        return MarkdownOrigin(source: source, places: places, block: block, wrappers: [wrapper])
    }

    private mutating func writeRule(_ context: MarkdownContext) {
        let rule = ConversationRuleBlock()
        rule.setContentWidth(100, type: .percentageValueType)
        rule.setWidth(context.listIndent, type: .absoluteValueType, for: .margin, edge: .minX)
        rule.setWidth(1, type: .absoluteValueType, for: .border, edge: .minY)
        rule.setBorderColor(ConversationText.ruleColor, for: .minY)
        rule.setWidth(8, type: .absoluteValueType, for: .margin, edge: .minY)
        rule.setWidth(4, type: .absoluteValueType, for: .margin, edge: .maxY)
        startLine(paragraph(MarkdownContext(quotesOf: context), spacing: 0, blocks: [rule]), font: .systemFont(ofSize: 1))
    }

    private mutating func write(_ table: MarkdownTable) {
        let context = MarkdownContext(table.path)
        writeItemStart(context, line: table.lines?.lowerBound)
        var parts: [ConversationTable] = []
        var cellText: [[NSRange]] = Array(repeating: [], count: table.columns.count)
        let rows = (table.cells.keys.max() ?? 0) + 1
        let header = table.lines.map { lines in
            [lines.lowerBound, lines.lowerBound + 1].map { source.text.substring(with: source.line($0)) }.joined(separator: "\n")
        }
        for row in 0..<rows {
            if row % Self.tableRowsPerPart == 0 {
                let part = ConversationTable()
                part.numberOfColumns = table.columns.count
                part.layoutAlgorithm = .automaticLayoutAlgorithm
                part.collapsesBorders = true
                part.hidesEmptyCells = false
                part.setWidth(context.listIndent, type: .absoluteValueType, for: .margin, edge: .minX)
                part.first = parts.first
                part.firstRow = row
                parts.append(part)
            }
            let part = parts[parts.count - 1]
            let rowLine = table.cells[row]?.values.lazy.flatMap { $0 }.compactMap(\.places.first).first
                .map { source.line(source.lineNumber(at: $0.source.location)) }
            let sourceRow = rowLine.map { MarkdownTableRow(line: $0, header: row == 0 ? nil : header) }
            for (column, format) in table.columns.enumerated() {
                let cell = ConversationTableCell(table: part, startingRow: row - part.firstRow, rowSpan: 1, startingColumn: column,
                                                 columnSpan: 1)
                cell.setWidth(1, type: .absoluteValueType, for: .border)
                cell.setBorderColor(ConversationText.ruleColor)
                cell.setWidth(Self.cellPadding, type: .absoluteValueType, for: .padding, edge: .minX)
                cell.setWidth(Self.cellPadding, type: .absoluteValueType, for: .padding, edge: .maxX)
                cell.setWidth(5, type: .absoluteValueType, for: .padding, edge: .minY)
                cell.setWidth(5 - ConversationText.tableLineSpacing, type: .absoluteValueType, for: .padding, edge: .maxY)
                if row == 0 { cell.backgroundColor = ConversationText.tableHeaderBackground }
                let alignment: NSTextAlignment = switch format.alignment {
                case .center: .center
                case .right: .right
                default: .natural
                }
                let font = row == 0 ? NSFont.systemFont(ofSize: ConversationText.font.pointSize, weight: .bold) : ConversationText.font
                startLine(paragraph(MarkdownContext(quotesOf: context), spacing: ConversationText.tableLineSpacing,
                                    alignment: alignment, blocks: [cell]), font: font)
                let start = output.length
                let runs = table.cells[row]?[column] ?? []
                let wrappers = Self.wrappers(of: runs)
                for (index, run) in runs.enumerated() {
                    append(run.text, font: font, context: context, run: run,
                           origin: MarkdownOrigin(source: source, places: run.places, block: table.lines?.lowerBound ?? 0, wrappers: wrappers[index],
                                                  cell: sourceRow.map { ($0, column) }))
                }
                cellText[column].append(NSRange(location: start, length: output.length - start))
            }
        }
        let naturalWidths = cellText.map { $0.map { ceil(width(of: $0)) }.max() ?? 0 }
        let minimumWidths = cellText.map { cells in cells.map { longestWord(in: $0) }.max() ?? 0 }
        for part in parts {
            part.naturalWidths = naturalWidths
            part.minimumWidths = minimumWidths
        }
    }

    /// The width of text on one line, as AppKit draws it.
    private func width(of range: NSRange) -> CGFloat {
        guard range.length > 0 else { return 0 }
        return CTLineGetTypographicBounds(CTLineCreateWithAttributedString(output.attributedSubstring(from: range)), nil, nil, nil)
    }

    /// The widest run of text between spaces, which a column cannot wrap.
    private mutating func longestWord(in range: NSRange) -> CGFloat {
        let text = output.mutableString
        var widest: CGFloat = 0, start = range.location
        for index in range.location...NSMaxRange(range) {
            guard index == NSMaxRange(range) || text.character(at: index) == 0x20 else { continue }
            if index > start { widest = max(widest, ceil(wordWidth(NSRange(location: start, length: index - start)))) }
            start = index + 1
        }
        return widest
    }

    /// A word in one font measures as its text in that font, once.
    private mutating func wordWidth(_ range: NSRange) -> CGFloat {
        var uniform = NSRange()
        let word = output.mutableString.substring(with: range)
        guard let font = output.attribute(.font, at: range.location, longestEffectiveRange: &uniform, in: range) as? NSFont,
              uniform == range, !word.contains("\t") else { return width(of: range) }
        let key = WordKey(word: word, font: font)
        if let width = wordWidths[key] { return width }
        let width = CTLineGetTypographicBounds(CTLineCreateWithAttributedString(NSAttributedString(string: word, attributes: [.font: font])),
                                               nil, nil, nil)
        wordWidths[key] = width
        return width
    }

    // MARK: Lines and text

    private mutating func startLine(_ style: NSParagraphStyle, font: NSFont) {
        if let line { output.append(NSAttributedString(string: "\n", attributes: line)) }
        lineRuns.current = 0
        line = [.font: font, .foregroundColor: ConversationText.color, .paragraphStyle: style]
    }

    private mutating func append(_ text: String, font: NSFont, context: MarkdownContext, run: MarkdownRun? = nil,
                                 origin: MarkdownOrigin? = nil) {
        guard !text.isEmpty, var attributes = line else { return }
        lineRuns.current += 1
        lineRuns.most = max(lineRuns.most, lineRuns.current)
        if let origin { attributes[.markdownOrigin] = origin }
        var code = false
        var traits: NSFontDescriptor.SymbolicTraits = []
        if let run {
            if run.inline.contains(.code) {
                code = true
                attributes[.backgroundColor] = ConversationText.codeBackground
            }
            if run.inline.contains(.stronglyEmphasized) { traits.insert(.bold) }
            if run.inline.contains(.emphasized) { traits.insert(.italic) }
            if run.inline.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link, let scheme = link.scheme?.lowercased(), ConversationMarkdown.linkSchemes.contains(scheme) {
                attributes[.link] = link
            }
        }
        attributes[.font] = styled(font, code: code, traits: traits)
        if !context.quotes.isEmpty { attributes[.foregroundColor] = ConversationText.quoteColor }
        output.append(NSAttributedString(string: text, attributes: attributes))
    }

    /// Inline code's font, or a font with the traits of bold or emphasized text.
    private mutating func styled(_ font: NSFont, code: Bool, traits: NSFontDescriptor.SymbolicTraits) -> NSFont {
        guard code || !traits.isEmpty else { return font }
        let key = FontKey(base: font, code: code, traits: traits.rawValue)
        if let styled = fonts[key] { return styled }
        var styled = code ? NSFont.monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular) : font
        if !traits.isEmpty {
            let descriptor = styled.fontDescriptor.withSymbolicTraits(styled.fontDescriptor.symbolicTraits.union(traits))
            styled = NSFont(descriptor: descriptor, size: styled.pointSize) ?? styled
        }
        fonts[key] = styled
        return styled
    }

    /// A line's paragraph style. A line that starts list items starts at the
    /// marker of the first, at `markerLevel`. Lines laid out alike share one.
    private mutating func paragraph(_ context: MarkdownContext, markerLevel: Int? = nil, spacing: CGFloat = ConversationText.lineSpacing,
                                    alignment: NSTextAlignment = .natural, blocks: [NSTextBlock] = []) -> NSParagraphStyle {
        let key = StyleKey(listLevel: context.listLevel, markerLevel: context.listLevel > 0 ? markerLevel : nil, spacing: spacing,
                           alignment: alignment.rawValue, quotes: context.quotes, blocks: blocks.map(ObjectIdentifier.init))
        if let style = styles[key] { return style }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = spacing
        style.lineBreakStrategy = .standard
        style.alignment = alignment
        if context.listLevel > 0 {
            let first = markerLevel ?? context.listLevel
            style.headIndent = context.listIndent
            style.firstLineHeadIndent = markerLevel.map { CGFloat($0 - 1) * ConversationMarkdown.listIndent } ?? context.listIndent
            // Each marker ends just before its item's text.
            style.tabStops = (first...context.listLevel).flatMap { level in
                let text = CGFloat(level) * ConversationMarkdown.listIndent
                return [NSTextTab(textAlignment: .right, location: text - 6), NSTextTab(textAlignment: .left, location: text)]
            }
            style.defaultTabInterval = 28
        }
        let quotes = context.quotes.map { identity in
            if let block = quoteBlocks[identity] { return block }
            let block = ConversationQuoteBlock()
            block.setContentWidth(100, type: .percentageValueType)
            block.setWidth(2, type: .absoluteValueType, for: .border, edge: .minX)
            block.setBorderColor(ConversationText.quoteBorder, for: .minX)
            block.setWidth(10, type: .absoluteValueType, for: .padding, edge: .minX)
            quoteBlocks[identity] = block
            return block
        }
        if !quotes.isEmpty || !blocks.isEmpty { style.textBlocks = quotes + blocks }
        styles[key] = style
        return style
    }
}

private extension MarkdownContext {
    /// Only the block quotes around a block that lays out its own indent.
    init(quotesOf context: MarkdownContext) {
        self.init([])
        quotes = context.quotes
    }
}

/// A text block that draws its borders and background as drawn, apart from
/// text highlights.
class ConversationTextBlock: NSTextBlock {
    override func drawBackground(withFrame frameRect: NSRect, in controlView: NSView?, characterRange charRange: NSRange,
                                 layoutManager: NSLayoutManager) {
        let draw = { super.drawBackground(withFrame: frameRect, in: controlView, characterRange: charRange, layoutManager: layoutManager) }
        if let manager = layoutManager as? ConversationLayoutManager { manager.decorateBlock(draw) } else { draw() }
    }
}

final class ConversationQuoteBlock: ConversationTextBlock {}

final class ConversationRuleBlock: ConversationTextBlock {}

/// A table whose columns fit their text: as wide as their widest cell when
/// the table fits, otherwise as wide as their longest word, with the rest of
/// the width shared by the columns that need it, as tables do on the web.
///
/// A long table is made of parts of a few rows each, which draw as one
/// table. AppKit lays out a row only after the rows above it in its table,
/// so showing the end of one long table would lay out all of it.
final class ConversationTable: NSTextTable {
    var naturalWidths: [CGFloat] = []
    var minimumWidths: [CGFloat] = []
    /// The table's first part, when this part continues it.
    var first: ConversationTable?
    /// The row of the whole table that this part starts with.
    var firstRow = 0

    func columnWidths(available: CGFloat, inset: CGFloat) -> [CGFloat] {
        let natural = naturalWidths.map { $0 + inset }, minimum = minimumWidths.map { $0 + inset }
        if natural.reduce(0, +) <= available { return natural }
        let floor = minimum.reduce(0, +)
        if floor >= available { return minimum.map { $0 * available / max(floor, 1) } }
        let slack = zip(natural, minimum).map { $0 - $1 }
        let total = slack.reduce(0, +)
        return zip(minimum, slack).map { $0 + (available - floor) * $1 / max(total, 1) }
    }

    /// Places a cell's text in its column; the cell's bounds follow from it.
    override func rect(for block: NSTextTableBlock, layoutAt startingPoint: NSPoint, in rect: NSRect,
                       textContainer: NSTextContainer, characterRange charRange: NSRange) -> NSRect {
        var placed = super.rect(for: block, layoutAt: startingPoint, in: rect, textContainer: textContainer, characterRange: charRange)
        // A table leaves half its top border above its first row. A later
        // part shares the border of the row above it, as the next row would;
        // the rest of a row lines up with its first cell.
        if first != nil, block.startingRow == 0, block.startingColumn == 0 {
            placed.origin.y -= block.width(for: .border, edge: .minY) / 2
        }
        guard naturalWidths.count == numberOfColumns, block.startingColumn + block.columnSpan <= numberOfColumns else { return placed }
        // Collapsed borders are shared by neighboring cells.
        let leading = block.width(for: .padding, edge: .minX) + block.width(for: .border, edge: .minX) / 2
        let trailing = block.width(for: .padding, edge: .maxX) + block.width(for: .border, edge: .maxX) / 2
        // A table in a list item starts under the item's text. Its outer
        // borders lie within the text's width, as other blocks' edges do;
        // a table's borders are alike all around.
        let start = width(for: .margin, edge: .minX) + block.width(for: .border, edge: .minX) / 2
        let widths = columnWidths(available: rect.width - start - block.width(for: .border, edge: .maxX) / 2, inset: leading + trailing)
        placed.origin.x = rect.minX + start + widths[..<block.startingColumn].reduce(0, +) + leading
        placed.size.width = widths[block.startingColumn..<(block.startingColumn + block.columnSpan)].reduce(0, +) - leading - trailing
        return placed
    }
}

/// A table cell, drawn as AppKit draws the cells of a table with collapsed
/// borders: its background inside its borders, then its left, top, right and
/// bottom borders, each centered on its edge. AppKit's own drawing asks each
/// block around the cell for its table, which a block quote around a table
/// does not have.
final class ConversationTableCell: NSTextTableBlock {
    override func drawBackground(withFrame frameRect: NSRect, in controlView: NSView?, characterRange charRange: NSRange,
                                 layoutManager: NSLayoutManager) {
        let draw = { self.draw(frameRect, characterRange: charRange, layoutManager: layoutManager) }
        if let manager = layoutManager as? ConversationLayoutManager { manager.decorateBlock(draw) } else { draw() }
    }

    private func draw(_ frame: NSRect, characterRange: NSRange, layoutManager: NSLayoutManager) {
        let left = width(for: .border, edge: .minX) / 2, top = width(for: .border, edge: .minY) / 2
        let right = width(for: .border, edge: .maxX) / 2, bottom = width(for: .border, edge: .maxY) / 2
        let inside = NSRect(x: frame.minX + left, y: frame.minY + top, width: frame.width - left - right, height: frame.height - top - bottom)
        let fills: [(NSRect, NSColor?)] = [
            (inside, backgroundColor),
            (NSRect(x: frame.minX - left, y: frame.minY - top, width: 2 * left, height: frame.height + top + bottom), borderColor(for: .minX)),
            (NSRect(x: inside.minX, y: frame.minY - top, width: inside.width, height: 2 * top), borderColor(for: .minY)),
            (NSRect(x: inside.maxX, y: frame.minY - top, width: 2 * right, height: frame.height + top + bottom), borderColor(for: .maxX)),
            (NSRect(x: inside.minX, y: inside.maxY, width: inside.width, height: 2 * bottom), borderColor(for: .maxY))
        ]
        for (rect, color) in fills {
            guard let color, rect.width > 0, rect.height > 0 else { continue }
            var rect = rect
            // The layout manager fills with the current color.
            color.setFill()
            layoutManager.fillBackgroundRectArray(&rect, count: 1, forCharacterRange: characterRange, color: color)
        }
    }
}

/// A code block's box, with LAD's rounded corners.
final class ConversationCodeBlock: NSTextBlock {
    override func drawBackground(withFrame frameRect: NSRect, in controlView: NSView?, characterRange charRange: NSRange,
                                 layoutManager: NSLayoutManager) {
        guard let backgroundColor else { return }
        let box = NSRect(x: frameRect.minX + width(for: .margin, edge: .minX), y: frameRect.minY + width(for: .margin, edge: .minY),
                         width: frameRect.width - width(for: .margin, edge: .minX) - width(for: .margin, edge: .maxX),
                         height: frameRect.height - width(for: .margin, edge: .minY) - width(for: .margin, edge: .maxY))
        backgroundColor.setFill()
        NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
    }
}
