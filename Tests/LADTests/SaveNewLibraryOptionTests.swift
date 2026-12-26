import AppKit
import XCTest
@testable import LAD

/// Save New copies the library only when asked, and each design remembers
/// the choice.
final class SaveNewLibraryOptionTests: XCTestCase {
    private static let pdf = Data("%PDF-1.7\n1 0 obj << >> endobj\n%%EOF\n".utf8)
    /// Save New is unavailable while an opened design's geometry is built.
    /// Without a CAD runtime that build fails at once; a real one can outlast
    /// the wait.
    private static let python = "/nonexistent/python"

    /// The dialog as the user leaves it.
    private struct Answer {
        var toggleLibrary = false
        var name: String?
    }

    @MainActor
    func testTheDesignRemembersWhetherSaveNewCopiesTheLibrary() async throws {
        // macOS makes no save panel at times, such as while the display sleeps.
        guard NSSavePanel.perform(NSSelectorFromString("savePanel"))?.takeUnretainedValue() is NSSavePanel else {
            throw XCTSkip("macOS made no save panel.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-save-new-library-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root); ProjectPackage.clearSessionCache() }
        let store = ProjectAutosaveStore(rootDirectory: root.appendingPathComponent("autosaves"))
        let state = AppState(autosaveStore: store, python: Self.python, defaults: TestPreferences().defaults)
        state.newProjectWithSubmittedRequest()
        state.addInitialRevision()
        var library = state.library
        let datasheets = try library.addFolder(named: "Datasheets", in: nil, by: .user)
        try library.addDocument(named: "Motor.pdf", data: Self.pdf, in: datasheets, by: .user)
        try state.libraryConnection().update(library)
        state.setLibraryFolderExpanded(datasheets, isExpanded: true)
        await state.prepareToQuit()
        let original = try XCTUnwrap(state.projectURL)

        /// Runs Save New with the dialog answered, and returns whether the
        /// dialog showed the library checked and the new design it saved.
        func saveNew(from state: AppState, _ answer: Answer) async throws -> (shownChecked: Bool, saved: LADProject?) {
            var shownChecked: Bool?
            state.runSaveNewPanel = { panel in
                guard let options = panel.accessoryView as? SaveNewOptionsView,
                      let checkbox = Self.checkbox("Copy library", in: options) else { return nil }
                shownChecked = options.copiesLibrary
                if answer.toggleLibrary { checkbox.performClick(nil) }
                return answer.name.map { root.appendingPathComponent($0, isDirectory: true) }
            }
            var opened: URL?
            state.onOpenProject = { opened = $0 }
            state.saveNewProject()
            let shown = try XCTUnwrap(shownChecked, "Save New shows the library option.")
            guard let name = answer.name else { return (shown, nil) }
            let deadline = ContinuousClock.now + .seconds(10)
            while opened == nil, state.error == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertNil(state.error)
            let url = try XCTUnwrap(opened)
            XCTAssertEqual(url.lastPathComponent, name)
            return (shown, try ProjectStore.read(from: url))
        }

        // Unchecked at first; cancelling leaves it so.
        var result = try await saveNew(from: state, Answer())
        XCTAssertFalse(result.shownChecked)
        XCTAssertFalse(state.hasUnsavedChanges)

        // Unchecked, the new design starts with a new design's library.
        result = try await saveNew(from: state, Answer(name: "Plain.lad"))
        XCTAssertFalse(result.shownChecked)
        let plain = try XCTUnwrap(result.saved)
        XCTAssertEqual(plain.library?.map(\.name).sorted(), ProjectLibrary.defaultFolders.sorted())
        XCTAssertTrue(plain.library?.allSatisfy { $0.isFolder && $0.addedBy == .lad } ?? false)
        XCTAssertNil(plain.libraryExpandedFolderIDs)
        XCTAssertNil(plain.saveNewCopiesLibrary)

        // Checked, it gets the library, and the original remembers the choice.
        result = try await saveNew(from: state, Answer(toggleLibrary: true, name: "With library.lad"))
        XCTAssertFalse(result.shownChecked)
        let copied = try XCTUnwrap(result.saved)
        XCTAssertEqual(copied.library, state.library.items)
        XCTAssertEqual(copied.libraryExpandedFolderIDs, [datasheets])
        XCTAssertNil(copied.saveNewCopiesLibrary, "A new design starts unchecked.")
        await state.prepareToQuit()
        XCTAssertEqual(try ProjectStore.read(from: original).saveNewCopiesLibrary, true)
        XCTAssertEqual(try ProjectStore.decode(ProjectStore.encode(ProjectStore.read(from: original))).saveNewCopiesLibrary, true,
                       "A full copy keeps the choice.")
        result = try await saveNew(from: state, Answer())
        XCTAssertTrue(result.shownChecked)

        // Reopened, the design shows the choice; unchecking it and cancelling keeps that.
        let reopened = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root.appendingPathComponent("autosaves")),
                                python: Self.python, defaults: TestPreferences().defaults)
        reopened.loadProject(try ProjectStore.read(from: original), from: original)
        let deadline = ContinuousClock.now + .seconds(30)
        while !reopened.canSaveNew, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(reopened.canSaveNew, "The reopened design can be saved new: \(reopened.activity)")
        result = try await saveNew(from: reopened, Answer(toggleLibrary: true))
        XCTAssertTrue(result.shownChecked)
        await reopened.prepareToQuit()
        XCTAssertNil(try ProjectStore.read(from: original).saveNewCopiesLibrary)
        result = try await saveNew(from: reopened, Answer())
        XCTAssertFalse(result.shownChecked)

        // Each design has its own choice.
        result = try await saveNew(from: reopened, Answer(toggleLibrary: true))
        XCTAssertTrue(reopened.saveNewCopiesLibrary)
        reopened.newProjectWithSubmittedRequest()
        reopened.addInitialRevision()
        result = try await saveNew(from: reopened, Answer())
        XCTAssertFalse(result.shownChecked)
        await reopened.prepareToQuit()
    }

    @MainActor
    private static func checkbox(_ title: String, in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.title == title { return button }
        return view.subviews.lazy.compactMap { checkbox(title, in: $0) }.first
    }
}
