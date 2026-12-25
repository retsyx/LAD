import AppKit
import SwiftUI
import XCTest
@testable import LAD

/// The conversation draws only the messages near what its pane shows, and
/// looks, scrolls, copies and reads aloud as if it drew them all.
final class ConversationMessagesTests: XCTestCase {
    // MARK: Runs and heights

    func testMessagesAreDrawnInRunsThatStayAsTheConversationGrows() {
        let messages = (0..<11).map { ChatMessage(role: "assistant", content: "Step \($0).") }
        let runs = ConversationRun.runs(of: messages)
        XCTAssertEqual(runs.map(\.messages.count), [4, 4, 3])
        XCTAssertEqual(runs.flatMap(\.messages), messages)
        XCTAssertTrue(runs.allSatisfy(\.isMeasured))
        let longer = ConversationRun.runs(of: messages + [ChatMessage(role: "user", content: "Go on."), ChatMessage(role: "assistant", content: "Done.")])
        XCTAssertEqual(longer.map(\.id).prefix(3), runs.map(\.id)[...], "Messages arriving leave earlier ones in their runs.")
        XCTAssertEqual(longer.map(\.messages.count), [4, 4, 4, 1])

        // What the user can open, or the library names, has no height of its own here.
        let source = SourceAttachment(name: "lid.scad", path: "/tmp/lid.scad", content: "cube(1);", sha256: "")
        let mixed = ConversationRun.runs(of: [messages[0], ChatMessage(role: "user", content: "Use this.", attachments: [source]), messages[1],
                                              ChatMessage(role: "assistant", content: "Kept.", libraryDocumentIDs: [UUID()]), messages[2], messages[3]])
        XCTAssertEqual(mixed.map(\.messages.count), [1, 1, 1, 1, 2])
        XCTAssertEqual(mixed.map(\.isMeasured), [true, false, true, false, true])
        // Nor have images the user can scroll through.
        let images = ConversationRun.runs(of: (1...3).map { ChatMessage(role: "user", content: "Like this.", attachments: Self.images($0)) })
        XCTAssertEqual(images.map(\.messages.count), [2, 1])
        XCTAssertEqual(images.map(\.isMeasured), [true, false])
    }

    /// A message left out takes the room it takes drawn, for every kind of
    /// message whose height is known without drawing it.
    @MainActor
    func testAMessagesRoomIsItsDrawnSize() throws {
        let preferences = TestPreferences(codex: "/missing/codex")
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: FileManager.default.temporaryDirectory), python: "/missing/python",
                             defaults: preferences.defaults)
        let revision = ProjectRevision(model: ModelSpec(title: "Lid", summary: "A lid", units: "mm", script: "result = None"), name: "Hinge rework")
        state.revisions = [revision]
        func demonstrations(_ count: Int) -> [ProjectDemonstration] {
            (0..<count).map { ProjectDemonstration(title: "Hinge \($0)", revisionID: revision.id, scriptedAspects: [],
                                                   steps: [ProjectDemonstrationStep(caption: "Open.", transition: 0, hold: 1)]) }
        }
        let messages = [
            ChatMessage(role: "user", content: "Round it.", originRevisionID: revision.id),
            ChatMessage(role: "user", content: String(repeating: "Round the lid's corners, and keep its wall. ", count: 9)),
            ChatMessage(role: "user", content: ""),
            ChatMessage(role: "system", content: "The finished design was saved."),
            ChatMessage(role: "assistant", content: "Checking the hinge.", phase: "commentary"),
            ChatMessage(role: "assistant", content: Self.answer(1), phase: "final_answer"),
            ChatMessage(role: "assistant", content: Self.answer(2), phase: "final_answer", demonstrations: demonstrations(1)),
            ChatMessage(role: "assistant", content: "Two views.", phase: "response", demonstrations: demonstrations(2)),
            ChatMessage(role: "assistant", content: "Five views.", phase: "response", demonstrations: demonstrations(5)),
            ChatMessage(role: "user", content: "Like this.", attachments: Self.images(1)),
            ChatMessage(role: "assistant", content: "Before and after.", attachments: Self.images(2), phase: "response", demonstrations: demonstrations(1)),
        ]
        let texts = ConversationTexts()
        texts.show(messages)
        for width: CGFloat in [300, 358, 381.5, 480] {
            for message in messages {
                XCTAssertTrue(ConversationRun.isMeasured(message))
                let row = ConversationMessageRow(state: state, message: message, text: texts.text(for: message), onPreview: { _ in },
                                                 onRevealLibraryDocument: { _ in })
                let drawn = NSHostingController(rootView: row).sizeThatFits(in: CGSize(width: width, height: 10_000))
                let room = ConversationRun(messages: [message], isMeasured: true).size(texts: texts, conversationWidth: width)
                XCTAssertEqual(room.height, drawn.height, accuracy: 0.01, "“\(message.content.prefix(20))” \(width) points wide")
                XCTAssertEqual(room.width, drawn.width, accuracy: 0.01, "“\(message.content.prefix(20))” \(width) points wide")
            }
            // A run stacks its messages as the conversation does.
            let run = ConversationRun(messages: Array(messages.prefix(4)), isMeasured: true)
            let sizes = run.messages.map { ConversationRun(messages: [$0], isMeasured: true).size(texts: texts, conversationWidth: width) }
            let size = run.size(texts: texts, conversationWidth: width)
            XCTAssertEqual(size.height, sizes.map(\.height).reduce(0, +) + 3 * 24, accuracy: 0.01)
            XCTAssertEqual(size.width, sizes.map(\.width).max())
        }
    }

    /// Each message is laid out once to measure it at a width, whatever asks
    /// how often, and again only when its text changes.
    func testEachMessageIsMeasuredOnceForAWidth() {
        var messages = (0..<60).map { ChatMessage(role: $0.isMultiple(of: 5) ? "user" : "assistant", content: Self.answer($0)) }
        let texts = ConversationTexts()
        func ask(_ width: CGFloat) -> [CGSize] { messages.map { texts.size(of: $0.id, conversationWidth: width) } }
        texts.show(messages)
        XCTAssertEqual(texts.measuredCount, 0)
        let wide = ask(400)
        XCTAssertEqual(texts.measuredCount, 60)
        XCTAssertEqual(wide, messages.map { message in
            let width: CGFloat = message.role == "user" ? 374 : 400
            return ConversationTextLayout(texts.text(for: message), width: width).size(width: width)
        }, "A message is measured at the width its text has.")
        for _ in 0..<3 { texts.show(messages); XCTAssertEqual(ask(400), wide) }
        XCTAssertEqual(texts.measuredCount, 60)

        // While its width changes, a pane also asks about its least and greatest.
        for step in 1...20 {
            for width in [300, 480, 400 - CGFloat(step)] { _ = ask(width) }
        }
        XCTAssertEqual(texts.measuredCount, 60 + 2 * 60 + 20 * 60, "Widths asked about again are still known.")

        let before = texts.measuredCount
        messages[59].content += " One more line."
        messages.append(ChatMessage(role: "assistant", content: "Done."))
        texts.show(messages)
        _ = ask(380)
        XCTAssertEqual(texts.measuredCount, before + 2, "Only what changed is measured.")
        XCTAssertEqual(ask(0), messages.map { _ in .zero }, "A pane without room measures nothing.")
        XCTAssertEqual(texts.measuredCount, before + 2)
    }

    // MARK: Window

    /// However long the conversation is, only the messages near what the
    /// pane shows are drawn, and all of those it shows are, as soon as it is
    /// scrolled there and without waiting for a later turn.
    @MainActor
    func testOnlyMessagesNearThePaneAreDrawnAndNoneItShowsIsMissing() async throws {
        TestScreen.hold()
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.state.messages = Self.conversation(400)
        try await fixture.wait("The conversation opens at its end.") { fixture.distanceFromEnd < 20.5 && fixture.documentHeight > 50_000 }
        await fixture.settle(for: .milliseconds(400))
        XCTAssertLessThan(fixture.distanceFromEnd, 20.5)
        XCTAssertLessThan(fixture.drawn.count, 60, "Few of the 400 messages are drawn.")
        try fixture.assertPaneShowsItsMessages("At the end")
        for place: CGFloat in [0, 0.5, 0.25, 0.9, 0.1] {
            fixture.scroll(to: place * fixture.documentHeight)
            fixture.layOut()
            try fixture.assertPaneShowsItsMessages("\(Int(place * 100))% down")
            await fixture.settle(for: .milliseconds(50))
            XCTAssertLessThan(fixture.drawn.count, 60)
            try fixture.assertPaneShowsItsMessages("\(Int(place * 100))% down, later")
        }
    }

    /// A new status, or a message arriving, updates no other message.
    @MainActor
    func testAStatusOrANewMessageUpdatesNoOtherMessage() async throws {
        TestScreen.hold()
        let fixture = try Fixture()
        defer { fixture.close() }
        let state = fixture.state
        state.messages = Self.conversation(40)
        state.isWorking = true
        try await fixture.wait("The conversation shows its end.") { fixture.distanceFromEnd < 20.5 && fixture.documentHeight > 2_000 }
        await fixture.settle(for: .milliseconds(400))
        // Updating a message gives its text view the message's own report again.
        var kept = 0
        let drawn = fixture.drawn
        XCTAssertGreaterThan(drawn.count, 3)
        for text in drawn { text.onFocus = { _ in kept += 1 } }
        func updated() -> Int {
            kept = 0
            for text in drawn { text.onFocus?(false) }
            return drawn.count - kept
        }
        XCTAssertEqual(updated(), 0)
        for step in 0..<5 {
            state.activity = "Checking \(step)…"
            await fixture.settle()
        }
        XCTAssertEqual(updated(), 0, "A status updates no message.")
        state.messages.append(ChatMessage(role: "assistant", content: "The hinge", phase: "commentary"))
        await fixture.settle(for: .milliseconds(50))
        for word in ["clears", "the", "frame."] {
            state.messages[40].content += " " + word
            await fixture.settle()
        }
        XCTAssertEqual(updated(), 0, "A message written as it arrives updates no other.")
        XCTAssertEqual(fixture.drawn.filter { $0.string == "The hinge clears the frame." }.count, 1)
        state.isWorking = false
    }

    /// A message with code that an agent writes while it works shows the code
    /// in its box, as an answer does, and copies as the agent wrote it.
    @MainActor
    func testAProgressMessageShowsItsCode() async throws {
        TestScreen.hold()
        let content = "The bore was wrong. I now use:\n\n```python\nwall = 2.4\n```\n\nNext I check the holes."
        let item = ["id": "code", "type": "agent_message", "phase": "commentary", "text": content]
        let event = String(decoding: try JSONSerialization.data(withJSONObject: ["type": "item.completed", "item": item]), as: UTF8.self)
        let codex = try FakeCodex(body: "printf '%s\\n' '\(event)'\n/bin/sleep 60")
        defer { codex.remove() }
        let fixture = try Fixture(codex: codex.executable.path, python: "/usr/bin/true")
        defer { fixture.close() }
        try await fixture.wait("The fixture's own request ended.") { !fixture.state.isWorking }
        fixture.state.prompt = "Check the bore."
        fixture.state.submit()
        let shown = ConversationText.attributedText(for: ChatMessage(role: "assistant", content: content)).string
        try await fixture.wait("The message shows.", seconds: 60) { fixture.drawn.contains { $0.string == shown } }
        XCTAssertNil(fixture.state.error)
        await fixture.settle(for: .milliseconds(300))
        let text = try XCTUnwrap(fixture.drawn.first { $0.string == shown })
        for scale: CGFloat in [1, 2] {
            let color = try fixture.colors(scale: scale)
            /// Whether the message's right half, beyond its short lines, has a color beside a line.
            func isFilled(_ color: (CGPoint) -> [Int], _ line: String, with expected: [Int]) throws -> Bool {
                let layout = try XCTUnwrap(text.layoutManager), container = try XCTUnwrap(text.textContainer)
                let range = layout.glyphRange(forCharacterRange: (text.string as NSString).range(of: line), actualCharacterRange: nil)
                let row = fixture.host.convert(layout.boundingRect(forGlyphRange: range, in: container), from: text)
                let all = fixture.host.convert(text.bounds, from: text)
                return stride(from: all.midX + 40, to: all.maxX - 12, by: 7).allSatisfy { x in
                    zip(color(CGPoint(x: x, y: row.midY)), expected).allSatisfy { abs($0 - $1) <= 3 }
                }
            }
            let panel = fixture.components(NSColor(Palette.panel)), box = panel.map { Int((Double($0) + Double(255 - $0) * 0.07).rounded()) }
            XCTAssertTrue(try isFilled(color, "wall = 2.4", with: box), "The code has its box at \(scale)x.")
            XCTAssertTrue(try isFilled(color, "The bore was wrong", with: panel), "The text before it has none at \(scale)x.")
            XCTAssertTrue(try isFilled(color, "Next I check", with: panel), "The text after it has none at \(scale)x.")
        }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("LADTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        text.selectAll(nil)
        XCTAssertTrue(text.writeSelection(to: pasteboard, types: text.writablePasteboardTypes))
        XCTAssertEqual(pasteboard.string(forType: .string), content)
        XCTAssertEqual(fixture.state.messages.last?.content, content)
    }

    /// A status looks only at the messages near the pane, however many
    /// thousands the agent has written.
    @MainActor
    func testAStatusTakesNoLongerInALongConversation() async throws {
        TestScreen.hold()
        func time(_ count: Int) async throws -> Double {
            let fixture = try Fixture()
            defer { fixture.close() }
            fixture.state.messages = (0..<count).map { ChatMessage(role: "assistant", content: "Update \($0) checks the hinge.", phase: "commentary") }
            fixture.state.isWorking = true
            defer { fixture.state.isWorking = false }
            try await fixture.wait("The conversation shows its end.", seconds: 30) {
                fixture.distanceFromEnd < 20.5 && fixture.documentHeight > CGFloat(count) * 50
            }
            await fixture.settle(for: .milliseconds(400))
            // The least of the main thread's own time, to which other work on
            // the Mac adds little.
            var least = Double.infinity
            for step in 0..<15 {
                let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                fixture.state.activity = "Checking \(step)…"
                fixture.layOut()
                await Task.yield()
                fixture.layOut()
                least = min(least, Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6)
                await fixture.settle(for: .milliseconds(5))
            }
            return least
        }
        let short = try await time(100), long = try await time(5_000)
        XCTAssertLessThan(long, short * 2, "Milliseconds for a status with 5,000 messages and with 100.")
    }

    /// A message with the keyboard, as after selecting its text, stays drawn
    /// wherever the conversation scrolls, so its selection still copies.
    @MainActor
    func testASelectionSurvivesScrollingFarAway() async throws {
        TestScreen.hold()
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.state.messages = Self.conversation(200)
        try await fixture.wait("The conversation shows its end.") { fixture.distanceFromEnd < 20.5 && fixture.documentHeight > 20_000 }
        fixture.scroll(to: 0)
        await fixture.settle(for: .milliseconds(200))
        let text = try XCTUnwrap(fixture.drawn.first { $0.string.contains("Update 2 ") })
        XCTAssertTrue(fixture.window.makeFirstResponder(text))
        let selection = (text.string as NSString).range(of: "clears the frame")
        text.setSelectedRange(selection)
        await fixture.settle(for: .milliseconds(100))
        fixture.scroll(to: fixture.documentHeight)
        await fixture.settle(for: .milliseconds(200))
        XCTAssertTrue(text.window === fixture.window, "The message with the selection is still drawn.")
        XCTAssertTrue(fixture.window.firstResponder === text)
        XCTAssertEqual(text.selectedRange(), selection)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("LADTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(text.writeSelection(to: pasteboard, types: text.writablePasteboardTypes))
        XCTAssertEqual(pasteboard.string(forType: .string), "clears the frame")
        fixture.scroll(to: 0)
        await fixture.settle(for: .milliseconds(100))
        XCTAssertEqual(text.selectedRange(), selection)

        fixture.scroll(to: fixture.documentHeight)
        await fixture.settle(for: .milliseconds(100))
        XCTAssertTrue(fixture.window.makeFirstResponder(nil))
        try await fixture.wait("Without the keyboard the message is left out.") { text.window == nil }
    }

    /// Search reaches a match in a message far away that was never drawn,
    /// marks it and shows it, and a message to show scrolls to its top.
    @MainActor
    func testScrollingReachesMessagesNeverDrawn() async throws {
        TestScreen.hold()
        let fixture = try Fixture()
        defer { fixture.close() }
        let state = fixture.state
        var messages = Self.conversation(300)
        // The third is far down a message taller than the pane.
        for place in [30, 150, 211] {
            let filler = "The enclosure keeps its wall thickness. "
            messages[place].content = String(repeating: filler, count: place == 211 ? 100 : 3) + "Zirconia. " + String(repeating: filler, count: 9)
        }
        let demonstrated = messages[90].id
        messages[90] = ChatMessage(id: demonstrated, role: "assistant", content: "The hinge opens.", phase: "response",
                                   demonstrations: [ProjectDemonstration(title: "Hinge", revisionID: UUID(), scriptedAspects: [],
                                                                         steps: [ProjectDemonstrationStep(caption: "Open.", transition: 0, hold: 1)])])
        state.messages = messages
        try await fixture.wait("The conversation shows its end.") { fixture.distanceFromEnd < 20.5 && fixture.documentHeight > 30_000 }
        XCTAssertFalse(fixture.drawn.contains { $0.string.contains("Zirconia") })

        fixture.search.show()
        fixture.search.query = "zirconia"
        /// Waits until the pane shows the current match of a message, whole and marked.
        func waitForMatch(in place: Int, _ what: String) async throws {
            let shown = ConversationText.attributedText(for: messages[place]).string
            try await fixture.wait(what) {
                guard let text = fixture.drawn.first(where: { $0.string == shown }), let layout = text.layoutManager else { return false }
                let range = (text.string as NSString).range(of: "Zirconia")
                let line = layout.boundingRect(forGlyphRange: layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil),
                                               in: text.textContainer!)
                let color = layout.temporaryAttribute(.backgroundColor, atCharacterIndex: range.location, effectiveRange: nil) as? NSColor
                return color == NSColor(Palette.accent) && fixture.pane.contains(fixture.host.convert(line, from: text))
            }
        }
        try await waitForMatch(in: 30, "Search shows its first match.")
        XCTAssertEqual(fixture.search.matchCount, 3)
        fixture.search.step(forward: false)
        try await waitForMatch(in: 211, "Search shows its last match, far down a tall message.")
        fixture.search.step(forward: false)
        try await waitForMatch(in: 150, "Search shows the match between.")
        fixture.search.hide()
        await fixture.settle(for: .milliseconds(100))

        fixture.scroll(to: fixture.documentHeight)
        await fixture.settle(for: .milliseconds(100))
        state.revealDemonstrationResponse(messageID: demonstrated)
        try await fixture.wait("Showing a response scrolls to its top.") {
            guard let text = fixture.drawn.first(where: { $0.string == "The hinge opens." }) else { return false }
            return abs(fixture.host.convert(text.bounds, from: text).minY - fixture.pane.minY - 30) < 1
        }
    }

    /// Accessibility reads every message, drawn or not.
    @MainActor
    func testAccessibilityReadsEveryMessage() async throws {
        TestScreen.hold()
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.state.messages = Self.conversation(300)
        try await fixture.wait("The conversation shows its end.") { fixture.distanceFromEnd < 20.5 && fixture.documentHeight > 30_000 }
        await fixture.settle(for: .milliseconds(200))
        XCTAssertLessThan(fixture.drawn.count, 45, "Most of the messages are not drawn.")
        // SwiftUI describes its views once something reads them aloud.
        NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: NSNumber(value: true), with: "AXEnhancedUserInterface")
        try await fixture.wait("The window is described.") { !Self.accessibilityTexts(fixture.host).isEmpty }
        let read = Self.accessibilityTexts(fixture.host)
        for message in fixture.state.messages {
            let shown = ConversationText.attributedText(for: message).string
            XCTAssertEqual(read.filter { $0 == shown }.count, 1, "“\(shown.prefix(30))” is read once.")
        }
    }

    /// An attached file the user opened stays open while the conversation is elsewhere.
    @MainActor
    func testAnOpenedFileStaysOpenFarAway() async throws {
        TestScreen.hold()
        let fixture = try Fixture()
        defer { fixture.close() }
        var messages = Self.conversation(120)
        messages[1].attachments = [SourceAttachment(name: "lid.scad", path: "/tmp/lid.scad", content: "cube(1);", sha256: "")]
        fixture.state.messages = messages
        try await fixture.wait("The conversation shows its end.") { fixture.distanceFromEnd < 20.5 && fixture.documentHeight > 10_000 }
        let text = try XCTUnwrap(fixture.drawn.first { $0.string == ConversationText.attributedText(for: messages[1]).string },
                                 "A message with an attached file stays drawn.")
        fixture.scroll(to: 0)
        await fixture.settle(for: .milliseconds(100))
        XCTAssertTrue(text.window === fixture.window)
        fixture.scroll(to: fixture.documentHeight)
        await fixture.settle(for: .milliseconds(100))
        XCTAssertTrue(text.window === fixture.window, "Scrolling makes it no new view, which would close the file.")
    }

    // MARK: Fixture

    private static func answer(_ number: Int) -> String {
        """
        ## Version \(number)

        The lid has **\(number) latches** and a `2.4 mm` wall, which the [guide](https://example.com) allows for every material listed below.

        | Part | Material | Notes |
        | --- | :---: | --- |
        | Lid | PETG | Snap latches on both long sides |
        | Gasket | TPU | Compresses by about 25% |

        1. Print the lid upside down.
           - It should need no supports.
        2. Fit the gasket.

        ```
        lid = cq.Workplane("XY").box(\(number), 60, 12)
        ```

        > Checked for interference.
        """
    }

    private static func images(_ count: Int) -> [SourceAttachment] {
        (0..<count).map { SourceAttachment(name: "view-\($0).png", path: "/tmp/view-\($0).png", content: "", sha256: "", imageData: Data([0])) }
    }

    /// Requests, updates and answers, each with its own text.
    private static func conversation(_ count: Int) -> [ChatMessage] {
        (0..<count).map { number in
            switch number % 6 {
            case 0: ChatMessage(role: "user", content: "Request \(number): make the latch stiffer.")
            case 5: ChatMessage(role: "assistant", content: answer(number), phase: "final_answer")
            default: ChatMessage(role: "assistant", content: "Update \(number) checks that the hinge clears the frame through its whole travel.",
                                 phase: "commentary")
            }
        }
    }

    /// Every text accessibility finds in a view. SwiftUI's elements answer
    /// the methods of the protocol without declaring it.
    @MainActor
    private static func accessibilityTexts(_ element: Any, depth: Int = 0) -> [String] {
        guard depth < 60, let element = element as? NSObject else { return [] }
        func value(_ method: String) -> Any? {
            let method = NSSelectorFromString(method)
            return element.responds(to: method) ? element.perform(method)?.takeUnretainedValue() : nil
        }
        let own = value("accessibilityRole") as? String == NSAccessibility.Role.staticText.rawValue ? value("accessibilityValue") as? String : nil
        return (own.map { [$0] } ?? []) + ((value("accessibilityChildren") as? [Any]) ?? []).flatMap { accessibilityTexts($0, depth: depth + 1) }
    }

    /// A design window showing a conversation.
    @MainActor
    private final class Fixture {
        let state: AppState
        let search = ConversationSearchController()
        let host: NSHostingView<WorkspaceView>
        let window: NSWindow
        private let directory: URL
        private let preferences: TestPreferences
        private let previousPolicy: NSApplication.ActivationPolicy

        init(codex: String? = nil, python: String = "/missing/python") throws {
            guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required for the conversation UI.") }
            let application = NSApplication.shared
            previousPolicy = application.activationPolicy()
            _ = application.setActivationPolicy(.regular)
            application.finishLaunching()
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-conversation-messages-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            preferences = TestPreferences(codex: codex ?? directory.appendingPathComponent("missing-codex").path)
            state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), python: python,
                             thumbnailRenderer: { _, _ in throw CancellationError() }, defaults: preferences.defaults)
            state.newProjectWithSubmittedRequest()
            host = NSHostingView(rootView: WorkspaceView(state: state, conversationSearch: search))
            host.frame = NSRect(x: 0, y: 0, width: 1280, height: 800)
            host.appearance = NSAppearance(named: .darkAqua)
            window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1280, height: 800), styleMask: [.titled, .closable], backing: .buffered,
                              defer: false)
            window.title = "LAD conversation messages check"
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFrontRegardless()
            window.makeKey()
            layOut()
        }

        func close() {
            state.cancel()
            window.orderOut(nil)
            window.contentView = nil
            window.close()
            try? FileManager.default.removeItem(at: directory)
            _ = NSApplication.shared.setActivationPolicy(previousPolicy)
        }

        /// The colors the window's view draws at a scale, by place in it.
        func colors(scale: CGFloat) throws -> (CGPoint) -> [Int] {
            layOut()
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int((host.bounds.width * scale).rounded(.up)),
                pixelsHigh: Int((host.bounds.height * scale).rounded(.up)), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?.retagging(with: .sRGB))
            bitmap.size = host.bounds.size
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return { [host] point in
                let y = host.isFlipped ? point.y : host.bounds.height - point.y
                var components = [Int](repeating: 0, count: 4)
                bitmap.getPixel(&components, atX: Int(point.x * scale), y: Int(y * scale))
                return Array(components.prefix(3))
            }
        }

        func components(_ color: NSColor) -> [Int] {
            let color = color.usingColorSpace(.sRGB)!
            return [color.redComponent, color.greenComponent, color.blueComponent].map { Int(($0 * 255).rounded()) }
        }

        func layOut() {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }

        func settle(for duration: Duration = .milliseconds(30)) async {
            layOut()
            try? await Task.sleep(for: duration)
            layOut()
        }

        func wait(_ what: String, seconds: Double = 5, file: StaticString = #filePath, line: UInt = #line, until condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while !condition(), ContinuousClock.now < deadline { await settle() }
            XCTAssertTrue(condition(), what, file: file, line: line)
        }

        private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

        /// The conversation's scroll area.
        var scrollView: NSScrollView? {
            descendants(host).compactMap { $0 as? NSScrollView }.first {
                let frame = host.convert($0.bounds, from: $0)
                return !$0.isHiddenOrHasHiddenAncestor && frame.minX > host.bounds.width - 560 && frame.height > 250
            }
        }

        /// The texts of the messages drawn, wherever they are.
        var drawn: [ConversationTextView] { descendants(host).compactMap { $0 as? ConversationTextView } }

        /// What the pane shows, in the window's view.
        var pane: CGRect { scrollView.map { host.convert($0.contentView.bounds, from: $0.contentView) } ?? .zero }

        var documentHeight: CGFloat { scrollView?.documentView?.bounds.height ?? 0 }

        var distanceFromTop: CGFloat {
            guard let scrollView, let document = scrollView.documentView else { return 0 }
            let visible = scrollView.documentVisibleRect
            return document.isFlipped ? visible.minY : document.bounds.maxY - visible.maxY
        }

        var distanceFromEnd: CGFloat { max(0, documentHeight - (scrollView?.contentSize.height ?? 0)) - distanceFromTop }

        /// Scrolls to a distance from the top, or as far as the conversation goes.
        func scroll(to distance: CGFloat) {
            guard let scrollView, let document = scrollView.documentView else { return }
            let distance = min(max(0, distance), max(0, document.bounds.height - scrollView.contentSize.height))
            let y = document.isFlipped ? distance : document.bounds.maxY - distance - scrollView.contentSize.height
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }

        /// The messages' texts cover the pane from top to bottom but for the
        /// room between them: a message's margins, spacing and first line.
        func assertPaneShowsItsMessages(_ what: String, file: StaticString = #filePath, line: UInt = #line) throws {
            let pane = pane
            XCTAssertGreaterThan(pane.height, 250, file: file, line: line)
            let frames = drawn.map { host.convert($0.bounds, from: $0) }.filter { $0.intersects(pane) }.sorted { $0.minY < $1.minY }
            // The conversation's title is above its first message.
            var shown = pane.minY + (distanceFromTop < 60 ? 60 - distanceFromTop : 0)
            for frame in frames {
                XCTAssertLessThan(frame.minY - shown, 24 + 2 * 13 + 30 + 1, "\(what), the pane shows a gap at \(shown - pane.minY).", file: file, line: line)
                shown = max(shown, frame.maxY)
            }
            XCTAssertLessThan(pane.maxY - shown, 24 + 2 * 13 + 30 + 1, "\(what), the pane's end is empty from \(shown - pane.minY).", file: file, line: line)
        }
    }
}
