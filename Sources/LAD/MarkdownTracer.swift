import Foundation

/// A stretch of a run's displayed text and the markdown that shows it.
struct MarkdownPlace {
    /// In the run's displayed text.
    let shown: NSRange
    let source: NSRange
    /// The displayed text is the markdown, character for character. Otherwise
    /// all of the markdown shows all of the text, as in an escape or an entity.
    let exact: Bool
}

/// Finds the markdown that shows a block's text. The parser's own places are
/// wrong after a bare address, a line that is indented or follows a hard line
/// break, and in other text, and don't tell where in a run an escape is.
///
/// A block's runs are read along its markdown, character by character, and
/// only inline syntax and the marks a line starts with are passed over
/// between them. So text with a place is that markdown's, and nothing else is
/// near it. Text that can't be read this way gets no place.
struct MarkdownTracer {
    private let source: MarkdownSource
    private let lines: Range<Int>
    /// Reading the text once takes a step for each character. Text that isn't
    /// found is looked for on every line after it, so a crafted message could
    /// take hours.
    private var steps: Int
    private var entities: [String: [UInt16]] = [:]
    // The block being read: the next character, where it must end, the
    // quotes it is in, and whether it is a table's cell.
    private var at = 0
    private var limit = 0
    private var quotes = 0
    private var inCell = false

    private var units: [UInt16] { source.units }

    init(source: MarkdownSource, lines: Range<Int>) {
        self.source = source
        self.lines = lines
        let end = lines.isEmpty ? 0 : NSMaxRange(source.line(lines.upperBound - 1))
        steps = 20 * (end - source.line(lines.lowerBound).location) + 10_000
    }

    /// Reads a block on the line the parser gives its text, or else on the
    /// first line it can be read on, from the one after the block before it.
    mutating func find(from next: Int, parsed: Int?, _ read: (inout MarkdownTracer, Int) -> Bool) {
        if let parsed, parsed >= next, parsed < lines.upperBound, read(&self, parsed) { return }
        var line = next
        while line < lines.upperBound, steps > 0 {
            if line != parsed, !MarkdownSource.isBlank(source.lines[line - 1]), read(&self, line) { return }
            steps -= 1
            line += 1
        }
    }

    /// Reads a paragraph, heading or HTML block whose first text is on a
    /// line, and returns the line it ends on.
    mutating func trace(_ runs: inout [MarkdownRun], line: Int, quotes: Int, items: Int, heading: Int?) -> Int? {
        (at, limit, self.quotes, inCell) = (source.line(line).location, NSMaxRange(source.line(lines.upperBound - 1)), quotes, false)
        if let run = runs.first, run.inline.contains(.blockHTML) {
            // The parser doesn't tell which blocks HTML is in.
            self.quotes = .max
            self.quotes = passContainers(items: .max)
            keepIndentation(of: run.text.utf16)
        } else {
            passContainers(items: items)
        }
        if let heading {
            var end = at
            while end < limit, units[end] == Self.hash { end += 1 }
            if end - at == heading, end == limit || Self.isBlank(units[end]) || units[end] == Self.newline {
                at = end
                passBlanks()
            }
        }
        guard read(&runs) else { return nil }
        return source.lineNumber(at: max(at - 1, source.line(line).location))
    }

    /// Reads the cells of a table's row, by column.
    mutating func trace(_ cells: [Int: [MarkdownRun]], line: Int, quotes: Int, items: Int) -> [Int: [MarkdownRun]]? {
        guard line < lines.upperBound else { return nil }
        (at, limit, self.quotes, inCell) = (source.line(line).location, NSMaxRange(source.line(line)), quotes, true)
        passContainers(items: items)
        if at < limit, units[at] == Self.pipe { at += 1 }
        var starts = [at], index = at
        while index < limit {
            if units[index] == Self.backslash { index += 1 } else if units[index] == Self.pipe { starts.append(index + 1) }
            index += 1
        }
        starts.append(limit + 1)
        var traced = cells
        for (column, cell) in cells {
            guard column + 1 < starts.count else { return nil }
            (at, limit) = (starts[column], starts[column + 1] - 1)
            passBlanks()
            var runs = cell
            guard read(&runs) else { return nil }
            traced[column] = runs
        }
        return traced
    }

    // MARK: Runs

    private mutating func read(_ runs: inout [MarkdownRun]) -> Bool {
        var traced = runs
        var previous = MarkdownRun(text: "", inline: [])
        for index in traced.indices {
            passSyntax(after: &previous, before: &traced[index])
            if index > 0 { traced[index - 1] = previous }
            let read = traced[index].isBreak ? passLineBreak() : traced[index].inline.contains(.code) ? readCode(&traced[index])
                : readText(&traced[index])
            guard read, steps > 0 else { return false }
            previous = traced[index]
        }
        if previous.link != nil {
            var next = MarkdownRun(text: "", inline: [])
            passSyntax(after: &previous, before: &next)
            traced[traced.count - 1] = previous
        }
        runs = traced
        return true
    }

    /// Passes the marks that end the last run's styles and start the next's.
    private mutating func passSyntax(after previous: inout MarkdownRun, before next: inout MarkdownRun) {
        func marks(_ run: MarkdownRun, without other: MarkdownRun) -> (stars: Int, tildes: Int) {
            let styles = run.inline.subtracting(other.inline)
            return ((styles.contains(.stronglyEmphasized) ? 2 : 0) + (styles.contains(.emphasized) ? 1 : 0), styles.contains(.strikethrough) ? 2 : 0)
        }
        var closing = marks(previous, without: next), opening = marks(next, without: previous)
        // A link or an image is one run.
        var linkEnds = previous.link != nil && previous.linkStyle != .address, imageEnds = previous.image != nil
        var link = next.link != nil, image = next.image != nil
        while at < limit {
            let unit = units[at], start = at
            if unit == Self.star || unit == Self.underscore, closing.stars + opening.stars > 0 {
                at += 1
                if closing.stars > 0 { closing.stars -= 1 } else { opening.stars -= 1; next.marks += unit == Self.star ? "*" : "_" }
            } else if unit == Self.tilde, closing.tildes + opening.tildes > 0 {
                while at < limit, units[at] == unit, at - start < 2 { at += 1 }
                if closing.tildes > 0 { closing.tildes = 0 } else { opening.tildes = 0; next.marks += at - start == 1 ? "~" : "~~" }
            } else if imageEnds, unit == Self.closeBracket {
                passDestination()
                imageEnds = false
            } else if linkEnds, unit == (previous.linkStyle == .bracketedAddress ? Self.greater : Self.closeBracket) {
                if unit == Self.greater { at += 1 } else if !passDestination() { previous.linkStyle = .reference }
                previous.linkClose = NSRange(location: start, length: at - start)
                linkEnds = false
            } else if link, unit == Self.openBracket || unit == Self.less {
                at += 1
                next.linkStyle = unit == Self.less ? .bracketedAddress : .text
                next.linkOpen = NSRange(location: start, length: 1)
                link = false
            } else if image, unit == Self.exclamation, at + 1 < limit, units[at + 1] == Self.openBracket {
                at += 2
                image = false
            } else {
                break
            }
        }
    }

    /// Reads text, and notes where each stretch of it is.
    private mutating func readText(_ run: inout MarkdownRun) -> Bool {
        let text = Array(run.text.utf16)
        let isAddress = run.link != nil && run.linkStyle == .address
        let raw = isAddress || !run.inline.isDisjoint(with: [.inlineHTML, .blockHTML])
        if run.image != nil, run.text == "\u{FFFC}" {
            // An image without a description, whose brackets are passed.
            guard at < limit, units[at] == Self.closeBracket else { return false }
            run.places = [MarkdownPlace(shown: NSRange(location: 0, length: 1), source: NSRange(location: at, length: 0), exact: false)]
            return true
        }
        let nested = run.image != nil || (run.link != nil && run.linkStyle == .text)
        guard let read = readText(text, raw: raw, code: false, nested: nested) else { return false }
        run.places = read
        return true
    }

    private mutating func readText(_ text: [UInt16], raw: Bool, code: Bool, nested: Bool) -> [MarkdownPlace]? {
        var places: [MarkdownPlace] = []
        // The parser shows a link's text without its styles, as one run. The
        // styled part of it, with its marks, is one place.
        var styled: (start: (shown: Int, source: Int), end: (shown: Int, source: Int))?
        var exact: (shown: Int, source: Int)?, index = 0
        // The code and the images in a link's text.
        var code = code, images = 0
        func endExact(_ at: Int) {
            guard let start = exact else { return }
            places.append(MarkdownPlace(shown: NSRange(location: start.shown, length: index - start.shown),
                                        source: NSRange(location: start.source, length: at - start.source), exact: true))
            exact = nil
        }
        func add(_ shown: Int, _ source: NSRange) {
            endExact(source.location)
            places.append(MarkdownPlace(shown: NSRange(location: index, length: shown), source: source, exact: false))
            index += shown
        }
        while index < text.count {
            guard at < limit, steps > 0 else { return nil }
            steps -= 1
            let wanted = text[index], unit = units[at], start = at
            if unit == Self.backslash, at + 1 < limit, units[at + 1] == wanted,
               raw || code ? inCell && wanted == Self.pipe : Self.isPunctuation(wanted) {
                at += 2
                add(1, NSRange(location: start, length: 2))
            } else if unit == Self.ampersand, !raw, !code, let shown = readEntity(showing: text[index...]) {
                add(shown, NSRange(location: start, length: at - start))
            } else if unit == wanted {
                if exact == nil { exact = (index, at) }
                index += 1
                at += 1
                guard unit == Self.newline else { continue }
                // HTML shows the lines' own indentation.
                endExact(at)
                passLineStart()
                if !code { keepIndentation(of: text[index...]) }
            } else if code, unit == Self.newline, wanted == Self.space {
                at += 1
                passLineStart()
                add(1, NSRange(location: start, length: 1))
            } else {
                endExact(at)
                guard !raw, nested || !code, passMark(inLink: nested) else { return nil }
                if units[start] == Self.backtick, start == 0 || units[start - 1] != Self.backtick { code.toggle() }
                if units[start] == Self.exclamation { images += 1 } else if units[start] == Self.closeBracket { images -= 1 }
                if nested || index > 0 { styled = (styled?.start ?? (index, start), (index, at)) }
            }
        }
        endExact(at)
        if nested, styled != nil {
            while at < limit {
                if units[at] == Self.closeBracket { images -= 1 }
                guard images >= 0, passMark(inLink: true) else { break }
                styled?.end = (index, at)
            }
        }
        guard let styled, styled.end.shown > styled.start.shown else { return places }
        let part = NSRange(location: styled.start.shown, length: styled.end.shown - styled.start.shown)
        let first = places.firstIndex { $0.shown.location >= part.location } ?? places.count
        let last = places.lastIndex { $0.shown.location < NSMaxRange(part) } ?? first
        places.replaceSubrange(first...last, with: [MarkdownPlace(
            shown: part, source: NSRange(location: styled.start.source, length: styled.end.source - styled.start.source), exact: false)])
        return places
    }

    /// Reads inline code and its backticks. Code that starts and ends with a
    /// space shows without them.
    private mutating func readCode(_ run: inout MarkdownRun) -> Bool {
        let text = Array(run.text.utf16), start = at
        while at < limit, units[at] == Self.backtick { at += 1 }
        let ticks = at - start, content = at
        guard ticks > 0 else { return false }
        for space in [0, 1] {
            at = content
            if space == 1 {
                guard at < limit, units[at] == Self.space || units[at] == Self.newline else { return false }
                at += 1
                if units[at - 1] == Self.newline { passLineStart() }
            }
            let first = at
            guard let places = readText(text, raw: false, code: true, nested: false) else { continue }
            let last = at
            if space == 1, at < limit, units[at] == Self.space || units[at] == Self.newline {
                at += 1
                if units[at - 1] == Self.newline { passLineStart() }
            }
            let end = at
            while at < limit, units[at] == Self.backtick { at += 1 }
            guard at - end == ticks else { continue }
            run.places = places
            run.code = (String(utf16CodeUnits: Array(units[start..<first]), count: first - start),
                        String(utf16CodeUnits: Array(units[last..<at]), count: at - last))
            return true
        }
        return false
    }

    // MARK: Syntax

    /// Passes one mark that isn't shown.
    private mutating func passMark(inLink: Bool) -> Bool {
        steps -= 1
        switch units[at] {
        case Self.star, Self.underscore, Self.tilde, Self.backtick, Self.openBracket: at += 1
        case Self.exclamation where at + 1 < limit && units[at + 1] == Self.openBracket: at += 2
        case Self.less where inLink, Self.greater where inLink: at += 1
        case Self.closeBracket: passDestination()
        // The parser joins the lines of a link's text.
        case Self.space, Self.tab, Self.backslash, Self.newline:
            guard inLink else { return false }
            let start = at
            // Code that starts and ends with a space shows without them.
            if units[at] == Self.space, units[at - 1] == Self.backtick || at + 1 < limit && units[at + 1] == Self.backtick {
                at += 1
                return true
            }
            guard passLineBreak() else { at = start; return false }
        default: return false
        }
        return true
    }

    private mutating func passLineBreak() -> Bool {
        passBlanks()
        while at < limit, units[at] != Self.newline, units[at] != Self.backslash {
            guard passMark(inLink: false) else { return false }
            passBlanks()
        }
        if at < limit, units[at] == Self.backslash { at += 1 }
        guard at < limit, units[at] == Self.newline else { return false }
        at += 1
        passLineStart()
        return true
    }

    /// Passes the bracket that ends a link's text, and its address or label.
    /// Returns whether the address is there.
    @discardableResult
    private mutating func passDestination() -> Bool {
        at += 1
        guard at < limit else { return false }
        let start = at
        var end = at + 1
        func passSpace() { while end < limit, Self.isBlank(units[end]) || units[end] == Self.newline { end += 1 } }
        func pass(to last: UInt16) -> Bool {
            while end < limit, units[end] != last { end += units[end] == Self.backslash ? 2 : 1 }
            end += 1
            return end <= limit
        }
        defer { steps -= end - start }
        if units[at] == Self.openBracket {
            if pass(to: Self.closeBracket) { at = end }
            return false
        }
        guard units[at] == Self.openParenthesis else { return false }
        passSpace()
        if end < limit, units[end] == Self.less {
            guard pass(to: Self.greater) else { return false }
        } else {
            var depth = 0
            while end < limit, !Self.isBlank(units[end]), units[end] != Self.newline {
                if units[end] == Self.openParenthesis { depth += 1 }
                if units[end] == Self.closeParenthesis {
                    if depth == 0 { break }
                    depth -= 1
                }
                end += units[end] == Self.backslash ? 2 : 1
            }
        }
        passSpace()
        if end < limit, let last = Self.titleEnds[units[end]] {
            end += 1
            guard pass(to: last) else { return false }
            passSpace()
        }
        guard end < limit, units[end] == Self.closeParenthesis else { return false }
        at = end + 1
        return true
    }

    /// Passes an entity that shows as the start of the text, and returns how
    /// much of the text it shows.
    private mutating func readEntity(showing text: ArraySlice<UInt16>) -> Int? {
        var end = at + 1
        while end < limit, end - at < 40, units[end] == Self.hash || Self.isAlphanumeric(units[end]) { end += 1 }
        guard end < limit, units[end] == Self.semicolon else { return nil }
        let written = String(utf16CodeUnits: Array(units[at...end]), count: end + 1 - at)
        // An unknown name shows as written, and only `&` itself shows as one.
        guard text.first != Self.ampersand || ["&amp;", "&AMP;", "&#38;", "&#x26;", "&#X26;"].contains(written) else { return nil }
        let shown = entities[written] ?? {
            let parsed = try? AttributedString(markdown: written, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
            return Array(String((parsed ?? "").characters).utf16)
        }()
        entities[written] = shown
        guard !shown.isEmpty, text.starts(with: shown) else { return nil }
        at = end + 1
        return shown.count
    }

    /// Passes the quote marks and list markers before a line's text, and
    /// returns how many quote marks.
    @discardableResult
    private mutating func passContainers(items: Int) -> Int {
        passBlanks()
        var quotes = quotes, items = items
        let most = quotes
        while at < limit {
            if units[at] == Self.greater, quotes > 0 {
                at += 1
                quotes -= 1
            } else {
                var end = at
                while end < limit, (0x30...0x39).contains(units[end]) { end += 1 }
                guard items > 0, end < limit, (end == at ? Self.bullets : Self.delimiters).contains(units[end]),
                      end + 1 == limit || Self.isBlank(units[end + 1]) || units[end + 1] == Self.newline else { break }
                at = end + 1
                items -= 1
            }
            passBlanks()
        }
        return most - quotes
    }

    /// Passes the indentation and quote marks before a later line of a block.
    private mutating func passLineStart() { passContainers(items: 0) }

    /// Returns to the indentation that the text itself starts with.
    private mutating func keepIndentation(of text: some Sequence<UInt16>) {
        for unit in text {
            guard Self.isBlank(unit), at > 0, Self.isBlank(units[at - 1]) else { return }
            at -= 1
        }
    }

    private mutating func passBlanks() { while at < limit, Self.isBlank(units[at]) { at += 1 } }

    private static let newline = UInt16(0x0A), tab = UInt16(0x09), space = UInt16(0x20)
    private static let star = UInt16(UInt8(ascii: "*")), underscore = UInt16(UInt8(ascii: "_")), tilde = UInt16(UInt8(ascii: "~"))
    private static let backtick = UInt16(UInt8(ascii: "`")), backslash = UInt16(UInt8(ascii: "\\")), pipe = UInt16(UInt8(ascii: "|"))
    private static let ampersand = UInt16(UInt8(ascii: "&")), semicolon = UInt16(UInt8(ascii: ";")), hash = UInt16(UInt8(ascii: "#"))
    private static let openBracket = UInt16(UInt8(ascii: "[")), closeBracket = UInt16(UInt8(ascii: "]")), exclamation = UInt16(UInt8(ascii: "!"))
    private static let openParenthesis = UInt16(UInt8(ascii: "(")), closeParenthesis = UInt16(UInt8(ascii: ")"))
    private static let less = UInt16(UInt8(ascii: "<")), greater = UInt16(UInt8(ascii: ">"))
    private static let bullets = Set("-+*".utf16), delimiters = Set(".)".utf16)
    private static let titleEnds = Dictionary(uniqueKeysWithValues: zip("\"'(".utf16, "\"')".utf16))

    private static func isBlank(_ unit: UInt16) -> Bool { unit == space || unit == tab }

    private static func isAlphanumeric(_ unit: UInt16) -> Bool {
        (0x30...0x39).contains(unit) || (0x41...0x5A).contains(unit) || (0x61...0x7A).contains(unit)
    }

    private static func isPunctuation(_ unit: UInt16) -> Bool { (0x21...0x7E).contains(unit) && !isAlphanumeric(unit) }
}
