import AppKit

/// What copying conversation text puts on the pasteboard. An agent's text
/// copies as its markdown, which plain text editors and the composer take,
/// and as formatting without colors, which documents and mail take in their
/// own colors. Requests and status messages copy as plain text.
struct ConversationCopy {
    static let markdownType = NSPasteboard.PasteboardType("net.daringfireball.markdown")

    let text: String
    let markdown: String?
    let formatted: NSAttributedString?

    static func types(markdown: Bool) -> [NSPasteboard.PasteboardType] {
        markdown ? [.string, markdownType, .rtf, .html] : [.string]
    }

    /// A whole message, shown as `displayed`.
    init(message: ChatMessage, displayed: NSAttributedString) {
        text = message.content
        let agent = message.role == "assistant"
        markdown = agent ? message.content : nil
        formatted = agent ? Self.portable(displayed) : nil
    }

    /// Selected parts of a message's displayed text.
    init(selection ranges: [NSRange], in displayed: NSAttributedString) {
        let shown = ranges.map { (displayed.string as NSString).substring(with: $0) }.joined(separator: "\n")
        guard Self.hasMarkdown(displayed) else {
            text = shown
            markdown = nil
            formatted = nil
            return
        }
        let markdown = ranges.map {
            ConversationMarkdown.markdown(for: $0, in: displayed) ?? (displayed.string as NSString).substring(with: $0)
        }.joined(separator: "\n")
        text = markdown
        self.markdown = markdown
        let selected = NSMutableAttributedString()
        for (index, range) in ranges.enumerated() {
            if index > 0 { selected.append(NSAttributedString(string: "\n")) }
            selected.append(displayed.attributedSubstring(from: range))
        }
        formatted = Self.portable(selected)
    }

    var types: [NSPasteboard.PasteboardType] { Self.types(markdown: markdown != nil) }

    /// Writes the requested types this copy has, or all of them, declaring
    /// them first unless the caller has.
    @discardableResult
    func write(to pasteboard: NSPasteboard, types requested: [NSPasteboard.PasteboardType]? = nil, declare: Bool = true) -> Bool {
        let types = requested.map { requested in self.types.filter(requested.contains) } ?? self.types
        guard !types.isEmpty else { return false }
        if declare { pasteboard.declareTypes(types, owner: nil) }
        let all = NSRange(location: 0, length: formatted?.length ?? 0)
        var wrote = false
        for type in types {
            switch type {
            case .string:
                wrote = pasteboard.setString(text, forType: .string) || wrote
            case Self.markdownType:
                if let markdown { wrote = pasteboard.setString(markdown, forType: type) || wrote }
            case .rtf:
                if let data = formatted?.rtf(from: all, documentAttributes: [:]) { wrote = pasteboard.setData(data, forType: .rtf) || wrote }
            case .html:
                if let data = try? formatted?.data(from: all, documentAttributes: [.documentType: NSAttributedString.DocumentType.html]) {
                    wrote = pasteboard.setData(data, forType: .html) || wrote
                }
            default:
                break
            }
        }
        return wrote
    }

    static func hasMarkdown(_ text: NSAttributedString) -> Bool {
        var found = false
        text.enumerateAttribute(.markdownOrigin, in: NSRange(location: 0, length: text.length)) { value, _, stop in
            if value != nil { found = true; stop.pointee = true }
        }
        return found
    }

    /// The conversation's formatting without its colors, highlights and
    /// boxes, so pasting apps show it in their own colors. Code uses the
    /// standard fixed-pitch font, quotes are indented and tables keep plain
    /// borders.
    static func portable(_ text: NSAttributedString) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: text)
        let all = NSRange(location: 0, length: result.length)
        for key in [NSAttributedString.Key.foregroundColor, .backgroundColor, .markdownOrigin] {
            result.removeAttribute(key, range: all)
        }
        result.enumerateAttribute(.font, in: all) { value, range, _ in
            guard let font = value as? NSFont, font.isFixedPitch,
                  let fixed = NSFont.userFixedPitchFont(ofSize: font.pointSize) else { return }
            result.addAttribute(.font, value: fixed, range: range)
        }
        var tables: [ObjectIdentifier: NSTextTable] = [:]
        var rules: [Int] = []
        result.enumerateAttribute(.paragraphStyle, in: all) { value, range, _ in
            guard let style = value as? NSParagraphStyle,
                  let portable = style.mutableCopy() as? NSMutableParagraphStyle else { return }
            portable.lineSpacing = 0
            portable.lineBreakStrategy = []
            var blocks: [NSTextBlock] = []
            for block in style.textBlocks {
                if let cell = block as? NSTextTableBlock {
                    // A long table's parts copy as one table.
                    let part = cell.table as? ConversationTable
                    let whole = part?.first ?? cell.table
                    let table = tables[ObjectIdentifier(whole)] ?? {
                        let table = NSTextTable()
                        table.numberOfColumns = cell.table.numberOfColumns
                        table.layoutAlgorithm = .automaticLayoutAlgorithm
                        table.collapsesBorders = true
                        tables[ObjectIdentifier(whole)] = table
                        return table
                    }()
                    let copy = NSTextTableBlock(table: table, startingRow: (part?.firstRow ?? 0) + cell.startingRow, rowSpan: cell.rowSpan,
                                                startingColumn: cell.startingColumn, columnSpan: cell.columnSpan)
                    copy.setWidth(1, type: .absoluteValueType, for: .border)
                    copy.setBorderColor(.gray)
                    copy.setWidth(4, type: .absoluteValueType, for: .padding)
                    blocks.append(copy)
                } else if block is ConversationQuoteBlock {
                    portable.headIndent += ConversationMarkdown.listIndent
                    portable.firstLineHeadIndent += ConversationMarkdown.listIndent
                } else if block is ConversationRuleBlock {
                    rules.append(range.location)
                }
            }
            portable.textBlocks = blocks
            result.addAttribute(.paragraphStyle, value: portable, range: range)
        }
        // A rule's empty line shows a line of its own.
        for location in rules.reversed() {
            var attributes = result.attributes(at: location, effectiveRange: nil)
            attributes[.font] = ConversationText.font
            result.insert(NSAttributedString(string: "⸻", attributes: attributes), at: location)
        }
        return result
    }
}

extension ConversationMarkdown {
    /// The markdown an agent wrote for a selection of its displayed message.
    /// Whole lines include their list markers, heading marks and quote
    /// marks. Formatting the selection cuts through is closed again, so the
    /// markdown looks like the selection. A selection inside code copies the
    /// code as shown, and one crossing table cells copies whole rows under
    /// the table's header.
    static func markdown(for selection: NSRange, in text: NSAttributedString) -> String? {
        var pieces: [(range: NSRange, origin: MarkdownOrigin)] = []
        text.enumerateAttribute(.markdownOrigin, in: selection) { value, range, _ in
            if let origin = value as? MarkdownOrigin { pieces.append((range, origin)) }
        }
        guard let first = pieces.first, let last = pieces.last else { return nil }
        let shown = text.string as NSString
        if let code = first.origin.wrappers.last(where: \.literal),
           pieces.allSatisfy({ $0.origin.wrappers.contains { $0 === code } }) {
            return shown.substring(with: selection)
        }
        let source = first.origin.source
        var start = offset(of: first, at: first.range.location, in: text, end: false)
        var end = offset(of: last, at: NSMaxRange(last.range), in: text, end: true)
        var prefix = "", suffix = ""
        let oneCell = first.origin.cell.map { cell in
            last.origin.cell.map { $0.row === cell.row && $0.column == cell.column } ?? false
        } ?? false
        if let cell = first.origin.cell, !oneCell {
            start = cell.row.line.location
            if let header = cell.row.header { prefix = header + "\n" }
        } else if first.origin.cell == nil, !hasOrigin(in: lineStart(of: first.range.location, in: shown), first.range.location, text) {
            start = source.line(source.lineNumber(at: start)).location
        }
        let lineEnd = contentsEnd(of: NSMaxRange(last.range) - 1, in: shown)
        if let cell = last.origin.cell, !oneCell {
            end = NSMaxRange(cell.row.line)
        } else if last.origin.cell == nil, !hasOrigin(in: NSMaxRange(last.range), lineEnd, text) {
            end = NSMaxRange(source.line(source.lineNumber(at: max(start, end - 1))))
        }
        for wrapper in first.origin.wrappers where start >= wrapper.content.location { prefix += wrapper.open }
        for wrapper in last.origin.wrappers.reversed() where end <= NSMaxRange(wrapper.content) { suffix += wrapper.close }
        // A selection through the end of the last line takes its line break.
        if NSMaxRange(selection) > lineEnd { suffix += "\n" }
        return prefix + source.text.substring(with: NSRange(location: start, length: max(0, end - start))) + suffix
    }

    /// The source offset of a displayed position inside a piece. Text that
    /// differs from its source, such as an escaped character, copies whole.
    private static func offset(of piece: (range: NSRange, origin: MarkdownOrigin), at position: Int,
                               in text: NSAttributedString, end: Bool) -> Int {
        let origin = piece.origin
        var whole = NSRange()
        _ = text.attribute(.markdownOrigin, at: piece.range.location, longestEffectiveRange: &whole,
                           in: NSRange(location: 0, length: text.length))
        guard origin.exact else { return end ? NSMaxRange(origin.range) : origin.range.location }
        return origin.range.location + position - whole.location
    }

    private static func hasOrigin(in start: Int, _ end: Int, _ text: NSAttributedString) -> Bool {
        guard end > start else { return false }
        var found = false
        text.enumerateAttribute(.markdownOrigin, in: NSRange(location: start, length: end - start)) { value, _, stop in
            if value != nil { found = true; stop.pointee = true }
        }
        return found
    }

    private static func lineStart(of position: Int, in text: NSString) -> Int {
        text.lineRange(for: NSRange(location: position, length: 0)).location
    }

    private static func contentsEnd(of position: Int, in text: NSString) -> Int {
        var end = 0, contentsEnd = 0
        text.getLineStart(nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: position, length: 0))
        return contentsEnd
    }
}
