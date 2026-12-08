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
    func testScrollingOverAMessageScrollsTheConversation() async throws {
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
