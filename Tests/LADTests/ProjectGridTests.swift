import Foundation
import XCTest
@testable import LAD

final class ProjectGridTests: XCTestCase {
    @MainActor
    func testInitialGridChangesDoNotSaveAPlaceholderOrLeakBetweenStates() {
        let first = AppState(defaults: TestPreferences().defaults), second = AppState(defaults: TestPreferences().defaults)
        XCTAssertTrue(first.showGrid)
        XCTAssertTrue(second.showGrid)
        first.showGrid = false
        XCTAssertFalse(first.showGrid)
        XCTAssertTrue(second.showGrid)
        XCTAssertNil(first.projectURL)
        XCTAssertNil(first.saveStatus)
        XCTAssertNil(second.projectURL)
        XCTAssertNil(second.saveStatus)
    }

    func testGridVisibilityRoundtripsWithCompleteProject() throws {
        for visible in [false, true] {
            var original = project()
            original.showGrid = visible
            let saved = try SavedProject(original)
            let records = try saved.records()
            XCTAssertEqual(records["showGrid"] as? Bool, visible)
            let restored = try saved.read()
            XCTAssertEqual(restored.showGrid, visible)
            XCTAssertEqual(restored.projectID, original.projectID)
            XCTAssertEqual(restored.projectName, original.projectName)
            XCTAssertEqual(restored.codexSettings, original.codexSettings)
            XCTAssertEqual(restored.messages, original.messages)
            XCTAssertEqual(restored.selectedRevisionID, original.selectedRevisionID)
            XCTAssertEqual(restored.revisions.map(\.id), original.revisions.map(\.id))
            XCTAssertEqual(restored.revisions.map(\.model), original.revisions.map(\.model))
        }
    }

    func testMissingGridPreferenceRemainsUnsetForOlderProjects() throws {
        let original = project()
        let saved = try SavedProject(original)
        let records = try saved.records()
        XCTAssertNil(records["showGrid"])
        var other = project()
        other.showGrid = false
        XCTAssertEqual(try SavedProject(other).read().showGrid, false)
        XCTAssertNil(try saved.read().showGrid,
                     "A file without a preference must not inherit another project's grid choice")
    }

    func testAutosaveRestoreAndCopyKeepEachProjectsGridChoice() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-grid-tests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProjectAutosaveStore(rootDirectory: directory.appendingPathComponent("LAD", isDirectory: true))
        var first = project(), second = project()
        first.projectName = "First grid project"
        second.projectName = "Second grid project"
        first.showGrid = false
        second.showGrid = true
        let firstID = try XCTUnwrap(first.projectID), secondID = try XCTUnwrap(second.projectID)
        let firstURL = try await store.write(project: first, projectID: firstID, title: "First", sequence: 1)
        let secondURL = try await store.write(project: second, projectID: secondID, title: "Second", sequence: 1)
        let restoredFirst = try await store.restoreRecent(preferredURL: firstURL, projectID: firstID)
        let restoredSecond = try await store.restoreRecent(preferredURL: secondURL, projectID: secondID)
        XCTAssertEqual(restoredFirst?.project.showGrid, false)
        XCTAssertEqual(restoredSecond?.project.showGrid, true)
        let copy = directory.appendingPathComponent("Copy.lad")
        try await store.writeCopy(first, to: copy)
        XCTAssertEqual(try ProjectStore.read(from: copy).showGrid, false)
        XCTAssertEqual(try ProjectStore.read(from: secondURL).showGrid, true)
    }

    func testNonBooleanGridPreferencesAreRejected() throws {
        let saved = try SavedProject(project())
        let records = try saved.records()
        let invalidValues: [Any] = ["false", 1, [true]]
        for invalid in invalidValues {
            var changed = records
            changed["showGrid"] = invalid
            try assertRefused(changed)
        }
    }

    private func project() -> LADProject {
        let first = ProjectRevision(model: .bracket)
        var wider = ModelSpec.bracket
        wider.title = "Wider bracket"
        wider.script = wider.script.replacingOccurrences(of: "box(80, 50, 6", with: "box(100, 50, 6")
        let last = ProjectRevision(model: wider)
        return LADProject(messages: [ChatMessage(role: "user", content: "Create a bracket"),
                                     ChatMessage(role: "assistant", content: "Model ready.", phase: "final_answer")],
                          revisions: [first, last], selectedRevisionID: first.id, projectID: UUID(),
                          codexSettings: CodexProjectSettings(model: "design-model", reasoningEffort: "ultra"),
                          projectName: "Workshop bracket")
    }
}
