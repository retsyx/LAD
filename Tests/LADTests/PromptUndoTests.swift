import AppKit
import XCTest
@testable import LAD

final class PromptUndoTests: XCTestCase {
    /// What is sent and saved is what the composer shows.
    @MainActor
    func testUndoAndRedoChangeTheRequestToo() async throws {
        let fixture = try await PromptWorkspaceFixture()
        defer { fixture.close() }
        let state = fixture.state, editor = fixture.editor
        editor.insertText("Make a bracket", replacementRange: editor.selectedRange())
        await fixture.settle()
        editor.selectAll(nil)
        editor.insertText("Round the corners", replacementRange: editor.selectedRange())
        await fixture.settle()
        for (command, text) in [("undo:", "Make a bracket"), ("redo:", "Round the corners"), ("undo:", "Make a bracket")] {
            // As the Edit menu does.
            fixture.window.perform(Selector((command)), with: nil)
            await fixture.settle()
            XCTAssertEqual(editor.string, text, command)
            XCTAssertEqual(state.prompt, text, command)
        }
        state.error = "Something failed."
        await fixture.settle()
        XCTAssertEqual(editor.string, "Make a bracket", "After the composer is updated")
        state.isWorking = true
        state.submit()
        XCTAssertEqual(state.queuedRequests.map(\.content), ["Make a bracket"])
    }
}
