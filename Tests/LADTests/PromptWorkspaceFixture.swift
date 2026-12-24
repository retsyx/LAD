import AppKit
import SwiftUI
import XCTest
@testable import LAD

/// The design window's contents, in a window away from every screen.
@MainActor
final class PromptWorkspaceFixture {
    /// Where an input method puts text: over what it is composing, or at the caret.
    static let marked = NSRange(location: NSNotFound, length: 0)
    let state: AppState
    let window: NSWindow
    let host: NSHostingView<WorkspaceView>
    let editor: PromptTextView
    let search = ConversationSearchController()

    init() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-prompt-\(UUID().uuidString)", isDirectory: true)
        let preferences = TestPreferences(codex: "/missing/codex").defaults
        preferences.set("/missing/claude", forKey: ClaudeExecutable.preferenceKey)
        state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), python: "/missing/python", defaults: preferences)
        state.newProject()
        window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 1280, height: 800), styleMask: [.borderless],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        host = NSHostingView(rootView: WorkspaceView(state: state, conversationSearch: search))
        host.sizingOptions = []
        window.contentView = host
        window.orderBack(nil)
        func prompt(in view: NSView) -> PromptTextView? { view as? PromptTextView ?? view.subviews.lazy.compactMap(prompt).first }
        host.layoutSubtreeIfNeeded()
        editor = try XCTUnwrap(prompt(in: host))
        window.makeFirstResponder(editor)
        await settle()
    }

    func close() {
        state.cancel()
        window.orderOut(nil)
        window.contentView = nil
        window.close()
    }

    func settle() async {
        for _ in 0..<12 {
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(15))
        }
        while state.isReadingPromptAttachments { try? await Task.sleep(for: .milliseconds(15)) }
        host.layoutSubtreeIfNeeded()
    }

    /// Ends the agent's work, with a reply if it gave one.
    func finishWork(reply: String? = nil) async {
        if let reply { state.messages.append(ChatMessage(role: "assistant", content: reply, phase: "response")) }
        state.isWorking = false
        await settle()
    }

    /// Queues a request behind work that starts no agent.
    func queue(_ content: String) throws -> ProjectQueuedRequest {
        state.isWorking = true
        state.prompt = content
        state.submit()
        return try XCTUnwrap(state.queuedRequests.last)
    }

    func compose(_ text: String, caret: Int? = nil) {
        editor.setMarkedText(text, selectedRange: NSRange(location: caret ?? (text as NSString).length, length: 0),
                             replacementRange: Self.marked)
    }

    func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    /// The Send button ends the row below the editor.
    func clickSend() throws {
        let area = try XCTUnwrap(editor.enclosingScrollView).convert(editor.enclosingScrollView!.bounds, to: nil)
        try click(NSPoint(x: area.maxX - 15, y: area.minY - 24))
    }

    /// The design name is in the middle of the header.
    func clickName() throws { try click(NSPoint(x: host.bounds.midX, y: host.bounds.maxY - WindowHeaderChrome.height / 2)) }

    func click(_ location: NSPoint) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location,
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
        }
    }

    /// The points of a part of the editor, from its top left, that differ
    /// from the composer's background.
    func ink(in part: NSRect) throws -> Int {
        let scroll = try XCTUnwrap(editor.enclosingScrollView)
        let origin = host.convert(NSPoint(x: scroll.bounds.minX, y: scroll.isFlipped ? scroll.bounds.minY : scroll.bounds.maxY), from: scroll)
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let scale = CGFloat(image.pixelsWide) / host.bounds.width
        func color(_ x: CGFloat, _ y: CGFloat) -> NSColor {
            let top = host.isFlipped ? origin.y + y : host.bounds.height - origin.y + y
            return image.colorAt(x: Int((origin.x + x) * scale), y: Int(top * scale))!.usingColorSpace(.sRGB)!
        }
        let background = color(200, 60)
        var count = 0
        for x in Int(part.minX)..<Int(part.maxX) {
            for y in Int(part.minY)..<Int(part.maxY) {
                let point = color(CGFloat(x) + 0.5, CGFloat(y) + 0.5)
                if abs(point.redComponent - background.redComponent) + abs(point.greenComponent - background.greenComponent) > 0.1 { count += 1 }
            }
        }
        return count
    }
}
