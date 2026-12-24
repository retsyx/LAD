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
    private typealias Piece = (range: NSRange, origin: MarkdownOrigin)

    /// The markdown an agent wrote for a selection of its displayed message.
    /// Whole lines include their list markers, heading marks and quote
    /// marks. Formatting the selection cuts through is closed again, so the
    /// markdown looks like the selection. A selection inside code copies the
    /// code as shown, and one crossing table cells copies whole rows under
    /// the table's header. Text that wasn't found in the markdown copies as
    /// shown.
    static func markdown(for selection: NSRange, in text: NSAttributedString) -> String? {
        markdown(for: selection, in: text, isPart: false)
    }

    private static func markdown(for selection: NSRange, in text: NSAttributedString, isPart: Bool) -> String? {
        var pieces: [Piece] = []
        text.enumerateAttribute(.markdownOrigin, in: selection) { value, range, _ in
            if let origin = value as? MarkdownOrigin { pieces.append((range, origin)) }
        }
        // Markers alone show nothing of the line they stand for.
        while pieces.last?.origin.isMarker == true { pieces.removeLast() }
        guard let first = pieces.first, let last = pieces.last else { return nil }
        let shown = text.string as NSString
        func isAll(in wrapper: MarkdownWrapper) -> Bool { pieces.allSatisfy { $0.origin.wrappers.contains { $0 === wrapper } } }
        if pieces.allSatisfy({ shown.substring(with: $0.range).allSatisfy(\.isWhitespace) }) { return shown.substring(with: selection) }
        if !isPart, let code = first.origin.wrappers.last(where: \.literal), isAll(in: code) {
            let above = NSRange(location: selection.location, length: first.range.location - selection.location)
            if shown.substring(with: above).allSatisfy(\.isNewline) { return shown.substring(with: selection) }
        }
        let oneCell = first.origin.cell.map { cell in
            last.origin.cell.map { $0.row === cell.row && $0.column == cell.column } ?? false
        } ?? false
        if pieces.contains(where: { $0.origin.places.isEmpty && ($0.origin.cell == nil || oneCell) }) {
            return markdown(forLinesOf: selection, in: text)
        }
        let source = first.origin.source
        // The lines and marks before the selection's text, and the marks after it.
        var before = "", opening = "", closing = ""
        // How far the markdown of the list item the selection starts in is indented.
        var start: Int, marks = "", indent = 0, startsLine = true
        // An image whose description the selection is inside copies as that text.
        var image: MarkdownWrapper?
        if let cell = first.origin.cell, !oneCell {
            start = cell.row.line.location
            if let header = cell.row.header { before = header + "\n" }
        } else {
            start = offset(of: first, at: first.range.location, in: text, end: false)
            let line = source.line(source.lineNumber(at: start))
            marks = source.marks(ofLine: source.lineNumber(at: start))
            startsLine = first.origin.isMarker || first.origin.cell == nil
                && !hasOrigin(in: lineStart(of: first.range.location, in: shown), first.range.location, text)
            if startsLine {
                start = line.location
            } else {
                if first.origin.block != last.origin.block { indent = indentation(of: marks, withMarkers: true) }
                image = first.origin.wrappers.first { $0.isImage && isAll(in: $0) }
            }
            for wrapper in first.origin.wrappers where start >= wrapper.content.location && wrapper !== image {
                if wrapper.open.hasSuffix("\n") { before += wrapper.open } else { opening += wrapper.open }
            }
            if startsLine, !opening.isEmpty {
                // Formatting from an earlier line opens after this line's marks.
                before += marks
                start += marks.utf16.count
            }
        }
        var end: Int
        let lineEnd = contentsEnd(of: NSMaxRange(last.range) - 1, in: shown)
        if let cell = last.origin.cell, !oneCell {
            end = NSMaxRange(cell.row.line)
        } else {
            end = offset(of: last, at: NSMaxRange(last.range), in: text, end: true)
            if last.origin.cell == nil, image == nil, !hasOrigin(in: NSMaxRange(last.range), lineEnd, text) {
                end = endOfLine(from: end, start: start, in: source)
            }
            for wrapper in last.origin.wrappers.reversed() where end <= NSMaxRange(wrapper.content) && wrapper !== image { closing += wrapper.close }
        }
        // An address in `<>` keeps them beside other text.
        for wrapper in first.origin.wrappers + last.origin.wrappers where start <= wrapper.content.location && end >= NSMaxRange(wrapper.content) {
            guard let brackets = wrapper.brackets, !isAll(in: wrapper) else { continue }
            start = min(start, brackets.open.location)
            end = max(end, NSMaxRange(brackets.close))
        }
        // Marks such as `**` format only text they are beside. The same marks
        // shown there would join them, a backslash would show them, and the
        // parser misreads them beside a lone `~`.
        func isSpace(_ offset: Int) -> Bool { UnicodeScalar(source.units[offset])?.properties.isWhitespace ?? false }
        func isShown(_ marks: [Character?], in piece: Piece, at position: Int) -> Bool {
            guard place(of: piece, at: position, in: text, end: false).place?.exact == true,
                  let unit = UnicodeScalar(shown.character(at: position)) else { return false }
            return marks.contains(Character(unit))
        }
        if !opening.isEmpty, first.origin.wrappers.last(where: { $0 !== image })?.delimits == true {
            let selected = start
            while start < end, isSpace(start) { start += 1 }
            before += source.text.substring(with: NSRange(location: selected, length: start - selected))
            let position = first.range.location + start - selected
            let misread: Character? = start + 1 < end && isSpace(start + 1) ? "~" : nil
            if position < NSMaxRange(first.range), isShown([opening.last, misread], in: first, at: position) { opening += "\\" }
        }
        if !closing.isEmpty, last.origin.wrappers.last(where: { $0 !== image })?.delimits == true {
            let selected = end
            while end > start, isSpace(end - 1) { end -= 1 }
            closing += source.text.substring(with: NSRange(location: end, length: selected - end))
            let position = NSMaxRange(last.range) - 1 - (selected - end)
            if position >= last.range.location, end > start + 1 || !opening.hasSuffix("\\"),
               isShown([closing.first, "~", "\\"], in: last, at: position) {
                end -= 1
                closing = "\\" + source.text.substring(with: NSRange(location: end, length: 1)) + closing
            }
        }
        // A selection through the end of the last line takes its line break.
        if NSMaxRange(selection) > lineEnd { closing += "\n" }
        var copy = before + opening + markdown(of: pieces, from: start, to: max(start, end), in: source) + closing
        // Indented code is code by its indentation.
        if first.origin.wrappers.first.map({ $0.literal && $0.open.isEmpty }) == true { return copy }
        if startsLine {
            indent = indentation(of: copy)
        } else if marks.contains(">"), shown.character(at: contentsEnd(of: first.range.location, in: shown) - 1) != UInt16(UInt8(ascii: "\\")) {
            // The quoted line below the first ends it without a backslash.
            copy = copy.replacingOccurrences(of: "^([^\n]*)\\\\\n(?= *>)", with: "$1\n", options: .regularExpression)
        }
        // The line a selection starts inside has no indentation to tell by.
        guard indent >= 4, copy.split(separator: "\n").contains(where: { indentation(of: $0) >= 4 }) else { return copy }
        return outdent(copy, by: indent, except: startsLine ? nil : before.filter { $0 == "\n" }.count)
    }

    /// The source text of a selection, with links that mean the same outside
    /// the rest of the message.
    private static func markdown(of pieces: [Piece], from start: Int, to end: Int, in source: MarkdownSource) -> String {
        let all = NSRange(location: start, length: end - start)
        let text = NSMutableString(string: source.text.substring(with: all))
        var changes: [(range: NSRange, text: String)] = [], seen: Set<ObjectIdentifier> = []
        for wrapper in pieces.lazy.flatMap(\.origin.wrappers) where seen.insert(ObjectIdentifier(wrapper)).inserted {
            if let brackets = wrapper.brackets {
                let inside = [brackets.open, brackets.close].filter { NSIntersectionRange($0, all) == $0 }
                if inside.count == 1 { changes.append((inside[0], "")) }
            } else if let reference = wrapper.reference, NSIntersectionRange(reference, all) == reference {
                changes.append((reference, wrapper.close))
            }
        }
        // The address of a reference may be among the lines selected.
        if changes.isEmpty || text.range(of: "]:").location != NSNotFound { return text as String }
        for change in changes.reversed() {
            text.replaceCharacters(in: NSRange(location: change.range.location - start, length: change.range.length), with: change.text)
        }
        return text as String
    }

    /// The markdown for a selection with text that wasn't found in it, which
    /// copies as shown, by whole displayed lines.
    private static func markdown(forLinesOf selection: NSRange, in text: NSAttributedString) -> String {
        let shown = text.string as NSString
        var copy = "", found: NSRange?, blank = "", line = selection.location
        func addFound() {
            if let found { copy += markdown(for: found, in: text, isPart: true) ?? shown.substring(with: found) }
            copy += blank
            (found, blank) = (nil, "")
        }
        while line < NSMaxRange(selection) {
            let range = NSIntersectionRange(shown.lineRange(for: NSRange(location: line, length: 0)), selection)
            var hasText = false, isFound = true
            text.enumerateAttribute(.markdownOrigin, in: range) { value, _, _ in
                guard let origin = value as? MarkdownOrigin else { return }
                hasText = true
                if origin.places.isEmpty { isFound = false }
            }
            line = NSMaxRange(range)
            if hasText, isFound {
                if found == nil { copy += blank }
                found = found.map { NSUnionRange($0, range) } ?? range
                blank = ""
            } else if hasText {
                addFound()
                copy += shown.substring(with: range)
            } else {
                blank += shown.substring(with: range)
            }
        }
        addFound()
        return copy
    }

    /// The source offset of a displayed position inside a piece. Text that
    /// differs from its source, such as an escaped character, copies whole.
    private static func offset(of piece: Piece, at position: Int, in text: NSAttributedString, end: Bool) -> Int {
        let (found, shown) = place(of: piece, at: position, in: text, end: end)
        guard let place = found else { return 0 }
        guard place.exact else { return end ? NSMaxRange(place.source) : place.source.location }
        return place.source.location + min(max(shown - place.shown.location, 0), place.shown.length)
    }

    /// The place a displayed position inside a piece starts, or ends, and the
    /// position in the piece's run.
    private static func place(of piece: Piece, at position: Int, in text: NSAttributedString, end: Bool) -> (place: MarkdownPlace?, shown: Int) {
        var whole = NSRange()
        _ = text.attribute(.markdownOrigin, at: piece.range.location, longestEffectiveRange: &whole,
                           in: NSRange(location: 0, length: text.length))
        let places = piece.origin.places, shown = piece.origin.start + position - whole.location
        return (end ? places.last { $0.shown.location < shown } : places.first { NSMaxRange($0.shown) > shown }, shown)
    }

    /// The end of the source line of a selection's last text, with the marks
    /// after the text.
    private static func endOfLine(from end: Int, start: Int, in source: MarkdownSource) -> Int {
        let line = source.line(source.lineNumber(at: max(start, end - 1)))
        let rest = source.text.substring(with: NSRange(location: end, length: max(0, NSMaxRange(line) - end)))
        // A backslash breaks the line only before another.
        if rest.hasSuffix("\\") { return NSMaxRange(line) - 1 }
        // The marks that close a heading are marks only in the whole heading.
        if start > line.location, let marks = rest.range(of: "[ \\t]+#+[ \\t]*$", options: .regularExpression) {
            return end + rest[..<marks.lowerBound].utf16.count
        }
        return NSMaxRange(line)
    }

    /// Markdown without the indentation of the list items it is in, which
    /// would make it code. Lines indented less are in fewer of them, and so
    /// are the lines after them.
    private static func outdent(_ markdown: String, by indent: Int, except cut: Int?) -> String {
        var indent = indent
        return markdown.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map { number, line in
            if number == cut { return String(line) }
            let quote = quoteMarks(of: line)
            var rest = line.dropFirst(quote.count), column = 0
            if !MarkdownSource.isBlank(rest) { indent = min(indent, indentation(of: line)) }
            while let blank = rest.first, blank == " " || blank == "\t", column < indent {
                column += blank == "\t" ? 4 - column % 4 : 1
                rest = rest.dropFirst()
            }
            return quote + rest
        }.joined(separator: "\n")
    }

    /// The columns a line's text is indented by, after its quote marks, or
    /// with its list markers.
    private static func indentation(of text: some StringProtocol, withMarkers: Bool = false) -> Int {
        text.dropFirst(quoteMarks(of: text).count).prefix { withMarkers || $0 == " " || $0 == "\t" }
            .reduce(0) { $0 + ($1 == "\t" ? 4 - $0 % 4 : 1) }
    }

    /// The quote marks a line starts with, and the space after the last.
    private static func quoteMarks(of line: some StringProtocol) -> String {
        guard let last = line.prefix(while: { $0 == " " || $0 == "\t" || $0 == ">" }).lastIndex(of: ">") else { return "" }
        let end = line.index(after: last)
        return String(line[..<end]) + (line[end...].first == " " ? " " : "")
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
