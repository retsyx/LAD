import AppKit
import SwiftUI

/// Formats an agent's markdown message for the conversation.
///
/// Every line break and blank line stays where the agent wrote it, so a
/// message without markdown reads exactly as written. Lines that are only
/// syntax, such as code fences and table delimiter rows, take no space.
enum ConversationMarkdown {
    static let listIndent: CGFloat = 20
    static let headingSizes: [CGFloat] = [16, 14, 13]
    /// Only web and mail links open from the conversation.
    static let linkSchemes: Set<String> = ["http", "https", "mailto"]

    static func format(_ markdown: String) -> NSAttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false, interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible,
            languageCode: nil, appliesSourcePositionAttributes: true)
        guard let parsed = try? AttributedString(markdown: markdown, options: options) else {
            return ConversationText.plain(markdown)
        }
        let units = MarkdownUnit.units(in: parsed, source: markdown)
        guard !units.isEmpty else { return ConversationText.plain(markdown) }
        var writer = MarkdownWriter(source: markdown)
        writer.write(units)
        return writer.output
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

    static func units(in parsed: AttributedString, source: String) -> [MarkdownUnit] {
        var units: [MarkdownUnit] = []
        for block in blocks(in: parsed) {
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
        let lines = MarkdownWriter.lines(of: source)
        var next = 1
        for index in units.indices {
            if units[index].lines == nil,
               let line = (next...max(next, lines.count)).first(where: { $0 <= lines.count && !MarkdownWriter.isBlank(lines[$0 - 1]) }) {
                units[index].lines = line...line
            }
            if let lines = units[index].lines { next = lines.upperBound + 1 }
        }
        return units
    }

    private static func blocks(in parsed: AttributedString) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        for run in parsed.runs {
            let components = run.presentationIntent?.components ?? []
            let path = components.isEmpty ? [MarkdownNode(kind: .paragraph, identity: -1)] :
                components.reversed().map { MarkdownNode(kind: $0.kind, identity: $0.identity) }
            let piece = MarkdownRun(text: String(parsed[run.range].characters), inline: run.inlinePresentationIntent ?? [],
                                    link: run.link)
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
    var item: (identity: Int, ordinal: Int, ordered: Bool)?

    init(_ path: [MarkdownNode]) {
        var ordered = false
        for node in path {
            switch node.kind {
            case .blockQuote: quotes.append(node.identity)
            case .orderedList: ordered = true; listLevel += 1
            case .unorderedList: ordered = false; listLevel += 1
            case .listItem(let ordinal): item = (node.identity, ordinal, ordered)
            default: break
            }
        }
    }
}

private struct MarkdownWriter {
    private static let cellPadding: CGFloat = 8
    let output = NSMutableAttributedString()
    private let lines: [Substring]
    /// The current line's paragraph attributes; its line break takes them.
    private var line: [NSAttributedString.Key: Any]?
    private var quoteBlocks: [Int: NSTextBlock] = [:]
    private var markedItems: Set<Int> = []

    init(source: String) {
        lines = Self.lines(of: source)
    }

    static func lines(of source: String) -> [Substring] {
        source.split(separator: "\n", omittingEmptySubsequences: false)
    }

    /// Blank, or blank inside a block quote.
    static func isBlank(_ line: Substring) -> Bool {
        line.allSatisfy { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == ">" }
    }

    mutating func write(_ units: [MarkdownUnit]) {
        let first = units.compactMap(\.lines).first?.lowerBound ?? 1
        writeBlankLines(1..<first, quotes: [])
        var previous: MarkdownUnit?
        let last = units.compactMap(\.lines).last?.upperBound ?? lines.count
        let trailing = ((last + 1)..<(lines.count + 1)).filter { Self.isBlank(lines[$0 - 1]) }.count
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
        writeBlankLines((last + 1)..<(lines.count + 1), quotes: [])
    }

    private mutating func writeBlankLines(_ range: Range<Int>, quotes: [Int]) {
        var context = MarkdownContext([])
        context.quotes = quotes
        for number in range where number >= 1 && number <= lines.count && Self.isBlank(lines[number - 1]) {
            startLine(paragraph(context), font: ConversationText.font)
        }
    }

    // MARK: Blocks

    private mutating func write(_ block: MarkdownBlock, final: Bool) {
        let context = MarkdownContext(block.path)
        switch block.leaf.kind {
        case .codeBlock:
            if let item = context.item { markedItems.insert(item.identity) }
            writeCode(block, context: context, final: final)
        case .thematicBreak:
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
        var marker: String?
        if let item = context.item, markedItems.insert(item.identity).inserted {
            if item.ordered {
                marker = "\(item.ordinal)\(delimiter(onLine: block.lines?.lowerBound))"
            } else if let check = Self.taskMarker(runs.first?.text) {
                marker = check.marker
                runs[0].text.removeFirst(check.length)
            } else {
                marker = ["•", "◦", "▪"][min(context.listLevel, 3) - 1]
            }
        }
        startLine(paragraph(context, markerLine: marker != nil), font: font)
        if let marker { append("\t\(marker)\t", font: font, context: context) }
        for run in runs {
            if !run.inline.isDisjoint(with: [.softBreak, .lineBreak]) {
                startLine(paragraph(context), font: font)
                continue
            }
            for (index, piece) in run.text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                if index > 0 { startLine(paragraph(context), font: font) }
                append(String(piece), font: font, context: context, run: run)
            }
        }
    }

    /// An ordered item's "." or ")", as written on its first line.
    private func delimiter(onLine number: Int?) -> String {
        guard let number, number >= 1, number <= lines.count else { return "." }
        let marker = lines[number - 1].drop { $0 == " " || $0 == "\t" || $0 == ">" }.drop { $0.isASCII && $0.isNumber }
        return marker.first == ")" ? ")" : "."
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
        box.setWidth(CGFloat(context.listLevel) * ConversationMarkdown.listIndent, type: .absoluteValueType, for: .margin, edge: .minX)
        box.setWidth(10, type: .absoluteValueType, for: .padding, edge: .minX)
        box.setWidth(10, type: .absoluteValueType, for: .padding, edge: .maxX)
        box.setWidth(ConversationText.codePadding, type: .absoluteValueType, for: .padding, edge: .minY)
        // Line spacing follows every line except the message's last.
        box.setWidth(ConversationText.codePadding - (final ? 0 : ConversationText.codeLineSpacing),
                     type: .absoluteValueType, for: .padding, edge: .maxY)
        let style = paragraph(MarkdownContext(quotesOf: context), spacing: ConversationText.codeLineSpacing, blocks: [box])
        let font = ConversationText.codeFont
        for line in code.split(separator: "\n", omittingEmptySubsequences: false) {
            startLine(style, font: font)
            append(String(line), font: font, context: context)
        }
    }

    private mutating func writeRule(_ context: MarkdownContext) {
        let rule = ConversationTextBlock()
        rule.setContentWidth(100, type: .percentageValueType)
        rule.setWidth(1, type: .absoluteValueType, for: .border, edge: .minY)
        rule.setBorderColor(ConversationText.ruleColor, for: .minY)
        rule.setWidth(8, type: .absoluteValueType, for: .margin, edge: .minY)
        rule.setWidth(4, type: .absoluteValueType, for: .margin, edge: .maxY)
        startLine(paragraph(MarkdownContext(quotesOf: context), spacing: 0, blocks: [rule]), font: .systemFont(ofSize: 1))
    }

    private mutating func write(_ table: MarkdownTable) {
        let context = MarkdownContext(table.path)
        let textTable = ConversationTable()
        textTable.numberOfColumns = table.columns.count
        textTable.layoutAlgorithm = .automaticLayoutAlgorithm
        textTable.collapsesBorders = true
        textTable.hidesEmptyCells = false
        var cellText: [[NSRange]] = Array(repeating: [], count: table.columns.count)
        let rows = (table.cells.keys.max() ?? 0) + 1
        for row in 0..<rows {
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
                for run in table.cells[row]?[column] ?? [] {
                    append(run.text, font: font, context: context, run: run)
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

    private func append(_ text: String, font: NSFont, context: MarkdownContext, run: MarkdownRun? = nil) {
        guard !text.isEmpty, var attributes = line else { return }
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

    private mutating func paragraph(_ context: MarkdownContext, markerLine: Bool = false, spacing: CGFloat = ConversationText.lineSpacing,
                                    alignment: NSTextAlignment = .natural, blocks: [NSTextBlock] = []) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = spacing
        style.lineBreakStrategy = .standard
        style.alignment = alignment
        if context.listLevel > 0 {
            let indent = CGFloat(context.listLevel) * ConversationMarkdown.listIndent
            style.headIndent = indent
            style.firstLineHeadIndent = markerLine ? indent - ConversationMarkdown.listIndent : indent
            // The marker ends just before the item's text.
            style.tabStops = [NSTextTab(textAlignment: .right, location: indent - 6), NSTextTab(textAlignment: .left, location: indent)]
            style.defaultTabInterval = 28
        }
        let quotes = context.quotes.map { identity in
            if let block = quoteBlocks[identity] { return block }
            let block = ConversationTextBlock()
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
final class ConversationTextBlock: NSTextBlock {
    override func drawBackground(withFrame frameRect: NSRect, in controlView: NSView?, characterRange charRange: NSRange,
                                 layoutManager: NSLayoutManager) {
        let draw = { super.drawBackground(withFrame: frameRect, in: controlView, characterRange: charRange, layoutManager: layoutManager) }
        if let manager = layoutManager as? ConversationLayoutManager { manager.decorateBlock(draw) } else { draw() }
    }
}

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
        let widths = columnWidths(available: rect.width, inset: leading + trailing)
        placed.origin.x = rect.minX + widths[..<block.startingColumn].reduce(0, +) + leading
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
