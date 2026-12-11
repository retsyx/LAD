import AppKit
import SwiftUI

/// Formats an agent's markdown message for the conversation, or a library's
/// markdown document.
///
/// In a message, every line break and blank line stays where the agent wrote
/// it, so a message without markdown reads exactly as written. A document
/// reflows: a paragraph's lines join, as a markdown reader shows them, and
/// blocks are a blank line apart at most. Lines that are only syntax, such
/// as code fences and table delimiter rows, take no space.
enum ConversationMarkdown {
    static let listIndent: CGFloat = 20
    static let headingSizes: [CGFloat] = [16, 14, 13]
    /// Only web and mail links open from the conversation.
    static let linkSchemes: Set<String> = ["http", "https", "mailto"]

    static func format(_ markdown: String, reflowing: Bool = false) -> NSAttributedString {
        // The parser ends lines at CR and CRLF as well as LF; the writer
        // finds the same lines only at LF.
        let markdown = markdown.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false, interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible,
            languageCode: nil, appliesSourcePositionAttributes: true)
        guard let parsed = try? AttributedString(markdown: markdown, options: options) else {
            return ConversationText.plain(markdown)
        }
        let source = MarkdownSource(markdown)
        let units = MarkdownUnit.units(in: parsed, source: source)
        guard !units.isEmpty else { return ConversationText.plain(markdown) }
        var writer = MarkdownWriter(source: source, reflowing: reflowing)
        writer.write(units)
        return writer.output
    }
}

extension NSAttributedString.Key {
    /// Where displayed text came from in an agent's markdown.
    static let markdownOrigin = NSAttributedString.Key("LADMarkdownOrigin")
}

/// An agent's markdown, with its lines located so displayed text can be
/// traced back to it.
final class MarkdownSource {
    let text: NSString
    let lines: [Substring]
    private let string: String
    private let lineStarts: [Int]

    init(_ markdown: String) {
        string = markdown
        text = markdown as NSString
        lines = markdown.split(separator: "\n", omittingEmptySubsequences: false)
        lineStarts = lines.map { $0.startIndex.utf16Offset(in: markdown) }
    }

    /// The offset of a parser position: a line and a UTF-8 column, from 1.
    func offset(line: Int, column: Int) -> Int {
        guard line >= 1 else { return 0 }
        guard line <= lines.count else { return text.length }
        let content = lines[line - 1]
        return content.utf8.index(content.startIndex, offsetBy: max(0, min(column - 1, content.utf8.count))).utf16Offset(in: string)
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

    init(open: String, close: String, content: NSRange, literal: Bool = false) {
        self.open = open
        self.close = close
        self.content = content
        self.literal = literal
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
    let range: NSRange
    /// The displayed text is the source text, character for character.
    let exact: Bool
    /// Outermost first.
    let wrappers: [MarkdownWrapper]
    let cell: (row: MarkdownTableRow, column: Int)?

    init(source: MarkdownSource, range: NSRange, exact: Bool, wrappers: [MarkdownWrapper] = [],
         cell: (row: MarkdownTableRow, column: Int)? = nil) {
        self.source = source
        self.range = range
        self.exact = exact
        self.wrappers = wrappers
        self.cell = cell
    }
}

/// One level of markdown structure, outermost first in a path.
private struct MarkdownNode {
    let kind: PresentationIntent.Kind
    let identity: Int
}

/// Inline text and its markdown styling.
private struct MarkdownRun {
    var text: String
    var inline: InlinePresentationIntent
    var link: URL?
    /// The text's place in the source, without the syntax around it.
    var source: NSRange?
    var exact = false
}

/// A paragraph, heading, code block, table cell or thematic break.
private struct MarkdownBlock {
    var path: [MarkdownNode]
    var runs: [MarkdownRun] = []
    var lines: ClosedRange<Int>?

    var leaf: MarkdownNode { path[path.count - 1] }
}

private struct MarkdownTable {
    var path: [MarkdownNode]
    var identity: Int
    var columns: [PresentationIntent.TableColumn]
    /// Row 0 is the header. The parser leaves out empty cells.
    var cells: [Int: [Int: [MarkdownRun]]] = [:]
    var lines: ClosedRange<Int>?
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

    static func units(in parsed: AttributedString, source: MarkdownSource) -> [MarkdownUnit] {
        var units: [MarkdownUnit] = []
        for block in blocks(in: parsed, source: source) {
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
            units.append(.table(table))
        }
        // A thematic break carries no source position: it is the first
        // nonblank line after the preceding block.
        let lines = source.lines
        var next = 1
        for index in units.indices {
            if units[index].lines == nil,
               let line = (next...max(next, lines.count)).first(where: { $0 <= lines.count && !MarkdownSource.isBlank(lines[$0 - 1]) }) {
                units[index].lines = line...line
            }
            if let lines = units[index].lines { next = lines.upperBound + 1 }
        }
        return units
    }

    private static func blocks(in parsed: AttributedString, source: MarkdownSource) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var html = 0
        for run in parsed.runs {
            let components = run.presentationIntent?.components ?? []
            var text = String(parsed[run.range].characters)
            var path = components.reversed().map { MarkdownNode(kind: $0.kind, identity: $0.identity) }
            // An HTML block has no intent, and its text ends with the line
            // break the next line shows.
            if path.isEmpty {
                html -= 1
                path = [MarkdownNode(kind: .paragraph, identity: html)]
                if text.hasSuffix("\n") { text.removeLast() }
            }
            var piece = MarkdownRun(text: text, inline: run.inlinePresentationIntent ?? [], link: run.link)
            if let position = run.markdownSourcePosition {
                let start = source.offset(line: position.startLine, column: position.startColumn)
                // Columns end with the run's last byte; column 0 is the line break before.
                let end = position.endColumn == 0 ? source.offset(line: position.endLine, column: 1) :
                    source.offset(line: position.endLine, column: position.endColumn + 1)
                let range = NSRange(location: start, length: max(0, end - start))
                piece.source = range
                piece.exact = source.text.substring(with: range) == piece.text
            }
            let lines = run.markdownSourcePosition.map { position -> ClosedRange<Int> in
                // A position ending at column 0 ends with the previous line's break.
                let end = position.endColumn == 0 ? position.endLine - 1 : position.endLine
                return position.startLine...max(position.startLine, end)
            }
            if let last = blocks.last, last.leaf.identity == path[path.count - 1].identity {
                blocks[blocks.count - 1].runs.append(piece)
                blocks[blocks.count - 1].lines = merge(last.lines, lines)
            } else {
                blocks.append(MarkdownBlock(path: path, runs: [piece], lines: lines))
            }
        }
        return blocks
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
    private static let cellPadding: CGFloat = 8
    let output = NSMutableAttributedString()
    private let source: MarkdownSource
    private let reflowing: Bool
    private var lines: [Substring] { source.lines }
    /// The current line's paragraph attributes; its line break takes them.
    private var line: [NSAttributedString.Key: Any]?
    private var quoteBlocks: [Int: NSTextBlock] = [:]
    private var markedItems: Set<Int> = []

    init(source: MarkdownSource, reflowing: Bool) {
        self.source = source
        self.reflowing = reflowing
    }

    mutating func write(_ units: [MarkdownUnit]) {
        let first = units.compactMap(\.lines).first?.lowerBound ?? 1
        if !reflowing { writeBlankLines(1..<first, quotes: []) }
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
            let final = index == units.count - 1 && trailing == 0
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
            runs[0].text.removeFirst(check.length)
            runs[0].source = runs[0].source.map { NSRange(location: $0.location + check.length, length: max(0, $0.length - check.length)) }
        }
        startLine(paragraph(context, markerLevel: start?.level), font: font)
        if let start { append(start.markers.map { "\t\($0)\t" }.joined(), font: font, context: context) }
        let wrappers = Self.wrappers(of: runs)
        for (index, run) in runs.enumerated() {
            if !run.inline.isDisjoint(with: [.softBreak, .lineBreak]) {
                // A reflowed line break that isn't hard shows as the space the parser gives it.
                if reflowing, !run.inline.contains(.lineBreak) { append(run.text, font: font, context: context, run: run) }
                else { startLine(paragraph(context), font: font) }
                continue
            }
            let origin = origin(of: run, wrappers: wrappers[index])
            for (index, piece) in run.text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                if index > 0 { startLine(paragraph(context), font: font) }
                append(String(piece), font: font, context: context, run: run, origin: origin)
            }
        }
    }

    private func origin(of run: MarkdownRun, wrappers: [MarkdownWrapper],
                        cell: (row: MarkdownTableRow, column: Int)? = nil) -> MarkdownOrigin? {
        run.source.map {
            MarkdownOrigin(source: source, range: $0, exact: run.exact && !run.text.contains("\n"), wrappers: wrappers, cell: cell)
        }
    }

    /// The inline syntax around each run: bold, emphasis, strikethrough,
    /// code and links, each spanning the consecutive runs it styles.
    private static func wrappers(of runs: [MarkdownRun]) -> [[MarkdownWrapper]] {
        var wrappers = Array(repeating: [MarkdownWrapper](), count: runs.count)
        func wrap(_ key: (MarkdownRun) -> String?, _ make: (String, NSRange) -> MarkdownWrapper) {
            var index = 0
            while index < runs.count {
                guard let value = key(runs[index]) else { index += 1; continue }
                var last = index
                while last + 1 < runs.count, key(runs[last + 1]) == value { last += 1 }
                let sources = runs[index...last].compactMap(\.source)
                if let first = sources.first, let end = sources.last.map(NSMaxRange) {
                    let wrapper = make(value, NSRange(location: first.location, length: end - first.location))
                    for styled in index...last { wrappers[styled].append(wrapper) }
                }
                index = last + 1
            }
        }
        wrap({ $0.link?.absoluteString }) { MarkdownWrapper(open: "[", close: "](\($0))", content: $1) }
        for (style, marker) in [(InlinePresentationIntent.stronglyEmphasized, "**"), (.emphasized, "*"), (.strikethrough, "~~")] {
            wrap({ $0.inline.contains(style) ? marker : nil }) { MarkdownWrapper(open: $0, close: $0, content: $1) }
        }
        wrap({ $0.inline.contains(.code) ? "`" : nil }) { MarkdownWrapper(open: $0, close: $0, content: $1, literal: true) }
        // Wider syntax encloses narrower syntax that starts with it.
        return wrappers.map { $0.sorted { ($0.content.location, -$0.content.length) < ($1.content.location, -$1.content.length) } }
    }

    /// The markers of the list items a block starts, outermost first, and
    /// the list level of the first. An item starts with its first block,
    /// which may also start items nested in it.
    private mutating func startItems(_ context: MarkdownContext, line number: Int?) -> (markers: [String], level: Int)? {
        let items = context.items.filter { !markedItems.contains($0.identity) }
        guard let first = items.first else { return nil }
        markedItems.formUnion(items.map(\.identity))
        // The markers written on the line end with the starting items'.
        let delimiters = number.map { containers(ofLine: $0).delimiters } ?? []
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
               origin: number.map { MarkdownOrigin(source: source, range: source.line($0), exact: false) })
    }

    /// The list markers at the start of a line, as their delimiters: "."
    /// or ")" for an ordered item, "" for a bullet; and the rest of the line
    /// after them and any block quote markers.
    private func containers(ofLine number: Int) -> (delimiters: [String], rest: Substring) {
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
        let sourceLines = codeLines(block, count: lines.count)
        for (index, line) in lines.enumerated() {
            startLine(style, font: font)
            append(String(line), font: font, context: context, origin: sourceLines.flatMap { lines in
                index < lines.numbers.count ? codeOrigin(String(line), line: lines.numbers[index], wrapper: lines.wrapper) : nil
            })
        }
    }

    /// The source lines of a code block's text, and its fences.
    private func codeLines(_ block: MarkdownBlock, count: Int) -> (numbers: [Int], wrapper: MarkdownWrapper)? {
        guard let span = block.lines else { return nil }
        // A fence may follow the markers of the list items and quotes it is in.
        func fence(_ number: Int) -> String? {
            let line = containers(ofLine: number).rest.trimmingCharacters(in: .whitespaces)
            return line.hasPrefix("```") || line.hasPrefix("~~~") ? line : nil
        }
        let opening = fence(span.lowerBound)
        // The closing fence copies with the markers of its containers.
        let closing = opening != nil && span.upperBound > span.lowerBound && fence(span.upperBound) != nil ?
            String(lines[span.upperBound - 1]) : nil
        let first = span.lowerBound + (opening == nil ? 0 : 1)
        let last = span.upperBound - (closing == nil ? 0 : 1)
        let numbers = first <= last ? Array(first...last) : []
        let content = numbers.isEmpty ? NSRange(location: source.line(first).location, length: 0) :
            NSRange(location: source.line(first).location, length: NSMaxRange(source.line(last)) - source.line(first).location)
        let wrapper = MarkdownWrapper(open: opening.map { $0 + "\n" } ?? "",
                                      close: opening == nil ? "" : "\n" + (closing ?? String(opening!.prefix { $0 == "`" || $0 == "~" })),
                                      content: content, literal: true)
        return (Array(numbers.prefix(count)), wrapper)
    }

    /// A code line shown without the indentation it has in the source.
    private func codeOrigin(_ shown: String, line number: Int, wrapper: MarkdownWrapper) -> MarkdownOrigin {
        let line = source.line(number)
        let length = (shown as NSString).length
        let exact = source.text.substring(with: line).hasSuffix(shown)
        return MarkdownOrigin(source: source, range: exact ? NSRange(location: NSMaxRange(line) - length, length: length) : line,
                              exact: exact, wrappers: [wrapper])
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
        let textTable = ConversationTable()
        textTable.numberOfColumns = table.columns.count
        textTable.layoutAlgorithm = .automaticLayoutAlgorithm
        textTable.collapsesBorders = true
        textTable.hidesEmptyCells = false
        textTable.setWidth(context.listIndent, type: .absoluteValueType, for: .margin, edge: .minX)
        var cellText: [[NSRange]] = Array(repeating: [], count: table.columns.count)
        let rows = (table.cells.keys.max() ?? 0) + 1
        let header = table.lines.map { lines in
            [lines.lowerBound, lines.lowerBound + 1].map { source.text.substring(with: source.line($0)) }.joined(separator: "\n")
        }
        for row in 0..<rows {
            let rowLine = table.cells[row]?.values.lazy.flatMap { $0 }.compactMap(\.source).first.map { source.line(source.lineNumber(at: $0.location)) }
            let sourceRow = rowLine.map { MarkdownTableRow(line: $0, header: row == 0 ? nil : header) }
            for (column, format) in table.columns.enumerated() {
                let cell = ConversationTableCell(table: textTable, startingRow: row, rowSpan: 1, startingColumn: column, columnSpan: 1)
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
                           origin: origin(of: run, wrappers: wrappers[index], cell: sourceRow.map { ($0, column) }))
                }
                cellText[column].append(NSRange(location: start, length: output.length - start))
            }
        }
        textTable.naturalWidths = cellText.map { $0.map { ceil(output.attributedSubstring(from: $0).size().width) }.max() ?? 0 }
        textTable.minimumWidths = cellText.map { $0.map(longestWord).max() ?? 0 }
    }

    /// The widest run of text between spaces, which a column cannot wrap.
    private func longestWord(in range: NSRange) -> CGFloat {
        let text = output.string as NSString
        var widest: CGFloat = 0, start = range.location
        for index in range.location...NSMaxRange(range) {
            guard index == NSMaxRange(range) || text.character(at: index) == 0x20 else { continue }
            if index > start {
                widest = max(widest, ceil(output.attributedSubstring(from: NSRange(location: start, length: index - start)).size().width))
            }
            start = index + 1
        }
        return widest
    }

    // MARK: Lines and text

    private mutating func startLine(_ style: NSParagraphStyle, font: NSFont) {
        if let line { output.append(NSAttributedString(string: "\n", attributes: line)) }
        line = [.font: font, .foregroundColor: ConversationText.color, .paragraphStyle: style]
    }

    private func append(_ text: String, font: NSFont, context: MarkdownContext, run: MarkdownRun? = nil,
                        origin: MarkdownOrigin? = nil) {
        guard !text.isEmpty, var attributes = line else { return }
        if let origin { attributes[.markdownOrigin] = origin }
        var font = font
        var traits: NSFontDescriptor.SymbolicTraits = []
        if let run {
            if run.inline.contains(.code) {
                font = .monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular)
                attributes[.backgroundColor] = ConversationText.codeBackground
            }
            if run.inline.contains(.stronglyEmphasized) { traits.insert(.bold) }
            if run.inline.contains(.emphasized) { traits.insert(.italic) }
            if run.inline.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link, let scheme = link.scheme?.lowercased(), ConversationMarkdown.linkSchemes.contains(scheme) {
                attributes[.link] = link
            }
        }
        if !traits.isEmpty {
            let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(traits))
            font = NSFont(descriptor: descriptor, size: font.pointSize) ?? font
        }
        attributes[.font] = font
        if !context.quotes.isEmpty { attributes[.foregroundColor] = ConversationText.quoteColor }
        output.append(NSAttributedString(string: text, attributes: attributes))
    }

    /// A line's paragraph style. A line that starts list items starts at the
    /// marker of the first, at `markerLevel`.
    private mutating func paragraph(_ context: MarkdownContext, markerLevel: Int? = nil, spacing: CGFloat = ConversationText.lineSpacing,
                                    alignment: NSTextAlignment = .natural, blocks: [NSTextBlock] = []) -> NSParagraphStyle {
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
final class ConversationTable: NSTextTable {
    var naturalWidths: [CGFloat] = []
    var minimumWidths: [CGFloat] = []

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
        guard naturalWidths.count == numberOfColumns, block.startingColumn + block.columnSpan <= numberOfColumns else { return placed }
        // Collapsed borders are shared by neighboring cells.
        let leading = block.width(for: .padding, edge: .minX) + block.width(for: .border, edge: .minX) / 2
        let trailing = block.width(for: .padding, edge: .maxX) + block.width(for: .border, edge: .maxX) / 2
        // A table in a list item starts under the item's text.
        let indent = width(for: .margin, edge: .minX)
        let widths = columnWidths(available: rect.width - indent, inset: leading + trailing)
        placed.origin.x = rect.minX + indent + widths[..<block.startingColumn].reduce(0, +) + leading
        placed.size.width = widths[block.startingColumn..<(block.startingColumn + block.columnSpan)].reduce(0, +) - leading - trailing
        return placed
    }
}

final class ConversationTableCell: NSTextTableBlock {
    override func drawBackground(withFrame frameRect: NSRect, in controlView: NSView?, characterRange charRange: NSRange,
                                 layoutManager: NSLayoutManager) {
        let draw = { super.drawBackground(withFrame: frameRect, in: controlView, characterRange: charRange, layoutManager: layoutManager) }
        if let manager = layoutManager as? ConversationLayoutManager { manager.decorateBlock(draw) } else { draw() }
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
