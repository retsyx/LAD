import AppKit
import XCTest
@testable import LAD

/// When the prompt takes the keyboard on its own.
final class PromptFocusTests: XCTestCase {
    @MainActor
    func testAReplyLeavesTheKeyboardWithAnotherTextFieldBeingEdited() async throws {
        let fixture = try await PromptWorkspaceFixture()
        defer { fixture.close() }
        let state = fixture.state, window = fixture.window
        // A field of the design window's own, and any other in it.
        let other = NSTextField(frame: NSRect(x: 20, y: 20, width: 120, height: 22))
        fixture.host.addSubview(other)
        let fields: [(String, @MainActor () throws -> Void)] = [
            ("the design name", { try fixture.clickName() }),
            ("the conversation search", { fixture.search.show() }),
            ("another field", { window.makeFirstResponder(other) })
        ]
        for (name, edit) in fields {
            window.makeFirstResponder(nil)
            state.isWorking = true
            await fixture.settle()
            try edit()
            await fixture.settle()
            let field = try XCTUnwrap(window.firstResponder as? NSTextView, name)
            XCTAssertTrue(field.isFieldEditor, name)
            field.selectAll(nil)
            field.insertText("Bracket", replacementRange: field.selectedRange())

            await fixture.finishWork(reply: "How thick should it be?")
            XCTAssertTrue(state.awaitingResponse)
            XCTAssertTrue(window.firstResponder === field, "Replying took the keyboard from \(name).")
            field.insertText(" 2", replacementRange: field.selectedRange())
            XCTAssertEqual(field.string, "Bracket 2", name)
            window.sendEvent(try fixture.key("\r", code: 36))
            await fixture.settle()
            XCTAssertEqual(state.prompt, "", name)

            // Nor does it take the keyboard later, once the field is done.
            window.makeFirstResponder(nil)
            state.error = "Something failed."
            await fixture.settle()
            state.error = nil
            await fixture.settle()
            XCTAssertFalse(window.firstResponder === fixture.editor, "The prompt took the keyboard after \(name).")
        }
        XCTAssertEqual(state.projectDisplayName, "Bracket 2")
        XCTAssertEqual(fixture.search.query, "Bracket 2")
        XCTAssertFalse(state.messages.contains { $0.role == "user" }, "Return must not send a request.")
    }

    @MainActor
    func testOnlyANewReplyTakesTheKeyboard() async throws {
        let fixture = try await PromptWorkspaceFixture()
        defer { fixture.close() }
        let state = fixture.state, window = fixture.window
        for reply in ["How thick should it be?", "And how wide?"] {
            window.makeFirstResponder(nil)
            state.isWorking = true
            await fixture.settle()
            await fixture.finishWork(reply: reply)
            XCTAssertTrue(window.firstResponder === fixture.editor, "A reply takes the keyboard when nothing else is edited.")

            // Such as an export or a rebuild.
            window.makeFirstResponder(nil)
            state.isWorking = true
            await fixture.settle()
            await fixture.finishWork()
            XCTAssertTrue(state.awaitingResponse)
            XCTAssertFalse(window.firstResponder === fixture.editor, "Other work ended without a reply.")
        }
    }
}
