import AppKit
import XCTest
@testable import LAD

final class ConversationMarkdownTests: XCTestCase {
    func testTextWithoutMarkdownShowsExactlyAsWritten() {
        for content in ["Plain reply.", "First line\nsecond line\n\nAfter a blank line\n\n\nAfter two blank lines",
                        "\nAfter a leading blank line", "Ends with a line break\n", "Unicode — émoji 🙂 and 中文 at 12.5 mm × 3"] {
            let formatted = NSMutableAttributedString(attributedString: ConversationMarkdown.format(content))
            XCTAssertEqual(formatted.string, content)
            formatted.removeAttribute(.markdownOrigin, range: NSRange(location: 0, length: formatted.length))
            XCTAssertTrue(formatted.isEqual(to: ConversationText.plain(content)),
                          "\(content.debugDescription) must look exactly like plain text.")
        }
    }

    func testInlineStyles() throws {
        let text = ConversationMarkdown.format("Make the **bracket** *thinner* with `fillet(2)` and ~~old~~ notes.")
        XCTAssertEqual(text.string, "Make the bracket thinner with fillet(2) and old notes.")
        XCTAssertTrue(font(text, "bracket").fontDescriptor.symbolicTraits.contains(.bold))
        XCTAssertTrue(font(text, "thinner").fontDescriptor.symbolicTraits.contains(.italic))
        XCTAssertTrue(font(text, "fillet(2)").isFixedPitch)
        XCTAssertNotNil(attribute(.backgroundColor, text, "fillet(2)"), "Inline code has a background.")
        XCTAssertEqual(attribute(.strikethroughStyle, text, "old") as? Int, NSUnderlineStyle.single.rawValue)
        XCTAssertFalse(font(text, "notes").fontDescriptor.symbolicTraits.contains(.bold))
    }

    func testOnlyWebAndMailLinksOpen() {
        let text = ConversationMarkdown.format(
            "[a](https://example.com) [b](http://example.com) [c](mailto:a@example.com) [d](file:///etc/hosts) [e](lad://x) [f](notes/a.md)")
        XCTAssertEqual(text.string, "a b c d e f")
        for (label, opens) in [("a", true), ("b", true), ("c", true), ("d", false), ("e", false), ("f", false)] {
            XCTAssertEqual(attribute(.link, text, label) != nil, opens, "Link \(label)")
        }
    }

    func testHeadingsAndLineBreaksKeepTheirLines() {
        let text = ConversationMarkdown.format("# Title\nA soft break follows\nA hard break follows  \nLast line\n\n## Section\n### Detail")
        XCTAssertEqual(text.string, "Title\nA soft break follows\nA hard break follows\nLast line\n\nSection\nDetail")
        XCTAssertEqual(font(text, "Title").pointSize, 16)
        XCTAssertEqual(font(text, "Section").pointSize, 14)
        XCTAssertEqual(font(text, "Detail").pointSize, 13)
        XCTAssertTrue(font(text, "Title").fontDescriptor.symbolicTraits.contains(.bold))
        XCTAssertEqual(font(text, "Last line").pointSize, 12)
    }

    func testADocumentJoinsItsParagraphsLinesAndKeepsBlocksABlankLineApart() {
        let markdown = "\n\n# Title\nA paragraph that\nwraps **in the\nmiddle** of bold.\nA hard break follows  \nNext line\n\n\n\n"
            + "- First item\n  continued\n- Second\n\n> Quoted\n> lines\n>\n>\n> Last\n\n```\ncode\n\n\nkept\n```\n\n\n"
        let text = ConversationMarkdown.format(markdown, reflowing: true)
        XCTAssertEqual(text.string, "Title\nA paragraph that wraps in the middle of bold. A hard break follows\nNext line\n\n"
                       + "\t•\tFirst item continued\n\t•\tSecond\n\nQuoted lines\n\nLast\n\ncode\n\n\nkept")
        XCTAssertTrue(font(text, " middle").fontDescriptor.symbolicTraits.contains(.bold), "A joined line keeps its formatting.")
        XCTAssertEqual(font(text, "Title").pointSize, 16)
        XCTAssertNotNil(style(text, "Last").textBlocks.first, "A quote's paragraphs stay in it.")
        XCTAssertEqual(ConversationMarkdown.format("Line one\nline two").string, "Line one\nline two", "A message keeps its lines.")
    }

    func testListsHangTheirTextBesideMarkers() throws {
        let text = ConversationMarkdown.format("- First item\n  continued\n  - Nested\n- [x] Done\n- [ ] Open\n\n3) Three\n4) Four")
        XCTAssertEqual(text.string, "\t•\tFirst item\ncontinued\n\t◦\tNested\n\t☑\tDone\n\t☐\tOpen\n\n\t3)\tThree\n\t4)\tFour")
        let first = style(text, "First item"), continued = style(text, "continued"), nested = style(text, "Nested")
        XCTAssertEqual(first.firstLineHeadIndent, 0)
        XCTAssertEqual(first.headIndent, ConversationMarkdown.listIndent, "Wrapped lines start under the item's text.")
        XCTAssertEqual(first.tabStops.last?.location, ConversationMarkdown.listIndent)
        XCTAssertEqual(continued.firstLineHeadIndent, ConversationMarkdown.listIndent)
        XCTAssertEqual(nested.firstLineHeadIndent, ConversationMarkdown.listIndent)
        XCTAssertEqual(nested.headIndent, 2 * ConversationMarkdown.listIndent)
        XCTAssertEqual(style(text, "Three").headIndent, ConversationMarkdown.listIndent)
    }

    func testItemsThatStartWithANestedListShowEveryMarker() {
        let text = ConversationMarkdown.format("- - Inner\n  more\n- Outer\n\n1. - x\n2. y\n\n- 1) z")
        XCTAssertEqual(text.string, "\t•\t\t◦\tInner\nmore\n\t•\tOuter\n\n\t1.\t\t◦\tx\n\t2.\ty\n\n\t•\t\t1)\tz")
        let indent = ConversationMarkdown.listIndent
        let inner = style(text, "\t•\t\t◦\tInner")
        XCTAssertEqual(inner.firstLineHeadIndent, 0)
        XCTAssertEqual(inner.headIndent, 2 * indent)
        XCTAssertEqual(inner.tabStops.map(\.location), [indent - 6, indent, 2 * indent - 6, 2 * indent],
                       "Each marker ends before its item's text.")
        XCTAssertEqual(style(text, "more").firstLineHeadIndent, 2 * indent)
    }

    func testItemsThatStartWithCodeTablesOrRulesShowTheirMarkers() throws {
        let text = ConversationMarkdown.format("- ```\n  code\n  ```\n- | a |\n  |---|\n  | 1 |\n- ***\n- end")
        XCTAssertEqual(text.string, "\t•\t\ncode\n\t•\t\na\n1\n\t•\t\n\n\t•\tend", "Each marker takes its item's first line.")
        let indent = ConversationMarkdown.listIndent
        let code = try XCTUnwrap(style(text, "code").textBlocks.last as? ConversationCodeBlock)
        XCTAssertEqual(code.width(for: .margin, edge: .minX), indent)
        let table = try XCTUnwrap((style(text, "a").textBlocks.last as? ConversationTableCell)?.table as? ConversationTable)
        XCTAssertEqual(table.width(for: .margin, edge: .minX), indent)
        let ruleLine = (text.string as NSString).range(of: "\n\t•\tend").location
        let rule = try XCTUnwrap((text.attribute(.paragraphStyle, at: ruleLine, effectiveRange: nil) as? NSParagraphStyle)?
            .textBlocks.last as? ConversationRuleBlock)
        XCTAssertEqual(rule.width(for: .margin, edge: .minX), indent)
    }

    func testTablesInListItemsStartUnderTheItemsText() {
        func cellX(_ markdown: String) -> CGFloat {
            let text = ConversationMarkdown.format(markdown)
            let layout = ConversationTextLayout(text, width: 400)
            let glyph = layout.manager.glyphIndexForCharacter(at: (text.string as NSString).range(of: "Mass").location)
            return layout.manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minX + layout.manager.location(forGlyphAt: glyph).x
        }
        XCTAssertEqual(cellX("- Item\n\n  | Part | Mass |\n  |---|---|\n  | Lid | 12 g |") - cellX("| Part | Mass |\n|---|---|\n| Lid | 12 g |"),
                       ConversationMarkdown.listIndent, accuracy: 0.01)
    }

    func testEveryKindOfLineBreakKeepsItsLine() {
        for lineBreak in ["\r\n", "\r"] {
            let content = ["Plain line", "", "- Item", "```", "code", "```", "Last"].joined(separator: lineBreak)
            XCTAssertEqual(ConversationMarkdown.format(content).string, "Plain line\n\n\t•\tItem\ncode\nLast", lineBreak.debugDescription)
        }
    }

    func testHTMLShowsAsWritten() {
        let html = "<details>\n<summary>More</summary>\n\nHidden body\n\n</details>\n\n<div>a</div>\n\n<div>b</div>"
        XCTAssertEqual(ConversationMarkdown.format(html).string, html)
    }

    func testCodeBlockKeepsItsLinesInOneBox() throws {
        let text = ConversationMarkdown.format("Intro\n```swift\nlet a = 1\n\n  let b = 2\n```\nAfter")
        XCTAssertEqual(text.string, "Intro\nlet a = 1\n\n  let b = 2\nAfter", "Fences take no lines.")
        let box = try XCTUnwrap(style(text, "let a").textBlocks.first as? ConversationCodeBlock)
        XCTAssertTrue(style(text, "  let b").textBlocks.first === box)
        let blank = (text.string as NSString).range(of: "\n\n").location + 1
        XCTAssertTrue((text.attribute(.paragraphStyle, at: blank, effectiveRange: nil) as? NSParagraphStyle)?.textBlocks.first === box,
                      "A blank line inside the code stays in its box.")
        XCTAssertTrue(font(text, "let a").isFixedPitch)
        XCTAssertTrue(style(text, "Intro").textBlocks.isEmpty)
        XCTAssertTrue(style(text, "After").textBlocks.isEmpty)
    }

    /// Foundation puts a paragraph directly above a table, and text after an
    /// address it links, on line 0.
    func testTextTheParserMisplacesKeepsItsLines() {
        for (markdown, shown) in [
            ("Final dimensions:\n| Part | Mass |\n|---|---|\n| Lid | 12 g |\n\nDesign ready.", "Final dimensions:\nPart\nMass\nLid\n12 g\n\nDesign ready."),
            ("Four holes, M3@12.5mm pitch.", "Four holes, M3@12.5mm pitch."),
            ("M3@12.5mm pitch\n\nDesign ready.", "M3@12.5mm pitch\n\nDesign ready."),
            ("| M3@12.5mm pitch | B |\n|---|---|\n| 1 | 2 |", "M3@12.5mm pitch\nB\n1\n2"),
            ("First.\n\nOne\n[two](https://example.com)\n| A | B |\n|---|---|\n\n\nOne\n| A | B |\n|---|---|\n| 1 | 2 |",
             "First.\n\nOne\ntwo\nA\nB\n\n\nOne\nA\nB\n1\n2"),
            ("One\\\ntwo\n\nMasses:\n| Part | Mass |\n|---|---|\n| Lid | 12 g |", "One\ntwo\n\nMasses:\nPart\nMass\nLid\n12 g"),
            ("- Item\n\nhttps://example.com is\n**here**", "\t•\tItem\n\nhttps://example.com is\nhere")
        ] {
            XCTAssertEqual(ConversationMarkdown.format(markdown).string, shown)
        }
    }

    /// A paragraph's lines and styled text are runs of one block. Formatting
    /// them takes time in proportion to their number, not to its square.
    func testFormattingTimeGrowsWithTheText() {
        func time(_ markdown: String) -> Double {
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            _ = ConversationMarkdown.format(markdown)
            return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
        }
        _ = time("x")
        for (name, piece) in [("lines", "x\n"), ("styled text", "**b** `c` "), ("quoted lines", "> x\n")] {
            let short = time(String(repeating: piece, count: 1_000)), long = time(String(repeating: piece, count: 8_000))
            XCTAssertLessThan(long, 2 * 8 * short, "\(name): \(short) s for 1,000 and \(long) s for 8,000")
        }
    }

    /// No pane has room for text nested deeper, and AppKit's time to lay it
    /// out grows with the square of the levels.
    func testQuotesNestedPastTheLimitShowTheirMarksAsText() {
        let levels = MarkdownReading.quoteLevels
        for reflowing in [false, true] {
            for (prefix, lines) in [(String(repeating: ">", count: levels), ["deep **bold**", "next"]),
                                    (String(repeating: "> ", count: levels), ["deep **bold**"]),
                                    ("1. - " + String(repeating: ">", count: levels), ["deep **bold**"])] {
                let atLimit = lines.map { prefix + " " + $0 }.joined(separator: "\n>\n")
                let past = lines.map { prefix + ">>> " + $0 }.joined(separator: "\n>\n")
                for markdown in ["Before.\n\n\(atLimit)\n\n*After.*", "Before.\n\n\(past)\n\n*After.*"] {
                    let text = ConversationMarkdown.format(markdown, reflowing: reflowing)
                    XCTAssertEqual(style(text, "deep").textBlocks.count, levels, markdown)
                    XCTAssertEqual(text.string.contains(">>> deep bold"), markdown.contains(past), text.string)
                    XCTAssertTrue(font(text, "bold").fontDescriptor.symbolicTraits.contains(.bold))
                    XCTAssertTrue(font(text, "After.").fontDescriptor.symbolicTraits.contains(.italic))
                    XCTAssertFalse(text.string.unicodeScalars.contains { $0.value < 0x20 && $0 != "\n" && $0 != "\t" }, "Only marks show.")
                    XCTAssertEqual(ConversationMarkdown.markdown(for: NSRange(location: 0, length: text.length), in: text), markdown)
                }
            }
        }
        let code = "```\n\(String(repeating: ">", count: 40)) x\n```"
        XCTAssertEqual(ConversationMarkdown.format(code).string, String(repeating: ">", count: 40) + " x")
    }

    func testATableWithMoreColumnsThanAnyPaneShowsIsWrittenOut() {
        func row(_ cell: String, _ columns: Int) -> String { "|" + String(repeating: "\(cell)|", count: columns) }
        let columns = MarkdownReading.tableColumns
        for reflowing in [false, true] {
            for prefix in ["", "> "] {
                func message(_ columns: Int) -> String {
                    "**Before.**\n\n" + ["a", ":-:", "b"].map { prefix + row($0, columns) }.joined(separator: "\n") + "\n\n**After.**"
                }
                let shown = ConversationMarkdown.format(message(columns), reflowing: reflowing)
                XCTAssertTrue(style(shown, "b").textBlocks.last is ConversationTableCell)
                let written = ConversationMarkdown.format(message(columns + 1), reflowing: reflowing)
                let rows = ["a", ":-:", "b"].map { row($0, columns + 1) }.joined(separator: reflowing ? " " : "\n")
                XCTAssertEqual(written.string, "Before.\n\n\(rows)\n\nAfter.")
                XCTAssertFalse(style(written, "b").textBlocks.last is ConversationTableCell)
                XCTAssertTrue(font(written, "After.").fontDescriptor.symbolicTraits.contains(.bold))
                XCTAssertEqual(ConversationMarkdown.markdown(for: NSRange(location: 0, length: written.length), in: written), message(columns + 1))
            }
        }
    }

    /// Text that would take too long to format or lay out shows as written.
    func testTextWithTooMuchToFormatShowsAsWritten() {
        let row = "|" + String(repeating: "a|", count: 32), dashes = "|" + String(repeating: "-|", count: 32)
        let links = String(repeating: "[a](b) ", count: MarkdownReading.lineRuns)
        for (name, markdown, reflowing) in [
            ("styled lines", String(repeating: "- *x*\n", count: MarkdownReading.messageRuns / 4 + 1), false),
            ("one line", links, false), ("one line of a document", links, true),
            // The parser completes rows that leave out their cells.
            ("empty rows", "\(row)\n\(dashes)\n" + String(repeating: "|\n", count: 1_000), false),
            ("empty rows in a document", "\(row)\n\(dashes)\n" + String(repeating: "|\n", count: 1_000), true)
        ] {
            XCTAssertEqual(ConversationMarkdown.format(markdown, reflowing: reflowing), ConversationText.plain(markdown), name)
        }
        // A long log, a long table and a dense paragraph are within the limits.
        let log = "```\n" + (0..<10_000).map { "[\($0)] 12:00:01 worker finished `step` \($0 % 97)" }.joined(separator: "\n") + "\n```"
        XCTAssertFalse(style(ConversationMarkdown.format(log), "worker").textBlocks.isEmpty)
        let table = "|a|b|c|d|e|f|\n|-|-|-|-|-|-|\n" + String(repeating: "|1|2|3|4|5|6|\n", count: 1_000)
        XCTAssertFalse(style(ConversationMarkdown.format(table), "6").textBlocks.isEmpty)
        XCTAssertFalse(ConversationMarkdown.format(String(repeating: "**b** `c` ", count: 1_000)).string.contains("*"))
    }

    func testTableFillsEveryCell() throws {
        let text = ConversationMarkdown.format("| Part | Mass |\n|:--|--:|\n| Lid | 12 g |\n| Base |  |\n\nAfter")
        XCTAssertEqual(text.string, "Part\nMass\nLid\n12 g\nBase\n\n\nAfter", "The empty cell keeps its place.")
        let cells = ["Part", "Mass", "Lid", "12 g", "Base"].map { try? XCTUnwrap(style(text, $0).textBlocks.first as? ConversationTableCell) }
        XCTAssertEqual(cells.map { $0?.startingRow }, [0, 0, 1, 1, 2])
        XCTAssertEqual(cells.map { $0?.startingColumn }, [0, 1, 0, 1, 0])
        let empty = (text.string as NSString).range(of: "Base\n").location + 5
        let emptyCell = (text.attribute(.paragraphStyle, at: empty, effectiveRange: nil) as? NSParagraphStyle)?.textBlocks.first
        XCTAssertEqual((emptyCell as? ConversationTableCell)?.startingColumn, 1)
        XCTAssertEqual(style(text, "Mass").alignment, .right)
        XCTAssertEqual(style(text, "12 g").alignment, .right)
        XCTAssertTrue(font(text, "Part").fontDescriptor.symbolicTraits.contains(.bold), "The header row is bold.")
        XCTAssertFalse(font(text, "Lid").fontDescriptor.symbolicTraits.contains(.bold))
        let table = try XCTUnwrap(cells[0]?.table as? ConversationTable)
        XCTAssertEqual(table.naturalWidths.count, 2)
        XCTAssertTrue(style(text, "After").textBlocks.isEmpty)
    }

    func testALongTableIsMadeOfPartsThatJoinAsOneTable() throws {
        let rows = (1...24).map { "| Bracket \($0) | \($0) g |" }.joined(separator: "\n")
        let text = ConversationMarkdown.format("| Part | Mass |\n|:--|--:|\n\(rows)\n\nAfter", reflowing: true)
        var cells: [(cell: ConversationTableCell, range: NSRange)] = []
        text.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let cell = (value as? NSParagraphStyle)?.textBlocks.last as? ConversationTableCell else { return }
            if cells.last?.cell !== cell { cells.append((cell, range)) }
        }
        XCTAssertEqual(cells.count, 50)
        var parts: [ConversationTable] = []
        for (cell, _) in cells {
            let part = try XCTUnwrap(cell.table as? ConversationTable)
            if parts.last !== part { parts.append(part) }
        }
        XCTAssertEqual(parts.map(\.firstRow), [0, 10, 20])
        XCTAssertNil(parts[0].first)
        XCTAssertTrue(parts.dropFirst().allSatisfy { $0.first === parts[0] })
        XCTAssertTrue(parts.allSatisfy { $0.naturalWidths == parts[0].naturalWidths && $0.minimumWidths == parts[0].minimumWidths },
                      "The parts' columns line up.")
        XCTAssertEqual(cells.map { ($0.cell.table as! ConversationTable).firstRow + $0.cell.startingRow }, (0..<25).flatMap { [$0, $0] })

        let storage = NSTextStorage(attributedString: text)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        let bounds = cells.map { manager.boundsRect(for: $0.cell, glyphRange: manager.glyphRange(forCharacterRange: $0.range, actualCharacterRange: nil)) }
        for row in 1..<25 {
            XCTAssertEqual(bounds[2 * row].minY, bounds[2 * row - 1].maxY, "Row \(row) starts where the row above ends.")
            XCTAssertEqual(bounds[2 * row + 1].minY, bounds[2 * row].minY, "Row \(row)'s cells line up.")
        }
    }

    @MainActor
    func testATableInABlockQuoteDrawsInsideTheQuote() throws {
        let text = NSMutableAttributedString(attributedString: ConversationMarkdown.format("> | Part | Mass |\n> |---|---|\n> | Lid | 12 g |"))
        let all = NSRange(location: 0, length: text.length)
        var cells: [(cell: ConversationTableCell, range: NSRange)] = []
        text.enumerateAttribute(.paragraphStyle, in: all) { value, range, _ in
            for block in (value as? NSParagraphStyle)?.textBlocks ?? [] {
                if let cell = block as? ConversationTableCell {
                    cell.setBorderColor(.red)
                    if cell.startingRow == 0 { cell.backgroundColor = .green }
                    if cells.last?.cell !== cell { cells.append((cell, range)) }
                } else if block is ConversationQuoteBlock {
                    block.setBorderColor(.blue, for: .minX)
                }
            }
        }
        text.addAttribute(.foregroundColor, value: NSColor.clear, range: all)
        let view = ConversationTextView()
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 100)
        view.drawsBackground = true
        view.backgroundColor = .black
        view.show(text)
        let manager = try XCTUnwrap(view.layoutManager)
        manager.ensureLayout(for: try XCTUnwrap(view.textContainer))
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
        /// The sentinel color at a point, if it shows one.
        func color(_ x: CGFloat, _ y: CGFloat) -> NSColor? {
            guard let pixel = bitmap.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB) else { return nil }
            switch [pixel.redComponent, pixel.greenComponent, pixel.blueComponent].map({ $0 > 0.8 ? 1 : $0 < 0.3 ? 0 : -1 }) {
            case [1, 0, 0]: return .red
            case [0, 1, 0]: return .green
            case [0, 0, 1]: return .blue
            case [0, 0, 0]: return .black
            default: return nil
            }
        }
        let origin = view.textContainerOrigin
        let bounds = cells.map {
            manager.boundsRect(for: $0.cell, glyphRange: manager.glyphRange(forCharacterRange: $0.range, actualCharacterRange: nil))
                .offsetBy(dx: origin.x, dy: origin.y)
        }
        XCTAssertEqual(bounds.count, 4)
        let header = bounds[0], body = bounds[2]
        XCTAssertGreaterThan(header.minX, origin.x + 4, "The table starts inside the quote.")
        XCTAssertEqual(color(origin.x + 1, header.midY), .blue, "The quote's bar runs beside the table.")
        XCTAssertEqual(color(origin.x + 4, header.midY), .black)
        XCTAssertEqual(color(header.midX, header.midY), .green, "The header row has its background.")
        XCTAssertEqual(color(body.midX, body.midY), .black)
        // Borders straddle the cells' edges.
        func border(_ x: CGFloat, _ y: CGFloat, vertical: Bool) -> Bool {
            [-0.25, 0.25].contains { color(x + (vertical ? $0 : 0), y + (vertical ? 0 : $0)) == .red }
        }
        XCTAssertTrue(border(header.minX, header.midY, vertical: true), "The table's left border.")
        XCTAssertTrue(border(header.midX, header.minY, vertical: false), "The table's top border.")
        XCTAssertTrue(border(body.midX, body.minY, vertical: false), "The border between the rows.")
        XCTAssertTrue(border(body.maxX, body.midY, vertical: true), "The border between the columns.")
        XCTAssertTrue(border(body.midX, body.maxY, vertical: false), "The table's bottom border.")
    }

    func testTableColumnsFitTheirText() {
        let table = ConversationTable()
        table.numberOfColumns = 2
        table.naturalWidths = [30, 300]
        table.minimumWidths = [30, 60]
        XCTAssertEqual(table.columnWidths(available: 500, inset: 10), [40, 310], "A table that fits keeps its natural widths.")
        XCTAssertEqual(table.columnWidths(available: 200, inset: 10), [40, 160],
                       "Short columns keep their words; long ones share the rest.")
        XCTAssertEqual(table.columnWidths(available: 55, inset: 10), [20, 35])
    }

    func testBlockQuotesAndRules() throws {
        let text = ConversationMarkdown.format("> Clearance\n>\n> Measured\n\n---\n\nEnd")
        XCTAssertEqual(text.string, "Clearance\n\nMeasured\n\n\n\nEnd")
        let quote = try XCTUnwrap(style(text, "Clearance").textBlocks.first)
        XCTAssertTrue(style(text, "Measured").textBlocks.first === quote)
        let blank = (text.string as NSString).range(of: "Clearance\n").length
        XCTAssertTrue((text.attribute(.paragraphStyle, at: blank, effectiveRange: nil) as? NSParagraphStyle)?.textBlocks.first === quote,
                      "The quote's blank line stays inside it.")
        XCTAssertEqual(attribute(.foregroundColor, text, "Measured") as? NSColor, ConversationText.quoteColor)
        let rule = (text.string as NSString).range(of: "Measured\n\n").upperBound
        let ruleBlock = try XCTUnwrap((text.attribute(.paragraphStyle, at: rule, effectiveRange: nil) as? NSParagraphStyle)?.textBlocks.first)
        XCTAssertGreaterThan(ruleBlock.width(for: .border, edge: .minY), 0)
        XCTAssertTrue(style(text, "End").textBlocks.isEmpty)
    }

    func testOnlyAgentMessagesAreFormatted() {
        let markdown = "Use **two** holes."
        XCTAssertEqual(ConversationText.attributedText(for: ChatMessage(role: "assistant", content: markdown)).string, "Use two holes.")
        XCTAssertEqual(ConversationText.attributedText(for: ChatMessage(role: "user", content: markdown)).string, markdown)
        XCTAssertEqual(ConversationText.attributedText(for: ChatMessage(role: "system", content: markdown)).string, markdown)
    }

    private func location(_ text: NSAttributedString, _ substring: String) -> Int {
        let range = (text.string as NSString).range(of: substring)
        XCTAssertNotEqual(range.location, NSNotFound, "Missing \(substring)")
        return range.location == NSNotFound ? 0 : range.location
    }

    private func attribute(_ key: NSAttributedString.Key, _ text: NSAttributedString, _ substring: String) -> Any? {
        text.attribute(key, at: location(text, substring), effectiveRange: nil)
    }

    private func font(_ text: NSAttributedString, _ substring: String) -> NSFont {
        attribute(.font, text, substring) as? NSFont ?? .systemFont(ofSize: 0)
    }

    private func style(_ text: NSAttributedString, _ substring: String) -> NSParagraphStyle {
        attribute(.paragraphStyle, text, substring) as? NSParagraphStyle ?? .default
    }
}
