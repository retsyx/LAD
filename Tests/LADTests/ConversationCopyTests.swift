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

    /// The parser's places are wrong around all of this text, or missing.
    func testPartsBesideAddressesEscapesAndEntitiesCopyThemselves() {
        let reply = #"Open https://example.com/a?x=1&y=2 then press \*Start\* &amp; wait for R&amp;D. See <https://example.com/z> or **<c@d.co> now**, \[x\] in *one \_name\_ here*."#
        XCTAssertEqual(markdown("then press", in: reply), "then press")
        XCTAssertEqual(markdown("https://example.com/a?x=1&y=2", in: reply), "https://example.com/a?x=1&y=2")
        XCTAssertEqual(markdown("n https://example.com/a?x=1&y=2 t", in: reply), "n https://example.com/a?x=1&y=2 t")
        XCTAssertEqual(markdown("example.com/a", in: reply), "example.com/a")
        XCTAssertEqual(markdown("*Start*", in: reply), #"\*Start\*"#)
        XCTAssertEqual(markdown("Start", in: reply), "Start")
        XCTAssertEqual(markdown("& wait for R", in: reply), "&amp; wait for R")
        XCTAssertEqual(markdown("D. See", in: reply), "D. See")
        XCTAssertEqual(markdown("https://example.com/z or", in: reply), "<https://example.com/z> or")
        XCTAssertEqual(markdown("or c@d.co", in: reply), "or **<c@d.co>**")
        XCTAssertEqual(markdown("ow, [x] in on", in: reply), #"**ow**, \[x\] in *on*"#)
        XCTAssertEqual(markdown("_name_", in: reply), #"*\_name\_*"#)
    }

    func testPartsAfterLineBreaksCopyThemselves() {
        let reply = "First line\\\nsecond **bold** line  \nthird `code` line\n   with *more* text\n\n- Item\\\n    has **detail** here\n  - Nested `x`\\\n    end"
        XCTAssertEqual(markdown("bold", in: reply), "**bold**")
        XCTAssertEqual(markdown("ond bold li", in: reply), "ond **bold** li")
        XCTAssertEqual(markdown("ird code li", in: reply), "ird `code` li")
        XCTAssertEqual(markdown("line\nsecond bo", in: reply), "line\\\nsecond **bo**")
        XCTAssertEqual(markdown("with more te", in: reply), "   with *more* te")
        XCTAssertEqual(markdown("re text", in: reply), "*re* text")
        XCTAssertEqual(markdown("tail", in: reply), "**tail**")
        XCTAssertEqual(markdown("nd", after: "Nested", in: reply), "nd")
    }

    func testNamedLinksCopyWithTheirAddress() {
        let reply = "See [the guide][g] and **[one][g]** more.\n\n[g]: https://example.com/g"
        XCTAssertEqual(markdown("guide and", in: reply), "[guide](https://example.com/g) and")
        XCTAssertEqual(markdown("the guide and one mo", in: reply), "[the guide](https://example.com/g) and **[one](https://example.com/g)** mo")
    }

    func testTextTheSourceDoesNotShowCopiesAsShown() {
        // The parser misreads the emphasis, so the marks don't lead to the text.
        let reply = "Before **it**.\n\n**`X` *~ a:b* Y** and **more**\n\nNext **one**."
        let shown = ConversationMarkdown.format(reply).string
        XCTAssertEqual(shown, "Before it.\n\nX *~ a:b Y* and more\n\nNext one.")
        XCTAssertEqual(markdown("a:b Y* and mo", in: reply), "a:b Y* and mo")
        XCTAssertEqual(markdown(shown, in: reply), "Before **it**.\n\nX *~ a:b Y* and more\n\nNext **one**.")
    }

    func testMarksAreBesideTheTextTheyFormat() {
        let reply = "Some **bold text** and *a \\*starred\\* word*."
        XCTAssertEqual(markdown("me bold ", in: reply), "me **bold** ")
        XCTAssertEqual(markdown(" text and", in: reply), " **text** and")
        XCTAssertEqual(markdown(" ", after: "bold", in: reply), " ")
    }

    func testPartsOfDeepListsDoNotCopyAsCode() {
        let reply = "- a\n  - b\n    - c **d**\n\n      more\n    - e"
        XCTAssertEqual(markdown("c d", in: reply), "- c **d**")
        XCTAssertEqual(markdown("d\n\nmore\n\t▪\te", in: reply), "**d**\n\nmore\n- e")
        XCTAssertEqual(markdown("b\n\t▪\tc", in: reply), "  - b\n    - c", "Less indentation is no code.")
    }

    /// Any part of any message, copied and shown again, is the text selected.
    func testCopiedPartsShowWhatWasSelected() {
        var random = SeededRandom(state: 80)
        for number in 0..<150 {
            let message = CopiedMessage.make(using: &random)
            let shown = ConversationMarkdown.format(message), text = shown.string as NSString
            shown.enumerateAttribute(.markdownOrigin, in: NSRange(location: 0, length: text.length)) { value, range, _ in
                guard let origin = value as? MarkdownOrigin, origin.places.isEmpty else { return }
                XCTFail("\(text.substring(with: range).debugDescription) wasn't found in \(message.debugDescription)")
            }
            for _ in 0..<12 {
                let first = Int.random(in: 0..<text.length, using: &random), length = Int.random(in: 1...60, using: &random)
                let range = text.rangeOfComposedCharacterSequences(for: NSRange(location: first, length: min(length, text.length - first)))
                let selected = text.substring(with: range), copy = ConversationMarkdown.markdown(for: range, in: shown) ?? ""
                // Code copies as shown.
                guard copy != selected else { continue }
                XCTAssertEqual(CopiedMessage.words(ConversationMarkdown.format(copy).string), CopiedMessage.words(selected),
                               "Message \(number): \(selected.debugDescription) copied as \(copy.debugDescription) from \(message.debugDescription)")
            }
        }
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

    /// The markdown for displayed text of a reply, after `after` when given.
    private func markdown(_ part: String, after: String? = nil, in reply: String) -> String? {
        let shown = ConversationMarkdown.format(reply), text = shown.string as NSString
        let start = after.map { NSMaxRange(text.range(of: $0)) } ?? 0
        let range = text.range(of: part, range: NSRange(location: start, length: text.length - start))
        guard range.location != NSNotFound else { XCTFail("\(part) isn't shown in \(text)"); return nil }
        return ConversationMarkdown.markdown(for: range, in: shown)
    }

    private func privatePasteboard() -> NSPasteboard {
        NSPasteboard(name: NSPasteboard.Name("LAD-conversation-copy-\(UUID().uuidString)"))
    }
}

private struct SeededRandom: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

/// Messages of the markdown whose places the parser gets wrong.
private enum CopiedMessage {
    private static let parts = [
        "the", "hinge pin", "2 mm", "éclair", "e\u{308}x", "🙂", "👩‍🔧", "𝒳", "中文", "שלום", "مرحبا", "½", "\\*", "\\_raw\\_", "&amp;", "&lt;b&gt;", "&copy;",
        "&#x1F600;", "\\[x\\]", "a\\*b", "R&amp;D", "https://example.com/a?x=1&y=2", "www.example.com", "a.b@example.com", "M3@12.5mm", "&foo;", "`a\\*b`",
        "`&amp;`", "`` a`b ``", "![alt text](http://i.co/a.png)", "[a **b** c](http://u.co/a_b \"T\")", "**bold**", "*even so*", "***both** of these*",
        "**a *b* \\* c**", "~~gone~~", "[the guide](https://example.com/b)", "<https://example.com/z>"
    ]

    private static func line(using random: inout SeededRandom) -> String {
        (0..<Int.random(in: 1...6, using: &random)).map { _ in parts.randomElement(using: &random)! }.joined(separator: " ")
    }

    private static func lines(first: String, rest: String, using random: inout SeededRandom) -> String {
        var text = first + line(using: &random)
        for _ in 0..<Int.random(in: 0...2, using: &random) {
            // An address takes a backslash after it.
            text += " end" + ["\n", "  \n", "\\\n"].randomElement(using: &random)! + rest + ["", "", " "].randomElement(using: &random)! + line(using: &random)
        }
        return text
    }

    static func make(using random: inout SeededRandom) -> String {
        (0..<Int.random(in: 1...4, using: &random)).map { _ in
            switch Int.random(in: 0..<5, using: &random) {
            case 0: return "- " + lines(first: "", rest: "  ", using: &random) + "\n  - " + lines(first: "", rest: "    ", using: &random)
            case 1: return "1. " + lines(first: "", rest: "   ", using: &random) + "\n2. " + line(using: &random)
            case 2: return lines(first: "> ", rest: "> ", using: &random)
            case 3: return "## " + line(using: &random)
            default: return lines(first: "", rest: "", using: &random)
            }
        }.joined(separator: "\n\n")
    }

    /// Displayed words, without the list markers a whole line copies with it.
    static func words(_ text: String) -> [Substring] {
        text.replacingOccurrences(of: #"\n\t([•◦▪☑]|\d\.?)$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(^|\n)\t*([•◦▪☑]|\d?\.)?[\t ]"#, with: "\n", options: .regularExpression)
            .split { $0 == " " || $0 == "\n" || $0 == "\t" }
    }
}
