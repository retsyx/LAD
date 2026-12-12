import AppKit
import XCTest
@testable import LAD

/// The library's Markdown documents open in LAD, in panes that follow the
/// library and close with the document or its design.
@MainActor
final class ProjectLibraryViewerTests: XCTestCase {
    private func makeState() async throws -> (AppState, root: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-viewer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root); ProjectPackage.clearSessionCache() }
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root.appendingPathComponent("autosaves")))
        state.newProject()
        return (state, root)
    }

    private func waitFor(_ condition: () -> Bool, _ message: String) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), message)
    }

    private static func find<View: NSView>(_ type: View.Type, in view: NSView?) -> View? {
        guard let view else { return nil }
        if let found = view as? View { return found }
        for subview in view.subviews { if let found = find(type, in: subview) { return found } }
        return nil
    }

    private func key(_ characters: String, _ modifiers: NSEvent.ModifierFlags = [], code: UInt16, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                       windowNumber: window.windowNumber, context: nil, characters: characters,
                                       charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    func testOnlyMarkdownDocumentsOpenInLAD() {
        for name in ["Notes.md", "SPEC.MD", "Plan.markdown"] { XCTAssertTrue(ProjectLibraryViewers.shows(name), name) }
        for name in ["Notes.txt", "Motor.pdf", "md", "Notes.md.pdf"] { XCTAssertFalse(ProjectLibraryViewers.shows(name), name) }
    }

    func testDocumentTextIsReadAsUTF8OrMarkedUTF16() {
        XCTAssertEqual(ProjectLibraryViewerController.string(Data("\u{FEFF}# Notes".utf8)), "# Notes")
        XCTAssertEqual(ProjectLibraryViewerController.string(Data("Ø 12 mm".utf8)), "Ø 12 mm")
        XCTAssertEqual(ProjectLibraryViewerController.string(try XCTUnwrap("# Notes".data(using: .utf16))), "# Notes")
    }

    func testADocumentWithThousandsOfTablesScrollsToItsEnd() throws {
        let table = "| Part | Material | Mass |\n|:--|:--|--:|\n| Lid | PETG | 32 g |\n| Base | PETG | 61 g |\n\n"
        let text = ConversationMarkdown.format(String(repeating: table, count: 4_000), reflowing: true)
        let view = ProjectLibraryDocumentTextView()
        let manager = try XCTUnwrap(view.layoutManager as? ProjectLibraryDocumentLayoutManager)
        XCTAssertTrue(manager.allowsNonContiguousLayout, "Only the text in view is laid out.")
        view.isVerticallyResizable = true
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 500))
        scroll.documentView = view
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 500)
        view.show(text)
        view.scrollToEndOfDocument(nil)
        let container = try XCTUnwrap(view.textContainer)
        manager.ensureLayout(forBoundingRect: scroll.documentVisibleRect, in: container)
        let shown = manager.characterRange(forGlyphRange: manager.glyphRange(forBoundingRect: scroll.documentVisibleRect, in: container),
                                           actualGlyphRange: nil)
        XCTAssertEqual(NSMaxRange(shown), text.length, "The end of the document shows.")
    }

    /// Inline code, selections and found text draw under their text, past
    /// the margin around the document.
    func testTextBackgroundsDrawUnderTheirText() throws {
        let view = ProjectLibraryDocumentTextView()
        view.textContainerInset = NSSize(width: 20, height: 16)
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 80)
        view.show(NSAttributedString(string: "Highlighted", attributes: [.font: ConversationText.font, .foregroundColor: NSColor.clear,
                                                                         .backgroundColor: NSColor.red]))
        let manager = try XCTUnwrap(view.layoutManager as? ConversationLayoutManager)
        manager.ensureLayout(for: try XCTUnwrap(view.textContainer))
        let laidOut = try XCTUnwrap(manager.highlightRects(for: NSRange(location: 0, length: 11)).first)
        let drawn = laidOut.offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y)
        XCTAssertFalse(drawn.contains(NSPoint(x: laidOut.midX, y: laidOut.midY)))
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
        func alpha(at point: NSPoint) -> CGFloat {
            bitmap.colorAt(x: Int(point.x * scale), y: Int(point.y * scale))?.alphaComponent ?? 0
        }
        XCTAssertEqual(alpha(at: NSPoint(x: drawn.midX, y: drawn.midY)), 1, accuracy: 0.01)
        XCTAssertEqual(alpha(at: NSPoint(x: laidOut.midX, y: laidOut.midY)), 0, accuracy: 0.01)
    }

    func testTheEndOfALongTableShowsWithoutTheRowsAbove() throws {
        let rows = (1...4_000).map { "| Lid \($0) | PETG | \($0) g |" }.joined(separator: "\n")
        let text = ConversationMarkdown.format("| Part | Material | Mass |\n|:--|:--|--:|\n\(rows)\n", reflowing: true)
        let view = ProjectLibraryDocumentTextView()
        let manager = try XCTUnwrap(view.layoutManager)
        view.isVerticallyResizable = true
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 500))
        scroll.documentView = view
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 500)
        view.show(text)
        let container = try XCTUnwrap(view.textContainer)
        for width: CGFloat in [600, 500] {
            view.setFrameSize(NSSize(width: width, height: view.frame.height))
            view.scrollToEndOfDocument(nil)
            manager.ensureLayout(forBoundingRect: scroll.documentVisibleRect, in: container)
            let shown = manager.characterRange(forGlyphRange: manager.glyphRange(forBoundingRect: scroll.documentVisibleRect, in: container),
                                               actualGlyphRange: nil)
            XCTAssertEqual(NSMaxRange(shown), text.length, "The end of the table shows at width \(width).")
            XCTAssertLessThan(manager.firstUnlaidCharacterIndex(), text.length / 2, "The rows above are left for later at width \(width).")
        }
    }

    func testAMarkdownDocumentOpensInLADAndFollowsTheLibrary() async throws {
        let (state, root) = try await makeState()
        try Data("# Notes\nAnodize\nblack.\n".utf8).write(to: root.appendingPathComponent("Notes.md"))
        try Data("Plain\n".utf8).write(to: root.appendingPathComponent("Plan.markdown"))
        _ = await state.addLibraryFiles([root.appendingPathComponent("Notes.md"), root.appendingPathComponent("Plan.markdown")], to: nil)
        let notes = try XCTUnwrap(try state.library.item(atPath: "Notes.md")?.id)
        let plan = try XCTUnwrap(try state.library.item(atPath: "Plan.markdown")?.id)
        var opened = [(file: URL, application: URL)]()
        state.openLibraryFile = { opened.append(($0, $1)) }

        let library = ProjectLibraryPanelController()
        library.toggle(state: state, owner: nil)
        defer { library.close() }
        let libraryPanel = try XCTUnwrap(library.panel)
        var outline: ProjectLibraryOutlineView?
        try await waitFor({
            libraryPanel.contentView?.layoutSubtreeIfNeeded()
            outline = Self.find(ProjectLibraryOutlineView.self, in: libraryPanel.contentView)
            return outline.map { view in
                (0..<view.numberOfRows).contains { (view.item(atRow: $0) as? ProjectLibraryOutline.Coordinator.Node)?.id == notes }
            } ?? false
        }, "The pane lists the document.")
        let view = try XCTUnwrap(outline)
        let row = try XCTUnwrap((0..<view.numberOfRows).first { (view.item(atRow: $0) as? ProjectLibraryOutline.Coordinator.Node)?.id == notes })
        view.selectRowIndexes([row], byExtendingSelection: false)
        libraryPanel.makeFirstResponder(view)
        view.keyDown(with: try key("\r", code: 36, in: libraryPanel))

        try await waitFor({ library.viewers.viewer(for: notes)?.isVisible == true }, "Return opens the document in LAD.")
        let viewer = try XCTUnwrap(library.viewers.viewer(for: notes))
        let panel = try XCTUnwrap(viewer.panel)
        XCTAssertEqual(panel.title, "Notes.md")
        XCTAssertTrue(opened.isEmpty, "No other app opens it.")
        var text: ProjectLibraryDocumentTextView?
        try await waitFor({
            panel.contentView?.layoutSubtreeIfNeeded()
            text = Self.find(ProjectLibraryDocumentTextView.self, in: panel.contentView)
            return text?.string == "Notes\nAnodize black."
        }, "The document shows formatted, its paragraph's lines joined.")
        let textView = try XCTUnwrap(text)

        // Opening it again brings the same pane forward.
        library.viewers.show(notes, state: state, owner: nil)
        XCTAssertTrue(library.viewers.viewer(for: notes) === viewer)

        // Command-F finds in the document.
        let scroll = try XCTUnwrap(textView.enclosingScrollView)
        XCTAssertFalse(scroll.isFindBarVisible)
        XCTAssertFalse(textView.performKeyEquivalent(with: try key("o", .command, code: 31, in: panel)), "Command-O stays the app's Open Design.")
        XCTAssertTrue(textView.performKeyEquivalent(with: try key("f", .command, code: 3, in: panel)))
        XCTAssertTrue(scroll.isFindBarVisible)

        // The pane follows the document's contents and name.
        let connection = state.libraryConnection()
        var edited = try connection.library()
        try edited.addDocument(named: "Notes.md", data: Data("# Notes\nAnodize red.\n".utf8), in: nil, by: .agent, replacing: true)
        try connection.update(edited)
        try await waitFor({ textView.string == "Notes\nAnodize red." }, "The pane shows the document's new contents.")
        try state.renameLibraryItem(notes, to: "Finish.md")
        try await waitFor({ panel.title == "Finish.md" }, "The pane follows the document's name.")

        // The pane's button opens the document in another app.
        let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        viewer.openElsewhere(with: textEdit)
        try await waitFor({ !opened.isEmpty }, "The document opens in the chosen app.")
        XCTAssertEqual(opened.first?.application, textEdit)
        XCTAssertEqual(opened.first?.file.lastPathComponent, "Finish.md")

        // Hiding the library leaves documents open; deleting a document closes its pane.
        library.hide()
        XCTAssertTrue(viewer.isVisible)
        state.removeLibraryItems([notes])
        try await waitFor({ library.viewers.viewer(for: notes) == nil && viewer.panel == nil }, "Deleting the document closes its pane.")

        // Closing the design's library closes every document.
        library.viewers.show(plan, state: state, owner: nil)
        let planViewer = try XCTUnwrap(library.viewers.viewer(for: plan))
        XCTAssertTrue(planViewer.isVisible)
        library.close()
        XCTAssertNil(library.viewers.viewer(for: plan))
        XCTAssertFalse(planViewer.isVisible)
        await state.prepareToQuit()
    }
}
