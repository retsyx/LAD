import AppKit
import SwiftUI
import XCTest
@testable import LAD

/// LAD's Markdown text surfaces drawn as they ship, a conversation message and
/// a Library document's pane, and the titles below a message's text, checked
/// by their pixels.
@MainActor
final class TextSurfaceRenderTests: XCTestCase {
    /// Every Markdown feature LAD formats.
    static let markdownFeatures = """
    # Heading one

    ## Heading two

    ### Heading three

    #### Heading four

    ##### Heading five

    ###### Heading six

    A paragraph with **bold**, *emphasis*, ***both***, ~~struck~~, `inline code`, a [link](https://example.com) and an image ![a bracket](bracket.png). A long inline code span `~/projects/Enclosure/exports/with/a/very/long/path/that/wraps/onto/the/next/line.step` wraps.
    Lines of a paragraph
    join together.

    - Item one
    - Item two with `code` and **bold**
      - Nested item
        - Deeper item with text long enough to wrap onto a second line, to check the hanging indent of nested items.
    - Item three

      A second paragraph in item three.

      ```
      code in a list item
      ```

    1. First
    2. Second
       1. Nested ordered
    3. Third, with text long enough to wrap onto a second line, to check the hanging indent of ordered items.

    > A quote with `code` and **bold**, long enough to wrap onto a second line in a narrow pane.
    >
    > > A nested quote.
    >
    > - A list in a quote
    >
    > ```
    > code in a quote
    > ```
    >
    > | Quoted | Table |
    > |:--|--:|
    > | Lid | 32 g |

    ```python
    result = (cq.Workplane("XY").box(10, 20, 3)
              .faces(">Z").hole(2))  # a comment wider than a narrow pane, so it wraps
    ```

    | Part | Material | Mass | Notes |
    |:--|:--|--:|:--|
    | Lid | PETG | 32 g | Printed upside down with `0.2 mm` layers and a note long enough to wrap |
    | Base | PETG | 61 g | |

    | Row | Fastener | Seat |
    |--:|:--|:--|
    \((1...24).map { "| \($0) | M3 × \($0 + 4) screw | Heat-set insert \($0)\($0 == 12 ? ", with a note long enough to wrap in a narrow pane" : "") |" }.joined(separator: "\n"))

    ---

    - A list item with a table:

      | A | B |
      |---|---|
      | 1 | 2 |

    - [ ] A task
    - [x] A done task

    Final paragraph.
    """

    // MARK: Text backgrounds

    /// Text whose backgrounds can be told apart from everything else: clear
    /// letters, and blank runs to highlight on two lines.
    private static let sentinel: (text: NSAttributedString, background: NSRange, found: NSRange) = {
        let string = "Find      this\nand      that"
        let text = NSMutableAttributedString(string: string, attributes: [.font: ConversationText.font, .foregroundColor: NSColor.clear])
        let background = NSRange(location: 4, length: 6)
        text.addAttribute(.backgroundColor, value: NSColor.red, range: background)
        return (text, background, NSRange(location: 18, length: 6))
    }()

    /// Inline code and found text show exactly where they are laid out.
    func testConversationTextBackgroundsDrawUnderTheirText() throws {
        let sentinel = Self.sentinel
        let (window, view) = try message(sentinel.text, width: 300, highlights: [sentinel.found], current: sentinel.found)
        defer { window.close() }
        try assertBackgrounds(of: view, in: window, [(sentinel.background, .red), (sentinel.found, NSColor(Palette.accent))])
    }

    /// Inline code and found text show exactly where they are laid out, past
    /// the margin around the document.
    func testLibraryDocumentTextBackgroundsDrawUnderTheirText() throws {
        let sentinel = Self.sentinel
        let (window, view) = reader(sentinel.text, size: NSSize(width: 300, height: 160))
        defer { window.close() }
        XCTAssertNotEqual(view.textContainerOrigin, .zero, "The pane keeps a margin around the document.")
        view.highlight([sentinel.found], current: sentinel.found)
        try assertBackgrounds(of: view, in: window, [(sentinel.background, .red), (sentinel.found, NSColor(Palette.accent))])
    }

    /// Selected and found text shows across its own letters and no others
    /// where text runs from right to left, also when it mixes directions, so
    /// that text in one piece shows in several stretches of a line.
    func testHighlightsCoverTheirTextInEitherDirection() throws {
        // At 110 points, lines of this end in a word, a digit and a letter that
        // run left to right, each before a space that hangs.
        let hanging = "הזזנו את Hinge לדלת הציר ב־ 5 מילימטר أيضا عليكم x السلام עליכם"
        // The stretches are counted on each line by hand.
        let cases: [(text: String, part: String, width: CGFloat, stretches: [Int])] = [
            ("הציר החדש מוכן", "החדש", 300, [1]),
            ("הציר החדש מוכן", "הציר החדש מוכן", 300, [1]),
            ("السلام عليكم ورحمة", "عليكم", 300, [1]),
            ("بَيْتٌ كَبِيرٌ جَدِيدٌ", "كَبِيرٌ", 300, [1]),
            ("Hinge ציר לדלת 25 mm wide", "nge צי", 300, [2]),
            ("Hinge ציר לדלת 25 mm wide", "25 mm", 300, [2]),
            ("Hinge ציר לדלת 25 mm wide", "inge", 300, [1]),
            ("הציר abc 123 לדלת", "123 לד", 300, [2]),
            ("הציר abc 123 לדלת", "abc 12", 300, [1]),
            ("The new lid is הציר החדש שהוספנו לדלת and more", "lid is הציר החדש שהוספנו לדלת and", 130, [1, 1, 1]),
            ("The הציר החדש is now outside לדלת too", "החדש is now outside לד", 130, [2, 2]),
            (hanging, hanging, 110, [1, 1, 1, 1]),
            (hanging, "את H", 110, [2, 0, 0, 0]),
            (hanging, " לדלת הציר ב־ 5", 110, [0, 1, 0, 0])
        ]
        for alignment in [NSTextAlignment.natural, .right] {
            // On the right, a space that ends a line has a place of its own.
            for (string, part, width, stretches) in cases where alignment == .natural || !part.hasPrefix(" ") {
                let range = (string as NSString).range(of: part), all = NSRange(location: 0, length: (string as NSString).length)
                /// The text with letters only where told.
                func text(_ shown: [NSRange]) -> NSAttributedString {
                    let style = NSMutableParagraphStyle()
                    style.alignment = alignment
                    let text = NSMutableAttributedString(string: string, attributes: [
                        .font: ConversationText.font, .foregroundColor: NSColor.clear, .paragraphStyle: style
                    ])
                    for range in shown { text.addAttribute(.foregroundColor, value: NSColor.white, range: range) }
                    return text
                }
                let before = NSRange(location: 0, length: range.location)
                let after = NSRange(location: NSMaxRange(range), length: all.length - NSMaxRange(range))
                for library in [false, true] {
                    func surface(_ text: NSAttributedString, found: [NSRange] = []) throws -> (window: NSWindow, view: NSTextView) {
                        guard library else { return try message(text, width: width, highlights: found, current: found.first) }
                        let (window, view) = reader(text, size: NSSize(width: width + 40, height: 160))
                        view.highlight(found, current: found.first)
                        return (window, view)
                    }
                    let clear = try surface(text([])), own = try surface(text([range])), others = try surface(text([before, after]))
                    let found = try surface(text([]), found: [range]), selected = try surface(text([]))
                    defer { for surface in [clear, own, others, found, selected] { surface.window.close() } }
                    selected.view.setSelectedRange(range)
                    let manager = try XCTUnwrap(clear.view.layoutManager), backdrop = try XCTUnwrap(clear.window.contentView)
                    var lines: [NSRect] = []
                    manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) { line, _, _, _, _ in
                        lines.append(clear.view.convert(line.offsetBy(dx: 0, dy: clear.view.textContainerOrigin.y), to: backdrop))
                    }
                    for scale: CGFloat in [1, 2] {
                        let blank = try render(backdrop, scale: scale)
                        /// The columns something shows in on each line.
                        func columns(_ window: NSWindow, by tolerance: Int, inset: CGFloat = 0) throws -> [Set<Int>] {
                            let points = try render(try XCTUnwrap(window.contentView), scale: scale).points(differingFrom: blank, by: tolerance)
                            return lines.map { line in
                                let rows = blank.pixels(of: line.insetBy(dx: 0, dy: inset), in: backdrop)
                                return Set(points.filter { rows.minY < $0.y && $0.y < rows.maxY }.map { Int($0.x) })
                            }
                        }
                        // Tails of letters can reach into the line below.
                        let own = try columns(own.window, by: 60, inset: 3), others = try columns(others.window, by: 60, inset: 3)
                        for (kind, window) in [("found", found.window), ("selected", selected.window)] {
                            let name = "\(kind) “\(part)” in “\(string)”, \(library ? "library" : "conversation") at \(scale)x, alignment \(alignment.rawValue)"
                            let shown = try columns(window, by: 4)
                            XCTAssertEqual(shown.map { columns in columns.filter { !columns.contains($0 - 1) }.count }, stretches, name)
                            for line in lines.indices {
                                // Letters reach a little past their own width.
                                let near = Int(1.5 * scale)
                                let missed = own[line].filter { column in !shown[line].contains { abs($0 - column) <= near } }
                                XCTAssertTrue(missed.isEmpty, "\(name): letters without a highlight at \(missed.sorted())")
                                let wrong = others[line].filter { column in (column - near...column + near).allSatisfy(shown[line].contains) }
                                XCTAssertTrue(wrong.isEmpty, "\(name): other letters highlighted at \(wrong.sorted())")
                            }
                        }
                    }
                }
            }
        }
    }

    /// Text nested or tabulated past what a pane has room for still shows, at
    /// the narrowest pane.
    func testDeeplyNestedAndWideTextShows() throws {
        func row(_ cell: String) -> String { "|" + String(repeating: "\(cell)|", count: 60) }
        for (name, markdown) in [("quotes", String(repeating: ">", count: 60) + " found"),
                                 ("quotes in lists", String(repeating: "> - ", count: 3) + String(repeating: ">", count: 60) + " found"),
                                 ("columns", [row("a"), row("-"), row("found")].joined(separator: "\n"))] {
            let text = ConversationMarkdown.format(markdown)
            let found = NSRange(location: (text.string as NSString).range(of: "found", options: .backwards).location, length: 5)
            let (window, view) = try message(text, width: 300, highlights: [found], current: found)
            defer { window.close() }
            let backdrop = try XCTUnwrap(window.contentView)
            let rects = try highlights(of: found, in: view, on: backdrop)
            XCTAssertFalse(rects.isEmpty, name)
            for scale: CGFloat in [1, 2] {
                let image = try render(backdrop, scale: scale)
                let shown = image.points(showing: NSColor(Palette.accent))
                for rect in rects {
                    XCTAssertTrue(backdrop.bounds.contains(rect) && rect.width > 6, "\(name) at \(rect)")
                    // The rest is letters.
                    let pixels = image.pixels(of: rect, in: backdrop)
                    XCTAssertGreaterThan(shown.filter(pixels.contains).count, Int(0.4 * pixels.width * pixels.height),
                                         "\(name) at \(rect), \(scale)x")
                }
            }
        }
    }

    /// Each range shows its color at the middle of each of its lines, and
    /// its color shows nowhere else.
    private func assertBackgrounds(of view: ConversationTextView, in window: NSWindow, _ ranges: [(NSRange, NSColor)],
                                   file: StaticString = #filePath, line: UInt = #line) throws {
        let backdrop = try XCTUnwrap(window.contentView)
        let image = try render(backdrop)
        for (range, color) in ranges {
            let expected = try highlights(of: range, in: view, on: backdrop).map { image.pixels(of: $0, in: backdrop) }
            XCTAssertFalse(expected.isEmpty, file: file, line: line)
            for rect in expected {
                XCTAssertTrue(image.shows(color, x: Int(rect.midX), y: Int(rect.midY)), "\(range) shows at \(rect).", file: file, line: line)
            }
            let stray = image.points(showing: color).filter { point in !expected.contains { $0.insetBy(dx: -1, dy: -1).contains(point) } }
            XCTAssertTrue(stray.isEmpty, "\(range) also shows at \(stray.prefix(3)).", file: file, line: line)
        }
    }

    /// A conversation message shows its tables' borders whole, wherever its
    /// tables are and however wide.
    func testConversationTablesShowTheirBordersWhole() throws {
        let alone = "| A | B |\n|---|---|\n| 1 | 2 |"
        let among = """
        \(alone)

        A table as wide as the message, with text after it:

        | Part | Notes |
        |---|---|
        | Lid | A note long enough to wrap in the message, so that its table is as wide as the message |

        After.

        | Last | Table |
        |---|---|
        | 3 | 4 |
        """
        for markdown in [alone, among] {
            let text = NSMutableAttributedString(attributedString: ConversationMarkdown.format(markdown))
            let all = NSRange(location: 0, length: text.length)
            text.addAttribute(.foregroundColor, value: NSColor.clear, range: all)
            var tables: [[(cell: NSTextTableBlock, characters: NSRange)]] = []
            text.enumerateAttribute(.paragraphStyle, in: all) { value, range, _ in
                guard let cell = (value as? NSParagraphStyle)?.textBlocks.last as? NSTextTableBlock else { return }
                cell.setBorderColor(.red)
                cell.backgroundColor = nil
                if cell.startingRow == 0, cell.startingColumn == 0 { tables.append([]) }
                tables[tables.count - 1].append((cell, range))
            }
            let (window, view) = try message(text, width: 300)
            defer { window.close() }
            let backdrop = try XCTUnwrap(window.contentView)
            let manager = try XCTUnwrap(view.layoutManager)
            let origin = view.textContainerOrigin
            for scale: CGFloat in [1, 2] {
                let image = try render(backdrop, scale: scale)
                /// Whether a border a point wide, centered on an edge, shows across
                /// its whole width at a place along the edge: on every pixel whose
                /// center it covers, since at 1x it can lie across two pixels.
                func showsBorder(across edge: CGFloat, at along: CGFloat, vertical: Bool) -> Bool {
                    let band = vertical ? NSRect(x: edge - 0.5, y: along, width: 1, height: 0) : NSRect(x: along, y: edge - 0.5, width: 0, height: 1)
                    let pixels = image.pixels(of: view.convert(band, to: backdrop), in: backdrop)
                    let (low, high, limit) = vertical ? (pixels.minX, pixels.maxX, image.pixelsWide) : (pixels.minY, pixels.maxY, image.pixelsHigh)
                    let across = Int((low - 0.5).rounded(.up))..<Int((high - 0.5).rounded(.up))
                    guard low >= 0, high <= CGFloat(limit), !across.isEmpty else { return false }
                    let line = Int(vertical ? pixels.minY : pixels.minX)
                    return across.allSatisfy { image.shows(.red, x: vertical ? $0 : line, y: vertical ? line : $0) }
                }
                for (index, table) in tables.enumerated() {
                    let frame = table.map {
                        manager.boundsRect(for: $0.cell, glyphRange: manager.glyphRange(forCharacterRange: $0.characters, actualCharacterRange: nil))
                    }.reduce(NSRect.null) { $0.union($1) }.offsetBy(dx: origin.x, dy: origin.y)
                    let name = "Table \(index) of \(tables.count) at \(Int(scale))x"
                    XCTAssertTrue(showsBorder(across: frame.minX, at: frame.midY, vertical: true), "\(name) shows its left border.")
                    XCTAssertTrue(showsBorder(across: frame.maxX, at: frame.midY, vertical: true), "\(name) shows its right border.")
                    XCTAssertTrue(showsBorder(across: frame.minY, at: frame.midX, vertical: false), "\(name) shows its top border.")
                    XCTAssertTrue(showsBorder(across: frame.maxY, at: frame.midX, vertical: false), "\(name) shows its bottom border.")
                }
            }
        }
    }

    /// A paragraph directly above a table shows right above it, and a blank
    /// line below the paragraph before it, as the agent wrote them.
    func testAParagraphDirectlyAboveATableKeepsItsPlace() throws {
        let text = NSMutableAttributedString(attributedString: ConversationMarkdown.format("First\n\nSecond\n| A | B |\n|---|---|\n| 1 | 2 |"))
        let all = NSRange(location: 0, length: text.length)
        text.addAttribute(.foregroundColor, value: NSColor.clear, range: all)
        for (word, color) in [("First", NSColor.blue), ("Second", .red)] {
            text.addAttribute(.backgroundColor, value: color, range: (text.string as NSString).range(of: word))
        }
        text.enumerateAttribute(.paragraphStyle, in: all) { value, _, _ in
            guard let cell = (value as? NSParagraphStyle)?.textBlocks.last as? NSTextTableBlock else { return }
            cell.backgroundColor = cell.startingRow == 0 ? .green : nil
        }
        let (window, _) = try message(text, width: 300)
        defer { window.close() }
        let backdrop = try XCTUnwrap(window.contentView)
        for scale: CGFloat in [1, 2] {
            let image = try render(backdrop, scale: scale)
            func rows(_ color: NSColor) throws -> ClosedRange<CGFloat> {
                let rows = image.points(showing: color).map(\.y)
                return try XCTUnwrap(rows.min()) / scale...XCTUnwrap(rows.max()) / scale
            }
            let first = try rows(.blue), second = try rows(.red), header = try rows(.green)
            let line = first.upperBound - first.lowerBound
            XCTAssertGreaterThan(second.lowerBound - first.upperBound, line, "A blank line parts the paragraphs at \(Int(scale))x.")
            XCTAssertGreaterThan(header.lowerBound, second.upperBound, "The table is below its paragraph at \(Int(scale))x.")
            XCTAssertLessThan(header.lowerBound - second.upperBound, line, "No blank line parts the table from its paragraph at \(Int(scale))x.")
        }
    }

    // MARK: Found text in titles

    /// A title whose found text can be told apart from everything else:
    /// blank runs to highlight, between words.
    private static let foundTitle: (text: String, current: NSRange, other: NSRange) =
        ("Find      this      here", NSRange(location: 4, length: 6), NSRange(location: 14, length: 6))
    /// The font of demonstration titles and document names in a response.
    private static let titleFont = NSFont.systemFont(ofSize: 12, weight: .medium)

    private static func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: titleFont]).width }

    /// Found text shows where it is in a response's demonstration titles and
    /// document names, the current match and another each in its color, and
    /// nowhere else.
    func testFoundTextShowsInDemonstrationTitlesAndDocumentNames() throws {
        let title = Self.foundTitle
        let found = ConversationSearchHighlights(ranges: [title.current, title.other], current: title.current)
        let fixture = try TitleFixture(titles: ["Plain title", title.text])
        defer { fixture.cleanUp() }
        // A demonstration's title starts past the control's inset, its
        // buttons and their spacing; a document's past its inset and icon.
        try assertFound(in: ProjectDemonstrationResponseControls(state: fixture.state, messageID: fixture.responseID,
                                                                 demonstrations: [fixture.demonstrations[1]], titleHighlights: [0: found]),
                        titleX: 5 + 42 + 10, rowY: 0, rowHeight: 32, "A demonstration's title")
        try assertFound(in: ProjectDemonstrationResponseControls(state: fixture.state, messageID: fixture.responseID,
                                                                 demonstrations: fixture.demonstrations, titleHighlights: [1: found]),
                        titleX: 5 + 42 + 8, rowY: 34, rowHeight: 30, "The second of two demonstrations' titles")
        try assertFound(in: ProjectLibraryResponseDocuments(library: fixture.state.library, ids: fixture.documentIDs,
                                                            nameHighlights: [fixture.documentIDs[1]: found], onReveal: { _ in }),
                        titleX: 10 + 16 + 8, rowY: 34, rowHeight: 30, "The second of two documents' names")
    }

    /// The found title shows its current match and its other match in their
    /// colors, across the blank runs they cover in a row and nowhere else.
    private func assertFound(in view: some View, titleX: CGFloat, rowY: CGFloat, rowHeight: CGFloat, _ what: String,
                             file: StaticString = #filePath, line: UInt = #line) throws {
        let title = Self.foundTitle
        let host = NSHostingView(rootView: view.frame(width: 360).environment(\.colorScheme, .dark))
        let window = Self.window(size: host.fittingSize, showing: host)
        defer { window.close() }
        let backdrop = try XCTUnwrap(window.contentView)
        for scale: CGFloat in [1, 2] {
            let image = try render(backdrop, scale: scale)
            let name = "\(what) at \(Int(scale))x"
            let middle = Int((rowY + rowHeight / 2) * scale)
            let accent = try XCTUnwrap(image.components(of: NSColor(Palette.accent)))
            let row = image.color(x: Int((titleX - 3) * scale), y: middle)
            // Another match is the accent color at 30% over its row.
            let dimmed = (red: row.red + (accent.red - row.red) * 3 / 10, green: row.green + (accent.green - row.green) * 3 / 10,
                          blue: row.blue + (accent.blue - row.blue) * 3 / 10)
            for (range, color, kind) in [(title.current, accent, "current match"), (title.other, dimmed, "other match")] {
                let span = span(range, from: titleX)
                func shows(x: Int, y: Int) -> Bool {
                    let shown = image.color(x: x, y: y)
                    return abs(shown.red - color.red) <= 4 && abs(shown.green - color.green) <= 4 && abs(shown.blue - color.blue) <= 4
                }
                XCTAssertTrue(shows(x: Int((span.lowerBound + span.upperBound) / 2 * scale), y: middle),
                              "\(name) shows its \(kind).", file: file, line: line)
                // Pixels by their centers, in points. A pixel the current
                // match covers in part can show the other match's color.
                let edges = self.span(title.current, from: titleX)
                var columns: Set<Int> = [], stray: [CGPoint] = []
                for y in 0..<image.pixelsHigh {
                    for x in 0..<image.pixelsWide where shows(x: x, y: y) {
                        let point = CGPoint(x: (CGFloat(x) + 0.5) / scale, y: (CGFloat(y) + 0.5) / scale)
                        if point.x > span.lowerBound - 1.5, point.x < span.upperBound + 1.5, point.y > rowY, point.y < rowY + rowHeight {
                            columns.insert(x)
                        } else if range == title.current || point.x < edges.lowerBound - 1.5 || point.x > edges.upperBound + 1.5 {
                            stray.append(point)
                        }
                    }
                }
                XCTAssertTrue(stray.isEmpty, "\(name) shows its \(kind) elsewhere too, at \(stray.prefix(3)).", file: file, line: line)
                // A pixel at either end can be covered only in part.
                XCTAssertGreaterThan(CGFloat(columns.count) / scale, span.upperBound - span.lowerBound - 1 - 1 / scale,
                                     "\(name) shows its \(kind) across the text found.", file: file, line: line)
            }
        }
    }

    /// Where a range of the found title is across its row, in points, for
    /// a title starting at `titleX`.
    private func span(_ range: NSRange, from titleX: CGFloat) -> ClosedRange<CGFloat> {
        let text = Self.foundTitle.text as NSString
        return (titleX + Self.width(text.substring(to: range.location)))...(titleX + Self.width(text.substring(to: NSMaxRange(range))))
    }

    /// The current match shows whole in its title however little room the
    /// title has, wherever in the title it is, and within that room.
    func testTheCurrentMatchShowsHoweverLittleRoomItsTitleHas() throws {
        // Blank runs to find, near the start, in the middle and at the end:
        // of blank Braille patterns, since truncation leaves out spaces
        // beside its ellipsis.
        let blank = String(repeating: "\u{2800}", count: 4)
        let title = "The\(blank)of the lid, the hinge pin and its gas strut bracket, the\(blank)that holds it shut, each fastener and the frame beside the\(blank)hasp"
        var ranges: [NSRange] = [], from = 0
        while case let range = (title as NSString).range(of: blank, range: NSRange(location: from, length: (title as NSString).length - from)),
              range.location != NSNotFound {
            ranges.append(range)
            from = NSMaxRange(range)
        }
        XCTAssertEqual(ranges.count, 3)
        let room: CGFloat = 640, found = Self.width(blank)
        let host = NSHostingView(rootView: AnyView(EmptyView()))
        let window = Self.window(size: NSSize(width: room, height: 24), showing: host)
        defer { window.close() }
        let backdrop = try XCTUnwrap(window.contentView)
        for mode in [Text.TruncationMode.tail, .middle] {
            for (place, range) in ranges.enumerated() {
                // From the least room the match fits in between two ellipses.
                for width in stride(from: (found + 2 * Self.width("…") + 2).rounded(.up), through: 600, by: 17) {
                    host.rootView = AnyView(ConversationSearchTitle(title, highlights: ConversationSearchHighlights(ranges: ranges, current: range))
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
                        .lineLimit(1).truncationMode(mode)
                        .frame(width: width, height: 24, alignment: .leading)
                        .frame(width: room, alignment: .leading))
                    for scale: CGFloat in [1, 2] {
                        let shown = try render(backdrop, scale: scale).points(showing: NSColor(Palette.accent)).map { $0.x / scale }
                        let name = "Match \(place) in \(width) points, truncating the \(mode) at \(Int(scale))x"
                        guard let low = shown.min(), let high = shown.max() else { XCTFail("\(name) does not show."); continue }
                        // Short of the match's width by less than one of its four patterns.
                        XCTAssertGreaterThan(high - low + 1 / scale, found * 0.8, "\(name) shows only in part.")
                        XCTAssertLessThan(high - low, found + 1.5, "\(name) is not the only current match.")
                        XCTAssertLessThan(high, width + 0.5, "\(name) shows outside the title's room.")
                    }
                }
            }
        }
    }

    /// A title without found text draws as plain text does, and found text
    /// changes nothing around it.
    func testATitleDrawsAsPlainTextAroundWhatIsFound() throws {
        let title = "The latch of the lid, the hinge pin and its gas strut bracket"
        let range = (title as NSString).range(of: "latch")
        let host = NSHostingView(rootView: AnyView(EmptyView()))
        let window = Self.window(size: NSSize(width: 480, height: 24), showing: host)
        defer { window.close() }
        let backdrop = try XCTUnwrap(window.contentView)
        func image(_ text: some View, mode: Text.TruncationMode, width: CGFloat, scale: CGFloat) throws -> NSBitmapImageRep {
            host.rootView = AnyView(text.font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
                .lineLimit(1).truncationMode(mode)
                .frame(width: width, height: 24, alignment: .leading).frame(width: 480, alignment: .leading))
            return try render(backdrop, scale: scale)
        }
        for mode in [Text.TruncationMode.tail, .middle] {
            for width: CGFloat in [90, 230, 480] {
                for scale: CGFloat in [1, 2] {
                    let plain = try image(Text(title), mode: mode, width: width, scale: scale)
                    let name = "in \(width) points, truncating the \(mode) at \(Int(scale))x"
                    XCTAssertTrue(try image(ConversationSearchTitle(title), mode: mode, width: width, scale: scale).points(differingFrom: plain).isEmpty,
                                  "A title without found text differs from plain text \(name).")
                    // Another match than the current one leaves the title truncated as it was.
                    let found = try image(ConversationSearchTitle(title, highlights: ConversationSearchHighlights(ranges: [range])),
                                          mode: mode, width: width, scale: scale)
                    let low = Self.width((title as NSString).substring(to: range.location)) - 1.5
                    let high = Self.width((title as NSString).substring(to: NSMaxRange(range))) + 1.5
                    let changed = found.points(differingFrom: plain).map { $0.x / scale }
                    XCTAssertFalse(changed.isEmpty, "Found text shows \(name).")
                    XCTAssertTrue(changed.allSatisfy { $0 > low && $0 < high }, "Found text changes the title around it \(name).")
                }
            }
        }
    }

    /// A design showing demonstrations of its displayed version, and library
    /// documents, each with a title given.
    @MainActor
    private final class TitleFixture {
        let directory: URL
        let preferences = TestPreferences()
        let state: AppState
        let responseID = UUID()
        let demonstrations: [ProjectDemonstration]
        let documentIDs: [UUID]

        init(titles: [String]) throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-found-titles-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), python: "/missing/python",
                             thumbnailRenderer: { _, _ in throw CancellationError() }, defaults: preferences.defaults)
            let parts = [PartNode(id: "base", name: "Base", solidIndices: [0])]
            let mesh = PreviewMesh(vertices: [[0, 0, 0], [0.2, 0, 0], [0, 0.2, 0]], triangles: [[0, 1, 2]], edges: [],
                                   bounds: [0, 0, 0, 0.2, 0.2, 0.2], volume: 0.008, area: 0.24, solids: 1, faces: 1, buildSeconds: 0,
                                   threads: 1, stepPath: directory.appendingPathComponent("model.step").path, triangleSolids: [0],
                                   edgeSolids: [], parts: parts)
            state.newProjectWithSubmittedRequest()
            let revision = ProjectRevision(model: ModelSpec(title: "Lid", summary: "A lid", units: "mm", script: "result = None"),
                                           preview: mesh, parts: parts)
            state.revisions = [revision]
            state.selectedRevisionID = revision.id
            XCTAssertTrue(state.loadStoredRevision())
            demonstrations = titles.map { title in
                ProjectDemonstration(title: title, revisionID: revision.id, scriptedAspects: [],
                                     steps: [ProjectDemonstrationStep(caption: "The lid.", transition: 0, hold: 2),
                                             ProjectDemonstrationStep(caption: "Its latch.", transition: 0, hold: 2)])
            }
            var library = ProjectLibrary()
            documentIDs = try titles.map { try library.addDocument(named: $0 + ".md", data: Data("Notes".utf8), in: nil, by: .agent) }
            try state.libraryConnection().update(library)
            state.messages += [ChatMessage(id: responseID, role: "assistant", content: "Done.", phase: "response",
                                           demonstrations: demonstrations, libraryDocumentIDs: documentIDs)]
            XCTAssertTrue(state.canStartDemonstration(responseMessageID: responseID, index: titles.count - 1),
                          "The demonstrations' controls are enabled.")
        }

        func cleanUp() {
            state.cancel()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    // MARK: Selection

    /// A selection dragged across list items shows on every line it covers,
    /// and nowhere else, as the window keeps it after drawing only what changed.
    func testDraggedSelectionShowsOnEveryLine() throws {
        TestScreen.hold()
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("Dragging needs a window server.") }
        let markdown = """
        - The case is printed, and the user checks real printed parts against the drawings.
        - Visible flaws on the outside matter: counterbores breaking through the bevel were raised as problems.
        - The board is the project in `~/projects/Remote/hardware/board` and is exported again for each update.
        - The exporter draws the board body without copper and solder mask.
        """
        let (window, view) = reader(ConversationMarkdown.format(markdown, reflowing: true), size: NSSize(width: 480, height: 360))
        defer { window.close() }
        window.orderFront(nil)
        let backdrop = try XCTUnwrap(window.contentView)
        backdrop.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let before = try renderLayers(backdrop)

        let text = view.string as NSString
        let start = text.range(of: "user checks"), end = text.range(of: "exported again")
        try drag(in: view, from: point(at: start.location, in: view), to: point(at: NSMaxRange(end), in: view))
        let selected = view.selectedRange()
        XCTAssertEqual(selected, NSRange(location: start.location, length: NSMaxRange(end) - start.location))
        let after = try renderLayers(backdrop)

        let expected = try highlights(of: selected, in: view, on: backdrop).map { after.pixels(of: $0, in: backdrop) }
        XCTAssertGreaterThanOrEqual(expected.count, 5, "The selection covers several lines.")
        let changed = after.points(differingFrom: before, by: 2)
        let stray = changed.filter { point in !expected.contains { $0.insetBy(dx: -2, dy: -2).contains(point) } }
        XCTAssertTrue(stray.isEmpty, "The selection shows outside its text, at \(stray.prefix(3)).")
        for rect in expected where rect.width > 12 {
            let covered = changed.filter { rect.contains($0) }.count
            XCTAssertGreaterThan(Double(covered), 0.4 * Double(rect.width * rect.height), "The selection shows across \(rect).")
        }
    }

    /// Where a character's glyph is, in the text view.
    private func point(at character: Int, in view: NSTextView) throws -> NSPoint {
        let manager = try XCTUnwrap(view.layoutManager), container = try XCTUnwrap(view.textContainer)
        let glyphs = manager.glyphRange(forCharacterRange: NSRange(location: character, length: 1), actualCharacterRange: nil)
        let rect = manager.boundingRect(forGlyphRange: glyphs, in: container)
        return NSPoint(x: rect.minX + view.textContainerOrigin.x + 1, y: rect.midY + view.textContainerOrigin.y)
    }

    /// Presses the mouse at one point and drags it to another in steps, as a
    /// person does, letting the view redraw what changes at each step.
    private func drag(in view: NSView, from start: NSPoint, to end: NSPoint) throws {
        let window = try XCTUnwrap(view.window)
        func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
        }
        let steps = 12
        for step in 1...steps {
            let fraction = CGFloat(step) / CGFloat(steps)
            let point = NSPoint(x: start.x + (end.x - start.x) * fraction, y: start.y + (end.y - start.y) * fraction)
            window.postEvent(try event(.leftMouseDragged, at: point), atStart: false)
        }
        window.postEvent(try event(.leftMouseUp, at: end), atStart: false)
        view.mouseDown(with: try event(.leftMouseDown, at: start))
        window.displayIfNeeded()
    }

    // MARK: Every feature

    /// Every Markdown feature in a conversation message and a Library
    /// document's pane, at narrow, middle and wide sizes, with and without
    /// everything selected. With `LAD_RENDER_DIR` set, the images are written
    /// there for review. With `LAD_RENDER_REFERENCE` set to a folder another
    /// build wrote, an image that differs from its namesake fails.
    func testMarkdownFeaturesRender() throws {
        let environment = ProcessInfo.processInfo.environment
        let output = environment["LAD_RENDER_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let reference = environment["LAD_RENDER_REFERENCE"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let output { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }
        func review(_ name: String, _ image: NSBitmapImageRep) throws {
            if let output {
                try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("\(name).png"))
            }
            guard let reference else { return }
            let file = reference.appendingPathComponent("\(name).png")
            guard let data = try? Data(contentsOf: file), let expected = NSBitmapImageRep(data: data) else {
                return XCTFail("\(name): no reference image at \(file.path).")
            }
            let shown = try XCTUnwrap(image.representation(using: .png, properties: [:]).flatMap(NSBitmapImageRep.init(data:)))
            guard shown.pixelsWide == expected.pixelsWide, shown.pixelsHigh == expected.pixelsHigh else {
                return XCTFail("\(name): \(shown.pixelsWide)×\(shown.pixelsHigh) pixels, the reference \(expected.pixelsWide)×\(expected.pixelsHigh).")
            }
            let differing = shown.points(differingFrom: expected).count
            XCTAssertEqual(differing, 0, "\(name): \(differing) pixels differ from the reference.")
        }

        for width: CGFloat in [360, 620, 1000] {
            let (window, view) = reader(ConversationMarkdown.format(Self.markdownFeatures, reflowing: true),
                                        size: NSSize(width: width, height: 400))
            defer { window.close() }
            let manager = try XCTUnwrap(view.layoutManager), container = try XCTUnwrap(view.textContainer)
            manager.ensureLayout(for: container)
            view.sizeToFit()
            window.setContentSize(NSSize(width: width, height: view.frame.height))
            let backdrop = try XCTUnwrap(window.contentView)
            try review("library-document-\(Int(width))", try render(backdrop))
            view.selectAll(nil)
            try review("library-document-\(Int(width))-selected", try render(backdrop))
        }
        let text = ConversationMarkdown.format(Self.markdownFeatures)
        let found = (text.string as NSString).ranges(of: "item")
        for width: CGFloat in [320, 440, 640] {
            let (window, view) = try message(text, width: width, highlights: found, current: found.first)
            defer { window.close() }
            let backdrop = try XCTUnwrap(window.contentView)
            try review("conversation-\(Int(width))", try render(backdrop))
            view.selectAll(nil)
            try review("conversation-\(Int(width))-selected", try render(backdrop))
        }
    }

    // MARK: Surfaces

    /// A Library document's pane as it ships, in a window of a size.
    private func reader(_ text: NSAttributedString, size: NSSize) -> (NSWindow, ProjectLibraryDocumentTextView) {
        let scroll = ProjectLibraryDocumentText.makeScrollView()
        let window = Self.window(size: size, showing: scroll)
        let view = scroll.documentView as! ProjectLibraryDocumentTextView
        view.show(text)
        return (window, view)
    }

    /// A conversation message as it ships, at a width.
    private func message(_ text: NSAttributedString, width: CGFloat, highlights: [NSRange] = [],
                         current: NSRange? = nil) throws -> (NSWindow, ConversationTextView) {
        let host = NSHostingView(rootView: ConversationMessageText(text: text, highlights: highlights, current: current)
            .frame(width: width, alignment: .leading))
        let window = Self.window(size: host.fittingSize, showing: host)
        host.layoutSubtreeIfNeeded()
        return (window, try XCTUnwrap(Self.find(ConversationTextView.self, in: host)))
    }

    /// A borderless window with the panes' background behind its content.
    private static func window(size: NSSize, showing content: NSView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        let backdrop = Backdrop(frame: NSRect(origin: .zero, size: size))
        content.frame = backdrop.bounds
        content.autoresizingMask = [.width, .height]
        backdrop.addSubview(content)
        window.contentView = backdrop
        return window
    }

    private final class Backdrop: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSColor(Palette.background).setFill()
            dirtyRect.fill()
        }
    }

    private static func find<View: NSView>(_ type: View.Type, in view: NSView) -> View? {
        if let found = view as? View { return found }
        return view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    /// Where a range's highlights are laid out, in another view.
    private func highlights(of range: NSRange, in view: NSTextView, on other: NSView) throws -> [NSRect] {
        let manager = try XCTUnwrap(view.layoutManager as? ConversationLayoutManager)
        let origin = view.textContainerOrigin
        return manager.highlightRects(for: range).map { view.convert($0.offsetBy(dx: origin.x, dy: origin.y), to: other) }
    }

    // MARK: Images

    /// The view drawn whole, at its window's scale or another.
    private func render(_ view: NSView, scale: CGFloat? = nil) throws -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        var image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        if let scale {
            let scaled = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int((view.bounds.width * scale).rounded(.up)),
                pixelsHigh: Int((view.bounds.height * scale).rounded(.up)), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?.retagging(with: image.colorSpace))
            scaled.size = view.bounds.size
            image = scaled
        }
        view.cacheDisplay(in: view.bounds, to: image)
        return image
    }

    /// What the window keeps of the view, as drawn so far, without drawing it again.
    private func renderLayers(_ view: NSView) throws -> NSBitmapImageRep {
        let layer = try XCTUnwrap(view.layer)
        let scale = view.window?.backingScaleFactor ?? 2
        let context = try XCTUnwrap(CGContext(data: nil, width: Int(view.bounds.width * scale), height: Int(view.bounds.height * scale),
                                              bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: scale, y: scale)
        layer.render(in: context)
        return NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
    }
}

private extension NSString {
    func ranges(of word: String) -> [NSRange] {
        var ranges: [NSRange] = [], start = 0
        while true {
            let range = range(of: word, options: [], range: NSRange(location: start, length: length - start))
            guard range.location != NSNotFound else { return ranges }
            ranges.append(range)
            start = NSMaxRange(range)
        }
    }
}

/// An image's pixels, counted from its top left.
private extension NSBitmapImageRep {
    /// A rectangle in a view drawn whole into this image, in pixels.
    func pixels(of rect: NSRect, in view: NSView) -> CGRect {
        let scale = CGFloat(pixelsWide) / view.bounds.width
        let top = view.isFlipped ? rect.minY : view.bounds.height - rect.maxY
        return CGRect(x: rect.minX * scale, y: top * scale, width: rect.width * scale, height: rect.height * scale)
    }

    func color(x: Int, y: Int) -> (red: Int, green: Int, blue: Int) {
        let data = bitmapData!
        let offset = y * bytesPerRow + x * bitsPerPixel / 8 + (bitmapFormat.contains(.alphaFirst) ? 1 : 0)
        return (Int(data[offset]), Int(data[offset + 1]), Int(data[offset + 2]))
    }

    func shows(_ color: NSColor, x: Int, y: Int) -> Bool {
        guard let wanted = components(of: color) else { return false }
        return shows(wanted, x: x, y: y)
    }

    /// The pixels showing a color, at their centers.
    func points(showing color: NSColor) -> [CGPoint] {
        guard let wanted = components(of: color) else { return [] }
        var points: [CGPoint] = []
        for y in 0..<pixelsHigh {
            for x in 0..<pixelsWide where shows(wanted, x: x, y: y) { points.append(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)) }
        }
        return points
    }

    func components(of color: NSColor) -> (red: Int, green: Int, blue: Int)? {
        color.usingColorSpace(colorSpace).map { (Int(($0.redComponent * 255).rounded()), Int(($0.greenComponent * 255).rounded()),
                                                Int(($0.blueComponent * 255).rounded())) }
    }

    private func shows(_ wanted: (red: Int, green: Int, blue: Int), x: Int, y: Int) -> Bool {
        let shown = color(x: x, y: y)
        return abs(shown.red - wanted.red) <= 3 && abs(shown.green - wanted.green) <= 3 && abs(shown.blue - wanted.blue) <= 3
    }

    /// The pixels that differ from another image of the same size by more
    /// than a tolerance in any channel, at their centers.
    func points(differingFrom other: NSBitmapImageRep, by tolerance: Int = 0) -> [CGPoint] {
        var points: [CGPoint] = []
        for y in 0..<pixelsHigh {
            let row = bitmapData! + y * bytesPerRow, otherRow = other.bitmapData! + y * other.bytesPerRow
            if bytesPerRow == other.bytesPerRow, bitmapFormat == other.bitmapFormat, memcmp(row, otherRow, bytesPerRow) == 0 { continue }
            for x in 0..<pixelsWide {
                let a = color(x: x, y: y), b = other.color(x: x, y: y)
                if abs(a.red - b.red) > tolerance || abs(a.green - b.green) > tolerance || abs(a.blue - b.blue) > tolerance {
                    points.append(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5))
                }
            }
        }
        return points
    }
}
