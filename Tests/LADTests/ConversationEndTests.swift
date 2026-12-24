import AppKit
import SwiftUI
import XCTest
@testable import LAD

/// While the conversation follows its end, the end stays in view when the
/// conversation's pane changes size: its height, as when a failed request's
/// error shows below it, or its width. A reader's place elsewhere stays.
final class ConversationEndTests: XCTestCase {
    /// The conversation rests with its last message above its 20-point margin.
    private static let restingDistance: CGFloat = 20.5

    /// An error showing below the conversation takes room from its pane.
    /// The conversation's end stays in view while it is followed, and the
    /// reader's place stays while it is not.
    @MainActor
    func testAFollowedEndStaysInViewWhenThePanesHeightChanges() async throws {
        TestScreen.hold()
        let fixture = try Fixture()
        defer { fixture.close() }
        let state = fixture.state
        let conversation = try await fixture.conversation()

        // A request arriving is followed to the conversation's end.
        state.messages.append(ChatMessage(role: "user", content: "Round the lid's corners."))
        try await fixture.wait("The conversation follows the request to its end.") {
            fixture.distanceFromEnd(conversation) < Self.restingDistance
        }
        await fixture.settle(for: .milliseconds(400))
        let height = conversation.contentSize.height
        for scale: CGFloat in [1, 2] {
            XCTAssertEqual(try fixture.lastRequestEnd(in: conversation, scale: scale), 25, accuracy: 1.5,
                           "The request rests a message's spacing above the pane's end at \(Int(scale))x.")
        }

        state.error = "The agent is not signed in."
        try await fixture.wait("The error takes room from the conversation's pane.") { conversation.contentSize.height < height - 50 }
        try await fixture.wait("The conversation's end stays in view above the error.") {
            fixture.distanceFromEnd(conversation) < Self.restingDistance
        }
        await fixture.settle(for: .milliseconds(400))
        XCTAssertLessThan(fixture.distanceFromEnd(conversation), Self.restingDistance)
        for scale: CGFloat in [1, 2] {
            XCTAssertEqual(try fixture.lastRequestEnd(in: conversation, scale: scale), 25, accuracy: 1.5,
                           "The request still rests above the pane's end at \(Int(scale))x.")
        }

        state.error = nil
        try await fixture.wait("The pane has its room again.") { conversation.contentSize.height > height - 1 }
        await fixture.settle(for: .milliseconds(400))
        XCTAssertLessThan(fixture.distanceFromEnd(conversation), Self.restingDistance, "The end stays in view as the pane grows.")

        // A shorter window takes room from the pane too.
        await fixture.resize(height: 660)
        try await fixture.wait("The shorter window's pane is shorter.") { conversation.contentSize.height < height - 100 }
        try await fixture.wait("The end stays in view in the shorter window.") {
            fixture.distanceFromEnd(conversation) < Self.restingDistance
        }
        await fixture.resize(height: 800)
        try await fixture.wait("The window's pane has its room again.") { conversation.contentSize.height > height - 1 }
        await fixture.settle(for: .milliseconds(400))
        XCTAssertLessThan(fixture.distanceFromEnd(conversation), Self.restingDistance, "The end stays in view as the window grows.")

        // A reader elsewhere in the conversation keeps their place.
        await fixture.scroll(conversation, toDistanceFromTop: 420)
        XCTAssertEqual(fixture.distanceFromTop(conversation), 420, accuracy: 0.5)
        state.error = "The agent is not signed in."
        try await fixture.wait("The error takes room again.") { conversation.contentSize.height < height - 50 }
        await fixture.settle(for: .milliseconds(400))
        XCTAssertEqual(fixture.distanceFromTop(conversation), 420, accuracy: 0.5, "The reader's place stays as the pane shrinks.")
        state.error = nil
        try await fixture.wait("The pane has its room once more.") { conversation.contentSize.height > height - 1 }
        await fixture.settle(for: .milliseconds(400))
        XCTAssertEqual(fixture.distanceFromTop(conversation), 420, accuracy: 0.5, "The reader's place stays as the pane grows.")
        await fixture.resize(height: 660)
        try await fixture.wait("The shorter window's pane is shorter again.") { conversation.contentSize.height < height - 100 }
        await fixture.settle(for: .milliseconds(400))
        XCTAssertEqual(fixture.distanceFromTop(conversation), 420, accuracy: 0.5, "The reader's place stays in a shorter window.")
        await fixture.resize(height: 800)
        try await fixture.wait("The window's pane has its room once more.") { conversation.contentSize.height > height - 1 }

        // Scrolling back to the end follows it again.
        await fixture.scroll(conversation, toDistanceFromTop: .greatestFiniteMagnitude)
        XCTAssertLessThan(fixture.distanceFromEnd(conversation), 0.5)
        state.error = "The agent is not signed in."
        try await fixture.wait("The error takes room a last time.") { conversation.contentSize.height < height - 50 }
        try await fixture.wait("The end the reader returned to stays in view.") {
            fixture.distanceFromEnd(conversation) < Self.restingDistance
        }
    }

    /// Another width wraps the messages anew, which moves the end. A followed
    /// end stays where the pane shows it as each step of a drag draws, and a
    /// reader elsewhere is not taken there.
    @MainActor
    func testAFollowedEndStaysInPlaceWhenTheConversationsWidthChanges() async throws {
        TestScreen.hold()
        let fixture = try Fixture()
        defer { fixture.close() }
        let conversation = try await fixture.conversation()
        func length() -> CGFloat { conversation.documentView?.bounds.height ?? 0 }
        await fixture.setConversationWidth(400)
        fixture.state.messages.append(ChatMessage(role: "user", content: "Round the lid's corners."))
        try await fixture.wait("The conversation follows the request to its end.") {
            fixture.distanceFromEnd(conversation) < Self.restingDistance
        }
        await fixture.settle(for: .milliseconds(400))

        // Where following rests the end, then as far as the conversation scrolls.
        for place in ["resting", "scrolled to the end"] {
            if place != "resting" { await fixture.scroll(conversation, toDistanceFromTop: .greatestFiniteMagnitude) }
            let distance = fixture.distanceFromEnd(conversation)
            XCTAssertEqual(distance, place == "resting" ? 20 : 0, accuracy: 0.5)
            let requestEnd = try fixture.lastRequestEnd(in: conversation, scale: 2)
            let start = length()
            var lengths: Set<CGFloat> = []
            for width: CGFloat in [396, 380, 341, 372, 400, 470, 520, 400] {
                // As the width is taken, and once everything it leads to is done.
                await fixture.setConversationWidth(width, settling: nil)
                for moment in ["at once", "later"] {
                    if moment == "later" { await fixture.settle(for: .milliseconds(250)) }
                    let what = "\(place), \(Int(width)) points wide, \(moment)"
                    XCTAssertEqual(fixture.distanceFromEnd(conversation), distance, accuracy: 0.5, what)
                    for scale: CGFloat in [1, 2] {
                        XCTAssertEqual(try fixture.lastRequestEnd(in: conversation, scale: scale), requestEnd, accuracy: 1,
                                       "\(what), drawn at \(Int(scale))x")
                    }
                }
                lengths.insert(length())
            }
            XCTAssertEqual(length(), start, accuracy: 0.5)
            XCTAssertGreaterThan(try XCTUnwrap(lengths.max()) - XCTUnwrap(lengths.min()), 400, "The widths wrap the messages differently.")
        }

        // The window's corner changes the height too.
        await fixture.resize(width: 1100, height: 700)
        await fixture.settle(for: .milliseconds(600))
        XCTAssertLessThan(fixture.distanceFromEnd(conversation), Self.restingDistance, "The end stays in view in a smaller window.")
        await fixture.resize(width: 1280, height: 800)
        await fixture.settle(for: .milliseconds(600))
        XCTAssertLessThan(fixture.distanceFromEnd(conversation), Self.restingDistance, "The end stays in view in a larger window.")

        // A reader elsewhere stays there.
        await fixture.setConversationWidth(400)
        await fixture.scroll(conversation, toDistanceFromTop: 420)
        for width: CGFloat in [380, 341, 400, 520, 400] {
            await fixture.setConversationWidth(width)
            XCTAssertEqual(fixture.distanceFromTop(conversation), 420, accuracy: 0.5, "\(Int(width)) points wide")
        }
    }

    /// A request that fails at once, as without an installed agent, shows
    /// its error below the conversation while the conversation is still on
    /// its way to the request. The failure stays in view below the request.
    @MainActor
    func testARequestThatFailsAtOnceLeavesItsFailureInView() async throws {
        TestScreen.hold()
        let fixture = try Fixture()
        defer { fixture.close() }
        let state = fixture.state
        let conversation = try await fixture.conversation()
        await fixture.scroll(conversation, toDistanceFromTop: 420)
        let height = conversation.contentSize.height

        state.prompt = "Round the lid's corners."
        try await fixture.composer(showing: state.prompt).keyDown(with: try fixture.returnKey())
        try await fixture.wait("The request fails without an agent.", seconds: 10) { !state.isWorking && state.error != nil }
        XCTAssertEqual(state.messages.last?.role, "system")
        try await fixture.wait("The error takes room from the conversation's pane.") { conversation.contentSize.height < height - 50 }
        try await fixture.wait("The conversation shows its end, with the failure.") {
            fixture.distanceFromEnd(conversation) < Self.restingDistance
        }
        await fixture.settle(for: .milliseconds(600))
        XCTAssertLessThan(fixture.distanceFromEnd(conversation), Self.restingDistance, "The conversation stays at its end.")
        for scale: CGFloat in [1, 2] {
            // The failure's message, a spacing below the request and a spacing above the end, shows whole.
            let end = try fixture.lastRequestEnd(in: conversation, scale: scale)
            XCTAssertGreaterThan(end, 25 + 24 + 30, "The failure shows below the request at \(Int(scale))x.")
            XCTAssertLessThan(end, conversation.contentSize.height - 40, "The request shows above the failure at \(Int(scale))x.")
        }
        await state.prepareToQuit()
    }

    /// A design window whose conversation is taller than its pane.
    @MainActor
    private final class Fixture {
        let state: AppState
        let host: NSHostingView<WorkspaceView>
        let window: NSWindow
        let directory: URL
        let preferences: TestPreferences
        let previousPolicy: NSApplication.ActivationPolicy

        init() throws {
            guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required for the conversation UI.") }
            let application = NSApplication.shared
            previousPolicy = application.activationPolicy()
            _ = application.setActivationPolicy(.regular)
            application.finishLaunching()
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("LAD-conversation-end-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            preferences = TestPreferences(codex: directory.appendingPathComponent("missing-codex").path)
            state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), python: "/missing/python",
                             thumbnailRenderer: { _, _ in throw CancellationError() }, defaults: preferences.defaults)
            state.newProjectWithSubmittedRequest()
            let filler = String(repeating: "The enclosure keeps its wall thickness and fillet radius. ", count: 6)
            // Responses alone, so the only request the pane's end shows is one a test adds.
            state.messages = (1...14).map { ChatMessage(role: "assistant", content: "Step \($0). \(filler)") }
            host = NSHostingView(rootView: WorkspaceView(state: state))
            host.frame = NSRect(x: 0, y: 0, width: 1280, height: 800)
            host.appearance = NSAppearance(named: .darkAqua)
            window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1280, height: 800),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "LAD conversation end check"
            window.isReleasedWhenClosed = false
            window.contentView = host
            application.unhide(nil)
            application.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            window.makeKey()
            window.displayIfNeeded()
        }

        func close() {
            state.cancel()
            window.orderOut(nil)
            window.contentView = nil
            window.close()
            try? FileManager.default.removeItem(at: directory)
            _ = NSApplication.shared.setActivationPolicy(previousPolicy)
        }

        func settle(for duration: Duration = .milliseconds(30)) async {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try? await Task.sleep(for: duration)
        }

        /// Waits for a condition, laying the window out meanwhile.
        func wait(_ what: String, seconds: Double = 3, file: StaticString = #filePath, line: UInt = #line,
                  until condition: () throws -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while try !condition(), ContinuousClock.now < deadline { await settle() }
            XCTAssertTrue(try condition(), what, file: file, line: line)
        }

        private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

        func conversation() async throws -> NSScrollView {
            let deadline = ContinuousClock.now + .seconds(5)
            var scroll: NSScrollView?
            repeat {
                await settle()
                scroll = descendants(host).compactMap { $0 as? NSScrollView }.first {
                    let frame = host.convert($0.bounds, from: $0)
                    return !$0.isHiddenOrHasHiddenAncestor && frame.minX > host.bounds.width - 560 && frame.height > 250 &&
                        ($0.documentView?.bounds.height ?? 0) > frame.height
                }
            } while scroll == nil && ContinuousClock.now < deadline
            return try XCTUnwrap(scroll, "The conversation has no scroll area.")
        }

        /// The request editor, once it shows `text`.
        func composer(showing text: String) async throws -> PromptTextView {
            let deadline = ContinuousClock.now + .seconds(3)
            var editor: PromptTextView?
            repeat {
                await settle()
                editor = descendants(host).compactMap { $0 as? PromptTextView }.first { $0.string == text }
            } while editor == nil && ContinuousClock.now < deadline
            return try XCTUnwrap(editor, "The request editor does not show “\(text)”.")
        }

        func returnKey() throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        }

        func distanceFromTop(_ scroll: NSScrollView) -> CGFloat {
            guard let document = scroll.documentView else { return 0 }
            let visible = scroll.documentVisibleRect
            return document.isFlipped ? visible.minY - document.bounds.minY : document.bounds.maxY - visible.maxY
        }

        func distanceFromEnd(_ scroll: NSScrollView) -> CGFloat {
            guard let document = scroll.documentView else { return .infinity }
            return max(0, document.bounds.height - scroll.contentSize.height) - distanceFromTop(scroll)
        }

        /// Scrolls as a reader does, to a distance from the top or as far as the conversation goes.
        func scroll(_ scroll: NSScrollView, toDistanceFromTop distance: CGFloat) async {
            guard let document = scroll.documentView else { return }
            let distance = min(distance, max(0, document.bounds.height - scroll.contentSize.height))
            let y = document.isFlipped ? document.bounds.minY + distance : document.bounds.maxY - distance - scroll.contentSize.height
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            await settle(for: .milliseconds(200))
        }

        /// Gives the window's content a size, as dragging the window's edges does.
        func resize(width: CGFloat? = nil, height: CGFloat) async {
            window.setContentSize(NSSize(width: width ?? host.bounds.width, height: height))
            await settle(for: .milliseconds(200))
        }

        /// Gives the conversation's pane a width, as dragging the divider beside it does.
        func setConversationWidth(_ width: CGFloat, settling duration: Duration? = .milliseconds(200)) async {
            guard let split = descendants(host).lazy.compactMap({ $0 as? NSSplitView }).first(where: { $0.isVertical }) else {
                return XCTFail("The window has no divider beside its conversation.")
            }
            split.setPosition(split.bounds.width - width - split.dividerThickness, ofDividerAt: split.arrangedSubviews.count - 2)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if let duration { await settle(for: duration) }
        }

        /// How far above the pane's end the last request the pane shows
        /// ends, in the window's view drawn at a scale: its background is
        /// the only one of its color, beside the pane's leading margin.
        func lastRequestEnd(in scroll: NSScrollView, scale: CGFloat) throws -> CGFloat {
            host.layoutSubtreeIfNeeded()
            let space = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)).colorSpace
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int((host.bounds.width * scale).rounded(.up)),
                pixelsHigh: Int((host.bounds.height * scale).rounded(.up)), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?.retagging(with: space))
            bitmap.size = host.bounds.size
            host.cacheDisplay(in: host.bounds, to: bitmap)
            // What the pane shows, beside a scroll bar that takes room.
            let pane = host.convert(scroll.contentView.bounds, from: scroll.contentView)
            let top = host.isFlipped ? pane.minY : host.bounds.height - pane.maxY
            // A request's background on the pane's.
            let raised = NSColor(Palette.raised).usingColorSpace(.sRGB)!, panel = NSColor(Palette.panel).usingColorSpace(.sRGB)!
            func mix(_ component: KeyPath<NSColor, CGFloat>) -> CGFloat {
                panel[keyPath: component] + (raised[keyPath: component] - panel[keyPath: component]) * 0.65
            }
            let request = NSColor(srgbRed: mix(\.redComponent), green: mix(\.greenComponent), blue: mix(\.blueComponent), alpha: 1)
            let wanted = request.usingColorSpace(bitmap.colorSpace) ?? request
            let data = try XCTUnwrap(bitmap.bitmapData)
            let components = [wanted.redComponent, wanted.greenComponent, wanted.blueComponent].map { Int(($0 * 255).rounded()) }
            // The request's margins, inside its rounded corners and beside
            // its content: both bare across their width, which the edges of
            // a message's text, nearly as faint, never are.
            let margins = [pane.minX + 20 + 9.5, pane.maxX - 20 - 12.5].map { Int(($0 * scale).rounded(.up))..<Int((($0 + 3) * scale).rounded(.down)) }
            func shows(_ row: Int) -> Bool {
                margins.allSatisfy { margin in
                    margin.allSatisfy { x in
                        let offset = row * bitmap.bytesPerRow + x * bitmap.bitsPerPixel / 8
                        return (0..<3).allSatisfy { abs(Int(data[offset + $0]) - components[$0]) <= 3 }
                    }
                }
            }
            let rows = Int((top * scale).rounded(.up))..<Int(((top + pane.height) * scale).rounded(.down))
            let last = try XCTUnwrap(rows.last(where: shows), "The pane shows no request at \(Int(scale))x.")
            // The row's far edge, from the pane's end.
            return top + pane.height - CGFloat(last + 1) / scale
        }
    }
}
