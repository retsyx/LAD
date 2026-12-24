import AppKit
import XCTest
@testable import LAD

/// Save Design As writes a copy. What the window says about saving goes on
/// telling of the design's own file.
@MainActor
final class AppStateSaveCopyTests: XCTestCase {
    func testAFailedCopyLeavesTheSavedDesignSaved() async throws {
        let fixture = try await Fixture(self), state = fixture.state
        var statuses: [String?] = []
        let observation = ObservationRecorder({ state.saveStatus }) { statuses.append($0) }
        let saves = state.startedSaves
        try fixture.setCopiesWritable(false)
        state.saveProject(as: true)
        XCTAssertNil(state.saveStatus)
        try await fixture.waitUntil("the copy fails") { state.error != nil }
        XCTAssertTrue(state.error?.hasPrefix("Could not save “Copy”. ") == true, state.error ?? "")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(statuses, [])
        XCTAssertFalse(state.hasUnsavedChanges)
        XCTAssertFalse(state.retriesSave)
        XCTAssertEqual(state.startedSaves, saves)
        XCTAssertEqual(state.agentPersistenceStatus["status"] as? String, "saved")
        XCTAssertNil(state.agentPersistenceStatus["error"])
        withExtendedLifetime(observation) {}
    }

    func testACopyLeavesAFailedSaveToBeTriedAgain() async throws {
        let fixture = try await Fixture(self), state = fixture.state
        state.saveRetryDelays = .seconds(3_600)...(.seconds(3_600))
        try fixture.setWritable(false)
        state.messages.append(ChatMessage(role: "user", content: "Asked here"))
        state.showGrid = false
        try await fixture.waitUntil("the save fails") { state.retriesSave }
        let message = try XCTUnwrap(state.saveStatus), saves = state.startedSaves
        for writable in [false, true] {
            try fixture.setCopiesWritable(writable)
            try await fixture.saveCopy()
            XCTAssertEqual(state.error == nil, writable)
            XCTAssertEqual(state.saveStatus, message)
            XCTAssertTrue(state.hasUnsavedChanges)
            XCTAssertTrue(state.retriesSave)
            XCTAssertEqual(state.startedSaves, saves)
        }
        XCTAssertEqual(try fixture.messages(at: fixture.copy).last, "Asked here")
        try fixture.setWritable(true)
        state.retrySave()
        try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges }
        XCTAssertEqual(try fixture.messages(at: fixture.url).last, "Asked here")
    }

    func testACopyLeavesAConflictToBeAnswered() async throws {
        let fixture = try await Fixture(self), state = fixture.state
        try await fixture.makeConflict()
        let conflict = try XCTUnwrap(state.saveConflict), bytes = try ProjectStore.readArchive(from: fixture.url)
        for writable in [false, true] {
            try fixture.setCopiesWritable(writable)
            try await fixture.saveCopy()
            XCTAssertEqual(state.error == nil, writable)
            XCTAssertEqual(state.saveStatus, "Not saved: \(conflict.localizedDescription)")
            XCTAssertEqual(state.saveConflict, conflict)
            XCTAssertTrue(state.hasUnsavedChanges)
        }
        XCTAssertEqual(try fixture.messages(at: fixture.copy).last, "Asked here")
        XCTAssertEqual(try ProjectStore.readArchive(from: fixture.url), bytes)
        try await state.resolveSaveConflict(.overwrite)
        XCTAssertNil(state.saveStatus)
        XCTAssertEqual(try fixture.messages(at: fixture.url).last, "Asked here")
    }

    func testReplacingTheDesignsOwnFileSettlesItsConflict() async throws {
        let fixture = try await Fixture(self), state = fixture.state
        try await fixture.makeConflict()
        state.runSaveAsPanel = { _ in fixture.url }
        state.saveProject(as: true)
        try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges || state.error != nil }
        XCTAssertNil(state.error)
        XCTAssertNil(state.saveConflict)
        XCTAssertNil(state.saveStatus)
        XCTAssertEqual(try fixture.messages(at: fixture.url), ["Make a bracket", "Asked here"])
        state.messages.append(ChatMessage(role: "user", content: "Asked later"))
        state.showGrid.toggle()
        try await fixture.waitUntil("the later change is saved") { !state.hasUnsavedChanges }
        XCTAssertNil(state.saveConflict)
        XCTAssertEqual(try fixture.messages(at: fixture.url).last, "Asked later")
    }

    func testADesignSavedElsewhereAtQuitGoesOnSavingThereAfterAConflict() async throws {
        let fixture = try await Fixture(self), state = fixture.state
        try await fixture.makeConflict()
        let bytes = try ProjectStore.readArchive(from: fixture.url)
        try fixture.setCopiesWritable(false)
        let message = try XCTUnwrap(state.saveStatus)
        do {
            try await state.saveProjectForQuit(to: fixture.copy)
            XCTFail("The folder can't be written")
        } catch {}
        XCTAssertEqual(state.saveStatus, message, "The caller reports the other place's failure")
        XCTAssertNotNil(state.saveConflict)
        try fixture.setCopiesWritable(true)
        try await state.saveProjectForQuit(to: fixture.copy)
        XCTAssertNil(state.saveConflict)
        XCTAssertNil(state.unpresentedSaveConflict)
        XCTAssertNil(state.saveStatus)
        XCTAssertFalse(state.hasUnsavedChanges)
        // Another design canceled quitting, and work goes on.
        state.messages.append(ChatMessage(role: "user", content: "Asked later"))
        state.showGrid.toggle()
        try await fixture.waitUntil("the later change is saved") { !state.hasUnsavedChanges }
        XCTAssertEqual(try fixture.messages(at: fixture.copy).last, "Asked later")
        XCTAssertEqual(try ProjectStore.readArchive(from: fixture.url), bytes)
    }

    @MainActor
    private final class Fixture {
        let url: URL
        let copy: URL
        let state: AppState

        init(_ test: XCTestCase) async throws {
            // Save panels have no instance to configure in some window-server states.
            guard NSSavePanel.perform(NSSelectorFromString("savePanel"))?.takeUnretainedValue() is NSSavePanel else {
                throw XCTSkip("macOS made no save panel.")
            }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-save-copy-\(UUID())", isDirectory: true)
            let copies = root.appendingPathComponent("Copies", isDirectory: true)
            try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: true)
            url = root.appendingPathComponent("Design.lad")
            copy = copies.appendingPathComponent("Copy.lad")
            state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root), python: "/nonexistent/python",
                             defaults: TestPreferences(codex: "/nonexistent/codex").defaults)
            let project = LADProject(messages: [ChatMessage(role: "user", content: "Make a bracket")], revisions: [],
                                     selectedRevisionID: nil, projectID: UUID(), projectName: "Design")
            try ProjectStore.write(project, to: url)
            state.loadProject(try ProjectAutosaveStore.readProject(from: url), from: url)
            state.runSaveAsPanel = { [copy] _ in copy }
            test.addTeardownBlock { @MainActor [self] in
                try? setWritable(true); try? setCopiesWritable(true)
                state.cancel(); state.newProject()
                try? FileManager.default.removeItem(at: root)
            }
            try await waitUntil("the design is open and saved") { !self.state.isWorking && !self.state.hasUnsavedChanges }
        }

        func setWritable(_ writable: Bool) throws { try Self.setWritable(writable, url) }
        func setCopiesWritable(_ writable: Bool) throws { try Self.setWritable(writable, copy.deletingLastPathComponent()) }

        private static func setWritable(_ writable: Bool, _ folder: URL) throws {
            try FileManager.default.setAttributes([.posixPermissions: writable ? 0o755 : 0o555], ofItemAtPath: folder.path)
        }

        /// Until the copy is written or could not be.
        func saveCopy() async throws {
            state.error = nil
            state.saveProject(as: true)
            try await waitUntil("the copy ends") { self.state.error != nil || FileManager.default.fileExists(atPath: self.copy.path) }
            try await Task.sleep(for: .milliseconds(100))
        }

        /// Both sides hold a request the other lacks.
        func makeConflict() async throws {
            var project = try ProjectStore.read(from: url, caching: false)
            project.messages.append(ChatMessage(role: "user", content: "Asked elsewhere"))
            try ProjectStore.write(project, to: url)
            state.messages.append(ChatMessage(role: "user", content: "Asked here"))
            state.showGrid.toggle()
            try await waitUntil("the design asks") { self.state.saveConflict != nil }
        }

        func messages(at url: URL) throws -> [String] {
            try ProjectStore.read(from: url, caching: false).messages.map(\.content)
        }

        func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(30)
            while !condition() {
                guard ContinuousClock.now < deadline else {
                    throw LADError.message("Timed out waiting until \(what). Status: \(state.saveStatus ?? "none"), error: \(state.error ?? "none")")
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }
}
