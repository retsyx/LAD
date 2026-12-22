import AppKit
import XCTest
@testable import LAD

final class ConversationCopyTests: XCTestCase {
    private let reply = """
    ## Hinge update

    I moved the **hinge pin** outward. See [the guide](https://example.com/guide).

    - Lid walls: 2 mm
      - Nested detail
    - [x] Interference checked

    | Part | Mass |
    |:-----|-----:|
    | Lid  | 12 g |
    | Base | 31 g |

    ```python
    result = box(40, 30, 2)
    lid = result.shell(-2)
    ```

    > The clearance is 0.4 mm.

    Design ready.
    """

    func testWholeReplyCopiesAsWritten() {
        let shown = ConversationMarkdown.format(reply)
        XCTAssertEqual(ConversationMarkdown.markdown(for: NSRange(location: 0, length: shown.length), in: shown), reply)
    }

    func testAReflowedDocumentCopiesItsLinesAsWritten() {
        let document = "# Notes\n\nA paragraph that\nwraps over **three\nlines**.\n\n- Item that\n  wraps"
        let shown = ConversationMarkdown.format(document, reflowing: true)
        XCTAssertEqual(shown.string, "Notes\n\nA paragraph that wraps over three lines.\n\n\t•\tItem that wraps")
        XCTAssertEqual(ConversationMarkdown.markdown(for: NSRange(location: 0, length: shown.length), in: shown), document)
        let start = (shown.string as NSString).range(of: "that wraps").location
        let end = NSMaxRange((shown.string as NSString).range(of: "over thr"))
        XCTAssertEqual(ConversationMarkdown.markdown(for: NSRange(location: start, length: end - start), in: shown), "that\nwraps over **thr**")
    }

    func testSelectionsCloseTheFormattingTheyCut() {
        XCTAssertEqual(markdown(from: "hinge pin", to: "hinge pin"), "**hinge pin**")
        XCTAssertEqual(markdown(from: "nge pin", to: "nge pin out"), "**nge pin** out")
        XCTAssertEqual(markdown(from: "moved", to: "the hinge"), "moved the **hinge**")
        XCTAssertEqual(markdown(from: "the gu", to: "the gu"), "[the gu](https://example.com/guide)")
        XCTAssertEqual(markdown(from: "outward", to: "the guide"), "outward. See [the guide](https://example.com/guide)")
    }

    func testWholeLinesKeepTheirMarkers() {
        XCTAssertEqual(markdown(from: "Hinge update", to: "Hinge update"), "## Hinge update")
        XCTAssertEqual(markdown(from: "Lid walls", to: "2 mm"), "- Lid walls: 2 mm")
        XCTAssertEqual(markdown(from: "Lid walls", to: "Nested detail"), "- Lid walls: 2 mm\n  - Nested detail")
        XCTAssertEqual(markdown(from: "Interference", to: "checked"), "- [x] Interference checked")
        XCTAssertEqual(markdown(from: "The clearance", to: "0.4 mm."), "> The clearance is 0.4 mm.")
        XCTAssertEqual(markdown(from: "walls", to: "2 mm"), "walls: 2 mm", "Part of a line has no marker.")
    }

    func testCodeCopiesAsShownUnlessTheSelectionLeavesIt() {
        XCTAssertEqual(markdown(from: "result = box", to: "result = box"), "result = box")
        XCTAssertEqual(markdown(from: "result = box", to: "shell(-2)"), "result = box(40, 30, 2)\nlid = result.shell(-2)")
        XCTAssertEqual(markdown(from: "lid = result", to: "The clearance"),
                       "```python\nlid = result.shell(-2)\n```\n\n> The clearance")
        XCTAssertEqual(markdown(from: "Base", to: "result = box"),
                       "| Part | Mass |\n|:-----|-----:|\n| Base | 31 g |\n\n```python\nresult = box\n```")
    }

    func testCodeInListItemsAndQuotesCopiesItsLines() {
        let markdown = "- ```python\n  result = box(1)\n  lid = 2\n  ```\n- next\n\n> ```\n> quoted\n> ```"
        let shown = ConversationMarkdown.format(markdown)
        let text = shown.string as NSString
        XCTAssertEqual(ConversationMarkdown.markdown(for: NSRange(location: 0, length: shown.length), in: shown), markdown)
        XCTAssertEqual(ConversationMarkdown.markdown(for: text.range(of: "lid = 2"), in: shown), "lid = 2")
        XCTAssertEqual(ConversationMarkdown.markdown(for: NSRange(location: 0, length: NSMaxRange(text.range(of: "lid = 2"))), in: shown),
                       "- ```python\n  result = box(1)\n  lid = 2\n  ```", "The item's marker line copies its fence.")
    }

    func testTableSelectionsCopyWholeRows() {
        XCTAssertEqual(markdown(from: "Lid", to: "Lid", after: "Mass"), "Lid", "One cell copies its text.")
        XCTAssertEqual(markdown(from: "Lid", to: "12 g", after: "Mass"), "| Part | Mass |\n|:-----|-----:|\n| Lid  | 12 g |")
        XCTAssertEqual(markdown(from: "Part", to: "Lid", after: "checked"), "| Part | Mass |\n|:-----|-----:|\n| Lid  | 12 g |")
        XCTAssertEqual(markdown(from: "Lid", to: "31 g", after: "Mass"),
                       "| Part | Mass |\n|:-----|-----:|\n| Lid  | 12 g |\n| Base | 31 g |")
    }

    /// Foundation gives this text wrong places in the source, or none.
    func testTextBesideAddressesAndAboveTablesCopiesItsSource() {
        let reply = "Ready.\n\nHoles &amp; pins, see\n[the guide](https://example.com/a.b).\n| Part | Hole |\n|---|---|\n| Lid | M3@12.5mm or M3@12.5mm |\n\nUse M3@12.5mm **pitch** only."
        let shown = ConversationMarkdown.format(reply)
        func markdown(_ start: String, _ end: String) -> String? {
            let text = shown.string as NSString
            let from = text.range(of: start).location
            let to = NSMaxRange(text.range(of: end, range: NSRange(location: from, length: text.length - from)))
            return ConversationMarkdown.markdown(for: NSRange(location: from, length: to - from), in: shown)
        }
        XCTAssertEqual(markdown("Holes", "guide."), "Holes &amp; pins, see\n[the guide](https://example.com/a.b).")
        XCTAssertEqual(markdown("guide", "guide"), "[guide](https://example.com/a.b)")
        XCTAssertEqual(markdown("the guide", "Part\nHole"), "[the guide](https://example.com/a.b).\n| Part | Hole |")
        XCTAssertEqual(markdown("Lid", "M3@12.5mm"), "| Part | Hole |\n|---|---|\n| Lid | M3@12.5mm or M3@12.5mm |")
        XCTAssertEqual(markdown("or M3", "12.5mm"), "or M3@12.5mm")
        XCTAssertEqual(markdown("Use", "M3@12.5mm"), "Use M3@12.5mm")
        XCTAssertEqual(markdown("12.5mm pitch", "pitch"), "12.5mm **pitch**")
    }

    func testRequestsCopyAsPlainText() throws {
        let request = ChatMessage(role: "user", content: "Make the **bracket** thicker.")
        let shown = ConversationText.attributedText(for: request)
        let selection = ConversationCopy(selection: [NSRange(location: 0, length: 20)], in: shown)
        XCTAssertNil(selection.markdown)
        XCTAssertEqual(selection.types, [.string])
        XCTAssertEqual(selection.text, "Make the **bracket**")
        let pasteboard = privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(ConversationCopy(message: request, displayed: shown).write(to: pasteboard))
        let types = try XCTUnwrap(pasteboard.types)
        XCTAssertTrue(types.contains(.string))
        for type in [ConversationCopy.markdownType, .rtf, .html] { XCTAssertFalse(types.contains(type), type.rawValue) }
        XCTAssertEqual(pasteboard.string(forType: .string), request.content)
    }

    func testCopyingAReplyWritesMarkdownAndFormattingWithoutColors() throws {
        let message = ChatMessage(role: "assistant", content: reply)
        let pasteboard = privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(ConversationCopy(message: message, displayed: ConversationText.attributedText(for: message)).write(to: pasteboard))
        let types = try XCTUnwrap(pasteboard.types)
        for type in [NSPasteboard.PasteboardType.string, ConversationCopy.markdownType, .rtf, .html] {
            XCTAssertTrue(types.contains(type), "Missing \(type.rawValue)")
        }
        XCTAssertEqual(pasteboard.string(forType: .string), reply, "Plain text is the markdown.")
        XCTAssertEqual(pasteboard.string(forType: ConversationCopy.markdownType), reply)

        let rtf = try XCTUnwrap(NSAttributedString(rtf: try XCTUnwrap(pasteboard.data(forType: .rtf)), documentAttributes: nil))
        XCTAssertTrue(rtf.string.contains("hinge pin"))
        XCTAssertFalse(rtf.string.contains("**"), "Rich text is formatted, not markdown.")
        rtf.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: rtf.length)) { value, range, _ in
            XCTAssertNil(value, "Text at \(range) keeps a color.")
        }
        let html = try XCTUnwrap(String(data: try XCTUnwrap(pasteboard.data(forType: .html)), encoding: .utf8))
        XCTAssertTrue(html.contains("<table"))
        XCTAssertNil(html.range(of: #"(?<![-\w])color:"#, options: .regularExpression), "HTML text keeps a color.")
        XCTAssertNil(html.range(of: "background-color"))
    }

    func testALongTableCopiesAsOneTable() {
        let rows = (1...24).map { "| Bracket \($0) | \($0) g |" }.joined(separator: "\n")
        let portable = ConversationCopy.portable(ConversationMarkdown.format("| Part | Mass |\n|:--|--:|\n\(rows)"))
        var cells: [NSTextTableBlock] = []
        portable.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: portable.length)) { value, _, _ in
            guard let cell = (value as? NSParagraphStyle)?.textBlocks.last as? NSTextTableBlock else { return }
            if cells.last !== cell { cells.append(cell) }
        }
        XCTAssertEqual(Set(cells.map { ObjectIdentifier($0.table) }).count, 1)
        XCTAssertEqual(cells.map(\.startingRow), (0..<25).flatMap { [$0, $0] })
    }

    func testFormattedCopyUsesPlainStyles() throws {
        let portable = ConversationCopy.portable(ConversationMarkdown.format(reply))
        let all = NSRange(location: 0, length: portable.length)
        for key in [NSAttributedString.Key.foregroundColor, .backgroundColor, .markdownOrigin] {
            portable.enumerateAttribute(key, in: all) { value, _, _ in XCTAssertNil(value, "\(key.rawValue) remains") }
        }
        let code = (portable.string as NSString).range(of: "result = box")
        XCTAssertEqual((portable.attribute(.font, at: code.location, effectiveRange: nil) as? NSFont)?.fontName,
                       NSFont.userFixedPitchFont(ofSize: 11)?.fontName)
        let codeStyle = try XCTUnwrap(portable.attribute(.paragraphStyle, at: code.location, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertTrue(codeStyle.textBlocks.isEmpty, "Code loses its box.")
        let cell = (portable.string as NSString).range(of: "Lid\n12 g")
        let cellStyle = try XCTUnwrap(portable.attribute(.paragraphStyle, at: cell.location, effectiveRange: nil) as? NSParagraphStyle)
        let block = try XCTUnwrap(cellStyle.textBlocks.first as? NSTextTableBlock)
        XCTAssertFalse(block is ConversationTableCell)
        XCTAssertEqual(block.borderColor(for: .minX), .gray)
        let quote = (portable.string as NSString).range(of: "The clearance")
        let quoteStyle = try XCTUnwrap(portable.attribute(.paragraphStyle, at: quote.location, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertGreaterThan(quoteStyle.headIndent, 0, "Quotes are indented.")
        XCTAssertTrue(quoteStyle.textBlocks.isEmpty)
        XCTAssertTrue(ConversationCopy.portable(ConversationMarkdown.format("Above\n\n---\n\nBelow")).string.contains("⸻"))
    }

    /// The markdown for displayed text from the start of `from` to the end of
    /// `to`, searching after `after` when given.
    private func markdown(from start: String, to end: String, after: String? = nil) -> String? {
        let shown = ConversationMarkdown.format(reply)
        let text = shown.string as NSString
        let after = after.map { NSMaxRange(text.range(of: $0)) } ?? 0
        let first = text.range(of: start, range: NSRange(location: after, length: text.length - after))
        let last = text.range(of: end, range: NSRange(location: first.location, length: text.length - first.location))
        XCTAssertNotEqual(first.location, NSNotFound)
        XCTAssertNotEqual(last.location, NSNotFound)
        return ConversationMarkdown.markdown(for: NSRange(location: first.location, length: NSMaxRange(last) - first.location), in: shown)
    }

    private func privatePasteboard() -> NSPasteboard {
        NSPasteboard(name: NSPasteboard.Name("LAD-conversation-copy-\(UUID().uuidString)"))
    }
}
