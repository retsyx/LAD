import AppKit
import XCTest
@testable import LAD

/// Text an input method composes in the prompt, driven as one drives it.
final class PromptCompositionTests: XCTestCase {
    @MainActor
    func testComposedTextOutlivesEveryComposerUpdate() async throws {
        let fixture = try await PromptWorkspaceFixture()
        defer { fixture.close() }
        let state = fixture.state, editor = fixture.editor
        let queued = try ["Add vents", "Round the corners"].map(fixture.queue)
        await fixture.settle()
        editor.insertText("壁は ", replacementRange: editor.selectedRange())
        fixture.compose("せっけい")
        XCTAssertEqual(state.prompt, "壁は せっけい")

        // The caret and the clause being converted stay where they are too.
        fixture.compose("設計", caret: 1)
        let updates: [(String, @MainActor () throws -> Void)] = [
            ("the queue changes", { state.removeQueuedRequest(id: queued[0].id) }),
            ("the queue empties", { state.removeQueuedRequest(id: queued[1].id) }),
            ("the agent replies", {
                state.messages.append(ChatMessage(role: "assistant", content: "How thick?", phase: "response"))
                state.isWorking = false
            }),
            ("the agent starts", { state.isWorking = true }),
            ("an error shows", { state.error = "Something failed." }),
            ("an image is attached", { state.attachPromptImages([PromptImagePayload(data: try ImageAttachmentTestImage.png(.systemRed))]) })
        ]
        for (name, update) in updates {
            try update()
            await fixture.settle()
            XCTAssertEqual(editor.string, "壁は 設計", "After \(name)")
            XCTAssertEqual(editor.markedRange(), NSRange(location: 3, length: 2), "After \(name)")
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 4, length: 0), "After \(name)")
            XCTAssertEqual(state.prompt, "壁は 設計", "After \(name)")
        }
        XCTAssertEqual(state.pendingAttachments.count, 1)

        editor.insertText("設計する", replacementRange: PromptWorkspaceFixture.marked)
        await fixture.settle()
        XCTAssertFalse(editor.hasMarkedText())
        XCTAssertEqual(editor.string, "壁は 設計する")
        XCTAssertEqual(state.prompt, "壁は 設計する")

        fixture.compose("か")
        fixture.compose("")
        await fixture.settle()
        XCTAssertEqual(editor.string, "壁は 設計する", "A canceled composition leaves only the committed text.")
        XCTAssertEqual(state.prompt, "壁は 設計する")
    }

    @MainActor
    func testPlaceholderGivesWayToTheTextBeingComposed() async throws {
        let fixture = try await PromptWorkspaceFixture()
        defer { fixture.close() }
        // "Describe your next design…" runs on well past a short composition.
        let rest = NSRect(x: 50, y: 0, width: 90, height: 16)
        XCTAssertGreaterThan(try fixture.ink(in: rest), 40, "An empty prompt shows its placeholder.")
        fixture.compose("せ")
        await fixture.settle()
        XCTAssertEqual(try fixture.ink(in: rest), 0, "Nothing is drawn behind or beside the composed text.")
        XCTAssertGreaterThan(try fixture.ink(in: NSRect(x: 5, y: 0, width: 14, height: 16)), 10)
        fixture.compose("")
        await fixture.settle()
        XCTAssertGreaterThan(try fixture.ink(in: rest), 40, "Canceling the composition empties the prompt again.")
    }

    @MainActor
    func testSendIncludesTheTextBeingComposedAndEndsItsComposition() async throws {
        let fixture = try await PromptWorkspaceFixture()
        defer { fixture.close() }
        let state = fixture.state, editor = fixture.editor
        state.isWorking = true // Queue without starting an agent.
        await fixture.settle()
        // Some input methods commit what they are told to discard.
        let discard = try XCTUnwrap(class_getInstanceMethod(NSTextInputContext.self, #selector(NSTextInputContext.discardMarkedText)))
        var composes = true
        let commit: @convention(block) (AnyObject) -> Void = { _ in
            if composes { composes = false; editor.insertText("設計", replacementRange: PromptWorkspaceFixture.marked) }
        }
        let original = method_setImplementation(discard, imp_implementationWithBlock(commit))
        defer { method_setImplementation(discard, original) }

        editor.insertText("Wall ", replacementRange: editor.selectedRange())
        fixture.compose("せっけい")
        await fixture.settle()
        try fixture.clickSend()
        await fixture.settle()
        XCTAssertEqual(state.queuedRequests.map(\.content), ["Wall せっけい"])
        XCTAssertFalse(composes, "The input method hears that its composition is over.")
        XCTAssertEqual(editor.string, "")
        XCTAssertFalse(editor.hasMarkedText())
        XCTAssertEqual(state.prompt, "", "Sent text must not come back into the prompt.")

        // A composition alone is enough to send.
        composes = true
        fixture.compose("かべ")
        await fixture.settle()
        try fixture.clickSend()
        await fixture.settle()
        XCTAssertEqual(state.queuedRequests.map(\.content), ["Wall せっけい", "かべ"])
    }

    @MainActor
    func testKeysGoToTheInputMethodWhileItComposes() async throws {
        let fixture = try await PromptWorkspaceFixture()
        defer { fixture.close() }
        let state = fixture.state, editor = fixture.editor
        let queued = try fixture.queue("Add vents")
        state.beginEditingQueuedRequest(id: queued.id)
        await fixture.settle()
        XCTAssertEqual(editor.string, "Add vents")
        editor.setSelectedRange(NSRange(location: 9, length: 0))
        fixture.compose("せ")
        // An input method that takes every key while it composes.
        let handle = try XCTUnwrap(class_getInstanceMethod(NSTextInputContext.self, #selector(NSTextInputContext.handleEvent(_:))))
        var handled: [UInt16] = []
        let take: @convention(block) (AnyObject, NSEvent) -> Bool = { handled.append($1.keyCode); return true }
        let original = method_setImplementation(handle, imp_implementationWithBlock(take))
        defer { method_setImplementation(handle, original) }
        for (characters, code, modifiers) in [("\r", 36, []), ("\r", 36, .command), ("\u{1b}", 53, [])] as [(String, UInt16, NSEvent.ModifierFlags)] {
            handled = []
            fixture.window.sendEvent(try fixture.key(characters, code: code, modifiers: modifiers))
            await fixture.settle()
            XCTAssertEqual(handled, [code])
            XCTAssertEqual(state.editingQueuedRequestID, queued.id, "Key \(code) must neither save nor cancel the edit.")
            XCTAssertEqual(state.queuedRequests, [queued])
            XCTAssertEqual(state.prompt, "Add ventsせ")
            XCTAssertEqual(editor.markedRange(), NSRange(location: 9, length: 1))
        }

        editor.insertText("設", replacementRange: PromptWorkspaceFixture.marked)
        await fixture.settle()
        fixture.compose("けい")
        editor.undoManager?.undo()
        await fixture.settle()
        XCTAssertFalse(editor.hasMarkedText())
        XCTAssertEqual(state.prompt, editor.string, "The prompt follows what undo leaves in the editor.")
    }

    /// macOS hands a proposed completion to the prompt as marked text too.
    @MainActor
    func testAProposedCompletionIsNotPartOfThePrompt() async throws {
        let fixture = try await PromptWorkspaceFixture()
        defer { fixture.close() }
        let state = fixture.state, editor = fixture.editor
        state.isWorking = true
        editor.insertText("Move the brack", replacementRange: editor.selectedRange())
        editor.setMarkedText(NSAttributedString(string: "et", attributes: [NSAttributedString.Key("NSTextCompletion"): true]),
                             selectedRange: NSRange(location: 0, length: 0), replacementRange: PromptWorkspaceFixture.marked)
        XCTAssertEqual(editor.string, "Move the bracket")
        XCTAssertEqual(state.prompt, "Move the brack")
        state.error = "Something failed."
        await fixture.settle()
        XCTAssertEqual(editor.string, "Move the bracket", "An update leaves the proposal.")
        fixture.window.sendEvent(try fixture.key("\r", code: 36))
        await fixture.settle()
        XCTAssertEqual(state.queuedRequests.map(\.content), ["Move the brack"], "Return sends what was typed.")
        XCTAssertEqual(editor.string, "")
    }
}
