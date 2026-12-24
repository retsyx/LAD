import AppKit
import XCTest
@testable import LAD

/// Text in the composer that is longer than a request, and so a design, can
/// hold, which would keep the whole design from being saved.
final class PromptLengthTests: XCTestCase {
    private static let message = "The text was not added because the request would exceed the design file's 1 MB message limit."
    private static let limit = 1_000_000

    /// One byte short of the limit, in characters of three bytes each.
    private static let longText = String(repeating: "壁", count: 333_333)

    @MainActor
    func testTextPastTheLimitIsRefusedHoweverItIsEntered() async throws {
        let fixture = try await PromptWorkspaceFixture()
        defer { fixture.close() }
        let state = fixture.state, editor = fixture.editor
        let board = NSPasteboard(name: NSPasteboard.Name("LAD-long-text-\(UUID())"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("é", forType: .string)
        editor.insertText(Self.longText, replacementRange: editor.selectedRange())
        await fixture.settle()
        XCTAssertEqual(state.prompt.utf8.count, Self.limit - 1)
        XCTAssertNil(state.error)

        let entries: [(String, @MainActor () -> Void)] = [
            ("typed or dictated", { editor.insertText("é", replacementRange: PromptWorkspaceFixture.marked) }),
            ("pasted or dropped", { _ = editor.readSelection(from: board, type: .string) }),
            ("composed", { fixture.compose("é") }),
            ("set by another app", { editor.setAccessibilityValue(Self.longText + "é") }),
            ("inserted by another app", { editor.setAccessibilitySelectedText("é") }),
            ("set by LAD", { state.prompt += "é" })
        ]
        for caret in [333_333, 100_000] {
            for (name, enter) in entries {
                state.error = nil
                editor.setSelectedRange(NSRange(location: caret, length: 0))
                enter()
                await fixture.settle()
                XCTAssertTrue(state.prompt == Self.longText, name)
                XCTAssertTrue(editor.string == Self.longText, name)
                XCTAssertFalse(editor.hasMarkedText(), name)
                XCTAssertEqual(editor.selectedRange(), NSRange(location: caret, length: 0), name)
                XCTAssertEqual(state.error, Self.message, name)
            }
        }

        // In place of several selections.
        state.error = nil
        editor.selectedRanges = [NSRange(location: 0, length: 1), NSRange(location: 2, length: 1)].map { NSValue(range: $0) }
        editor.insertText("壁壁", replacementRange: PromptWorkspaceFixture.marked)
        await fixture.settle()
        XCTAssertTrue(editor.string == Self.longText)
        XCTAssertEqual(state.error, Self.message)

        // As many characters, but of more bytes.
        editor.insertText("x", replacementRange: NSRange(location: 333_333, length: 0))
        await fixture.settle()
        state.error = nil
        editor.insertText("壁", replacementRange: NSRange(location: 333_333, length: 1))
        await fixture.settle()
        XCTAssertTrue(editor.string == Self.longText + "x")
        XCTAssertEqual(state.error, Self.message)
        editor.insertText("", replacementRange: NSRange(location: 333_333, length: 1))

        // What fits is taken, in place of a selection too.
        state.error = nil
        editor.setSelectedRange(NSRange(location: 333_333, length: 0))
        editor.insertText("x", replacementRange: PromptWorkspaceFixture.marked)
        XCTAssertEqual(state.prompt.utf8.count, Self.limit)
        editor.setSelectedRange(NSRange(location: 0, length: 2))
        editor.insertText("round", replacementRange: PromptWorkspaceFixture.marked)
        XCTAssertEqual(state.prompt.utf8.count, Self.limit - 1)
        await fixture.settle()
        XCTAssertNil(state.error)
    }

    @MainActor
    func testUndoStillWorksAfterARefusal() async throws {
        let fixture = try await PromptWorkspaceFixture()
        defer { fixture.close() }
        let state = fixture.state, editor = fixture.editor
        editor.insertText(Self.longText, replacementRange: editor.selectedRange())
        await fixture.settle()
        editor.selectAll(nil)
        editor.insertText("Round the corners", replacementRange: editor.selectedRange())
        await fixture.settle()
        editor.insertText(Self.longText, replacementRange: PromptWorkspaceFixture.marked)
        await fixture.settle()
        XCTAssertEqual(state.prompt, "Round the corners")
        XCTAssertEqual(state.error, Self.message)
        state.error = nil
        editor.undoManager?.undo()
        await fixture.settle()
        XCTAssertTrue(state.prompt == Self.longText, "\(state.prompt.utf8.count) bytes")
        XCTAssertNil(state.error)
    }

    @MainActor
    func testAQueuedRequestBeingEditedKeepsToTheLimitToo() async throws {
        let fixture = try await PromptWorkspaceFixture()
        defer { fixture.close() }
        let state = fixture.state, editor = fixture.editor
        let queued = try fixture.queue(Self.longText)
        state.prompt = "An unsent draft"
        state.beginEditingQueuedRequest(id: queued.id)
        await fixture.settle()
        XCTAssertTrue(editor.string == Self.longText)
        XCTAssertNil(state.error)
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        editor.insertText("Thicker walls", replacementRange: PromptWorkspaceFixture.marked)
        await fixture.settle()
        XCTAssertTrue(state.prompt == Self.longText)
        XCTAssertEqual(state.error, Self.message)
        XCTAssertTrue(state.canCommitQueuedRequest)
        XCTAssertTrue(state.commitEditingQueuedRequest())
        await fixture.settle()
        XCTAssertEqual(state.prompt, "An unsent draft")
    }

    @MainActor
    func testTheDesignIsSavedWhateverIsEnteredInTheComposer() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-long-draft-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let url = folder.appendingPathComponent("Design.lad")
        try ProjectStore.write(LADProject(messages: [], revisions: [], selectedRevisionID: nil, projectID: UUID()), to: url)
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: folder), defaults: TestPreferences().defaults)
        state.loadProject(try ProjectAutosaveStore.readProject(from: url), from: url)
        state.prompt = "Round the corners"
        state.prompt = String(repeating: "é", count: Self.limit / 2 + 1)
        state.messages.append(ChatMessage(role: "assistant", content: "A version finished meanwhile"))
        await state.prepareToQuit()
        XCTAssertFalse(state.hasUnsavedChanges, state.saveStatus ?? "")
        let saved = try ProjectStore.read(from: url, caching: false)
        XCTAssertEqual(saved.messages.last?.content, "A version finished meanwhile")
        XCTAssertEqual(saved.draftPrompt, "Round the corners")
        XCTAssertEqual(state.error, Self.message)
    }
}
