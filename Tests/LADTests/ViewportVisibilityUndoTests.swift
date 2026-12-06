import AppKit
import XCTest
@testable import LAD

final class ViewportVisibilityUndoTests: XCTestCase {
    private let undo = Selector(("undo:"))

    @MainActor
    func testWindowUndoManagerLogsPartVisibilityWhileOneMeshIsShown() throws {
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let window = makeWindow(content: view)
        defer { close(window) }
        let manager = try XCTUnwrap(window.undoManager)
        var restored = [Set<Int>]()
        view.onSetHiddenSolids = { restored.append($0) }
        func show(_ hidden: Set<Int>, path: String = "/tmp/visibility-undo-a.step") {
            view.update(mesh: mesh(path), mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: hidden)
            endEvent()
        }

        show([])
        XCTAssertFalse(manager.canUndo, "Showing a mesh is not a visibility change.")
        show([0])
        XCTAssertEqual(manager.undoMenuItemTitle, "Undo Hide Part")
        manager.undo()
        XCTAssertEqual(restored, [[]])
        show([])
        XCTAssertFalse(manager.canUndo, "Applying the restored visibility must not log another change.")
        XCTAssertEqual(manager.redoMenuItemTitle, "Redo Hide Part")
        manager.redo()
        XCTAssertEqual(restored, [[], [0]])
        show([0])
        XCTAssertFalse(manager.canRedo)
        show([0, 1])
        show([])
        XCTAssertEqual(manager.undoMenuItemTitle, "Undo Show Parts")
        manager.undo()
        XCTAssertEqual(restored.last, [0, 1])

        show([0, 1], path: "/tmp/visibility-undo-b.step")
        XCTAssertFalse(manager.canUndo || manager.canRedo, "Another mesh starts a new log.")
    }

    @MainActor
    func testPromptTypingKeepsItsOwnUndoHistory() throws {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        let text = PromptTextView(frame: NSRect(x: 0, y: 400, width: 640, height: 80))
        let coordinator = PromptTextEditor.Coordinator()
        text.allowsUndo = true
        text.delegate = coordinator
        content.addSubview(view)
        content.addSubview(text)
        let window = makeWindow(content: content)
        defer { close(window) }

        var restored = [Set<Int>]()
        view.onSetHiddenSolids = { restored.append($0) }
        view.update(mesh: mesh("/tmp/visibility-undo-text.step"), mode: .edges, grid: false, command: nil,
                    selectedSolids: [], hiddenSolids: [])
        view.update(mesh: mesh("/tmp/visibility-undo-text.step"), mode: .edges, grid: false, command: nil,
                    selectedSolids: [], hiddenSolids: [1])
        endEvent()
        XCTAssertTrue(window.makeFirstResponder(text))
        text.insertText("abc", replacementRange: text.selectedRange())
        endEvent()

        // The standard Undo item follows the focus.
        let item = NSMenuItem(title: "Undo", action: undo, keyEquivalent: "z")
        for focus in [view as NSResponder?, nil] {
            XCTAssertTrue(window.makeFirstResponder(focus))
            XCTAssertTrue((window as NSMenuItemValidation).validateMenuItem(item))
            XCTAssertEqual(item.title, "Undo Hide Part", "Typing must not enter the window's undo history.")
        }
        window.perform(undo, with: item)
        XCTAssertEqual(restored, [[]])
        XCTAssertEqual(text.string, "abc")
        XCTAssertTrue(window.makeFirstResponder(text))
        XCTAssertTrue((window as NSMenuItemValidation).validateMenuItem(item))
        XCTAssertEqual(item.title, "Undo Typing")
        window.perform(undo, with: item)
        XCTAssertEqual(text.string, "")
        XCTAssertEqual(restored, [[]], "Undo in the prompt must not change part visibility.")
    }

    /// Ends the current event's automatic undo group, as a run loop pass does.
    @MainActor
    private func endEvent() { RunLoop.current.run(mode: .default, before: Date()) }

    @MainActor
    private func makeWindow(content: NSView) -> NSWindow {
        let window = NSWindow(contentRect: content.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = content
        return window
    }

    @MainActor
    private func close(_ window: NSWindow) {
        window.contentView = nil
        window.close()
    }

    private func mesh(_ path: String) -> PreviewMesh {
        PreviewMesh(vertices: [[-3, -1, 0], [-1, -1, 0], [-1, 1, 0], [-3, 1, 0],
                               [1, -1, 0], [3, -1, 0], [3, 1, 0], [1, 1, 0]],
                    triangles: [[0, 1, 2], [0, 2, 3], [4, 5, 6], [4, 6, 7]], edges: [],
                    bounds: [-3, -1, 0, 3, 1, 0], volume: 1, area: 8, solids: 2, faces: 2,
                    buildSeconds: 0, threads: 1, stepPath: path, triangleSolids: [0, 0, 1, 1])
    }
}
