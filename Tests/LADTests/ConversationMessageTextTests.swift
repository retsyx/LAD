import AppKit
import SwiftUI
import XCTest
@testable import LAD

final class ConversationMessageTextTests: XCTestCase {
    /// Messages without markdown keep the size and line breaks they had as
    /// SwiftUI text.
    @MainActor
    func testPlainTextTakesTheSizeOfSwiftUIText() {
        let samples = [
            "Design a mounting bracket with two holes.",
            "I moved the hinge pin 1.5 mm outward so the lid clears the base through its full swing, and thickened the lid walls to 2 mm.\nThe snap tabs keep their original 0.3 mm interference fit.\n\nPath check: /Users/example/Designs/enclosure_v2_final.step was imported unchanged.",
            "Unicode — émoji 🙂 and 中文 mixed with numbers 12.5 mm × 3",
            "One\n\n\nTwo after two blank lines",
            "",
        ]
        for sample in samples {
            for role in ["assistant", "user"] {
                let swiftUI = NSHostingView(rootView: Text(sample).font(.system(size: 12)).lineSpacing(5).textSelection(.enabled)
                    .frame(width: 440, alignment: .leading))
                let message = NSHostingView(rootView: ConversationMessageText(text: ConversationText.attributedText(
                    for: ChatMessage(role: role, content: sample))).frame(width: 440, alignment: .leading))
                XCTAssertEqual(message.fittingSize, swiftUI.fittingSize, "\(role): \(sample.debugDescription)")
            }
        }
    }

    @MainActor
    func testTextWrapsAtTheWidthItIsPlacedAt() throws {
        let view = ConversationTextView()
        view.show(ConversationText.plain(String(repeating: "The enclosure keeps its wall thickness. ", count: 8)))
        let narrow = view.size(fitting: 300), wide = view.size(fitting: 480)
        XCTAssertGreaterThan(narrow.height, wide.height)
        // SwiftUI asks about several widths before placing the text.
        _ = view.size(fitting: 200)
        view.setFrameSize(narrow)
        XCTAssertEqual(view.textContainer?.size.width, 300)
        let manager = try XCTUnwrap(view.layoutManager), container = try XCTUnwrap(view.textContainer)
        manager.ensureLayout(for: container)
        XCTAssertEqual(ceil(manager.usedRect(for: container).maxY), narrow.height)
        XCTAssertLessThanOrEqual(narrow.width, 300, "The text is as wide as its longest line.")
    }

    /// AppKit's time to lay out the lines of a text block in a view grows
    /// with their number, not with its square.
    @MainActor
    func testLayoutTimeGrowsWithTheText() {
        func time(_ markdown: String) -> Double {
            let text = ConversationMarkdown.format(markdown)
            let host = NSHostingView(rootView: ConversationMessageText(text: text).frame(width: 300, alignment: .leading))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
        }
        _ = time("```\nx\n```")
        for (name, piece, fence) in [("code", "x\n", "```\n"), ("a quote", "> x\n", "")] {
            func message(_ lines: Int) -> String { fence + String(repeating: piece, count: lines) + fence }
            let short = time(message(500)), long = time(message(4_000))
            XCTAssertLessThan(long, 2 * 8 * short, "\(name): \(short) s for 500 lines and \(long) s for 4,000")
        }
    }

    @MainActor
    func testGrowingMessageIsMeasuredAgain() {
        let host = NSHostingView(rootView: ConversationMessageText(text: ConversationText.plain("Checking the hinge."))
            .frame(width: 300, alignment: .leading))
        let short = host.fittingSize
        host.rootView = ConversationMessageText(text: ConversationMarkdown.format("Checking the hinge.\n\n- Clearance\n- Interference"))
            .frame(width: 300, alignment: .leading)
        XCTAssertGreaterThan(host.fittingSize.height, short.height + 40)
    }

    /// Selections and found text cover each line's text from the top to the
    /// bottom of its font, without the line spacing below it or the empty
    /// space after it, as in SwiftUI text.
    @MainActor
    func testHighlightsCoverOnlyTheTextOnEachLine() throws {
        let view = ConversationTextView()
        view.show(ConversationText.plain("First line of text\nSecond"))
        view.setFrameSize(view.size(fitting: 300))
        let manager = try XCTUnwrap(view.layoutManager as? ConversationLayoutManager)
        let container = try XCTUnwrap(view.textContainer)
        manager.ensureLayout(for: container)
        let rects = manager.highlightRects(for: NSRange(location: 6, length: 15))
        XCTAssertEqual(rects.count, 2)
        let font = ConversationText.font
        XCTAssertEqual(rects[0].height, font.ascender - font.descender, accuracy: 0.01)
        XCTAssertEqual(rects[1].height, rects[0].height, accuracy: 0.01)
        XCTAssertLessThan(rects[0].maxY, manager.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil).maxY - ConversationText.lineSpacing)
        XCTAssertEqual(rects[0].minX, manager.location(forGlyphAt: 6).x, accuracy: 0.01)
        XCTAssertEqual(rects[0].maxX, manager.lineFragmentUsedRect(forGlyphAt: 0, effectiveRange: nil).maxX, accuracy: 0.01,
                       "A selection through a line's end stops at its text.")
    }

    @MainActor
    func testMessageTextIsReadOnlyStaticText() throws {
        let view = ConversationTextView()
        view.show(ConversationMarkdown.format("A **reply** with [a link](https://example.com)."))
        XCTAssertFalse(view.isEditable)
        XCTAssertTrue(view.isSelectable)
        XCTAssertEqual(view.accessibilityRole(), .staticText)
        XCTAssertTrue(view.registeredDraggedTypes.isEmpty, "Files dropped on a message reach the conversation.")
        XCTAssertFalse(view.usesFindBar)

        guard !NSScreen.screens.isEmpty else { throw XCTSkip("Focus needs a window server.") }
        let other = ConversationTextView()
        other.show(ConversationText.plain("Another message"))
        let stack = NSStackView(views: [view, other])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = stack
        defer { window.close() }
        XCTAssertTrue(window.makeFirstResponder(view))
        view.setSelectedRange(NSRange(location: 2, length: 5))
        XCTAssertTrue(window.makeFirstResponder(other))
        XCTAssertEqual(view.selectedRange().length, 0, "One message shows a selection at a time.")
    }

    @MainActor
    func testContextMenuLeavesOutSpellingAndSubstitutions() throws {
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("A context menu needs a window.") }
        let view = ConversationTextView()
        view.show(ConversationText.plain("A reply to look up."))
        view.setFrameSize(view.size(fitting: 300))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        defer { window.close() }
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: view.convert(NSPoint(x: 5, y: 5), to: nil),
                                                     modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                     eventNumber: 0, clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(view.menu(for: event))
        func actions(_ menu: NSMenu) -> [String] {
            menu.items.flatMap { item in (item.action.map { [NSStringFromSelector($0)] } ?? []) + (item.submenu.map(actions) ?? []) }
        }
        let all = actions(menu)
        XCTAssertTrue(all.contains("copy:"))
        for hidden in ["showGuessPanel:", "toggleContinuousSpellChecking:", "orderFrontSubstitutionsPanel:", "toggleAutomaticQuoteSubstitution:"] {
            XCTAssertFalse(all.contains(hidden), hidden)
        }
        XCTAssertFalse(menu.items.first?.isSeparatorItem ?? true)
        XCTAssertFalse(menu.items.last?.isSeparatorItem ?? true)
        XCTAssertFalse(zip(menu.items, menu.items.dropFirst()).contains { $0.isSeparatorItem && $1.isSeparatorItem })
    }

    @MainActor
    func testCopyingSelectedTextCopiesItsMarkdown() throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("LAD-selection-copy-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let reply = ConversationTextView()
        reply.show(ConversationMarkdown.format("Use **two** holes.\n\n- Fillet the edges"))
        XCTAssertEqual(reply.writablePasteboardTypes, [.string, ConversationCopy.markdownType, .rtf, .html])
        reply.setSelectedRange((reply.string as NSString).range(of: "two holes"))
        XCTAssertTrue(reply.writeSelection(to: pasteboard, types: reply.writablePasteboardTypes))
        XCTAssertEqual(pasteboard.string(forType: .string), "**two** holes")
        XCTAssertEqual(pasteboard.string(forType: ConversationCopy.markdownType), "**two** holes")
        XCTAssertNotNil(pasteboard.data(forType: .rtf))
        reply.setSelectedRange((reply.string as NSString).range(of: "Fillet the edges"))
        XCTAssertTrue(reply.writeSelection(to: pasteboard, types: reply.writablePasteboardTypes))
        XCTAssertEqual(pasteboard.string(forType: .string), "- Fillet the edges")

        let request = ConversationTextView()
        request.show(ConversationText.plain("Make it **thicker**"))
        XCTAssertEqual(request.writablePasteboardTypes, [.string])
        request.setSelectedRange(NSRange(location: 8, length: 11))
        XCTAssertTrue(request.writeSelection(to: pasteboard, types: request.writablePasteboardTypes))
        XCTAssertEqual(pasteboard.string(forType: .string), "**thicker**")
        XCTAssertNil(pasteboard.data(forType: .rtf), "Requests copy as plain text.")
    }

    @MainActor
    func testScrollingOverAMessageScrollsTheConversation() async throws {
        TestScreen.hold()
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("Scrolling needs a window server.") }
        let messages = (0..<30).map { ConversationText.plain("Message \($0): the enclosure keeps its wall thickness and fillet radius.") }
        let host = NSHostingView(rootView: ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                ForEach(messages.indices, id: \.self) { ConversationMessageText(text: messages[$0]) }
            }.padding(20)
        }.frame(width: 360, height: 400))
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 360, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let scroll = try XCTUnwrap(descendants(host).compactMap { $0 as? NSScrollView }.first)
        let text = try XCTUnwrap(descendants(host).compactMap { $0 as? ConversationTextView }.first)
        let start = scroll.contentView.bounds.origin.y
        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -120, wheel2: 0, wheel3: 0))
        text.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))
        let deadline = ContinuousClock.now + .seconds(2)
        while scroll.contentView.bounds.origin.y == start, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotEqual(scroll.contentView.bounds.origin.y, start)
    }
}
