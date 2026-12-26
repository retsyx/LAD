import Foundation
import XCTest
@testable import LAD

final class AppStateRecentProjectTests: XCTestCase {
    @MainActor
    func testNewProjectIsListedOnceItsInitialRevisionNamesIt() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let recent = RecentProjects(defaults: fixture.defaults)
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: fixture.directory), defaults: TestPreferences().defaults)
        state.onRecentProjectChanged = { recent.record($0, replacing: $1) }
        state.newProjectWithSubmittedRequest()
        await state.prepareToQuit()
        let waitingURL = try XCTUnwrap(state.projectURL)
        XCTAssertEqual(waitingURL.lastPathComponent, "Untitled design.lad")
        state.noteProjectOpened()
        state.loadProject(try ProjectStore.read(from: waitingURL), from: waitingURL)
        await state.prepareToQuit()
        XCTAssertTrue(recent.urls.isEmpty)

        state.addInitialRevision(titled: "Cable clip")
        await state.prepareToQuit()
        let namedURL = try XCTUnwrap(state.projectURL)
        XCTAssertEqual(namedURL.lastPathComponent, "Cable clip.lad")
        XCTAssertEqual(recent.urls, [namedURL])
        XCTAssertFalse(FileManager.default.fileExists(atPath: waitingURL.path))
    }

    @MainActor
    func testProjectRenamedBeforeItsInitialRevisionIsListedOnceItArrives() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let recent = RecentProjects(defaults: fixture.defaults)
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: fixture.directory), defaults: TestPreferences().defaults)
        state.onRecentProjectChanged = { recent.record($0, replacing: $1) }
        state.newProjectWithSubmittedRequest()
        try state.renameProject(to: "Future enclosure")
        await state.prepareToQuit()
        let url = try XCTUnwrap(state.projectURL)
        XCTAssertEqual(url.lastPathComponent, "Future enclosure.lad")
        XCTAssertTrue(recent.urls.isEmpty)

        state.addInitialRevision()
        await state.prepareToQuit()
        XCTAssertEqual(state.projectURL, url)
        XCTAssertEqual(recent.urls, [url])
    }

    @MainActor
    func testQuitCopyIsListedOnlyWithAnInitialRevision() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let recent = RecentProjects(defaults: fixture.defaults)
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: fixture.directory), defaults: TestPreferences().defaults)
        state.onRecentProjectChanged = { recent.record($0, replacing: $1) }
        state.newProjectWithSubmittedRequest()
        try await state.saveProjectForQuit(to: fixture.directory.appendingPathComponent("Waiting copy.lad"))
        XCTAssertTrue(recent.urls.isEmpty)

        state.addInitialRevision()
        let designedURL = fixture.directory.appendingPathComponent("Designed copy.lad")
        try await state.saveProjectForQuit(to: designedURL)
        XCTAssertEqual(recent.urls, [designedURL])
        await state.prepareToQuit()
    }

    @MainActor
    func testClearedRecentListStaysEmptyThroughAutosavesAndCloseFlushUntilExplicitOpen() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let recent = RecentProjects(defaults: fixture.defaults)
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: fixture.directory), defaults: TestPreferences().defaults)
        state.onRecentProjectChanged = { recent.record($0, replacing: $1) }
        state.newProjectWithSubmittedRequest()
        state.addInitialRevision()
        await state.prepareToQuit()
        let savedURL = try XCTUnwrap(state.projectURL)
        XCTAssertEqual(recent.urls, [savedURL])

        recent.clear()
        state.displayMode = .translucent
        state.saveProject()
        await state.prepareToQuit()
        XCTAssertTrue(recent.urls.isEmpty)
        XCTAssertTrue(RecentProjects(defaults: fixture.defaults, initialURL: savedURL).urls.isEmpty)

        state.noteProjectOpened()
        XCTAssertEqual(recent.urls, [savedURL])
    }

    @MainActor
    func testRenameUpdatesRecentReferenceWithoutRetainingTheFormerFilename() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let recent = RecentProjects(defaults: fixture.defaults)
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: fixture.directory), defaults: TestPreferences().defaults)
        state.onRecentProjectChanged = { recent.record($0, replacing: $1) }
        state.newProjectWithSubmittedRequest()
        state.addInitialRevision()
        await state.prepareToQuit()
        let originalURL = try XCTUnwrap(state.projectURL)
        let otherURL = fixture.directory.appendingPathComponent("Other.lad")
        recent.record(otherURL)

        try state.renameProject(to: "Renamed design")
        await state.prepareToQuit()
        let renamedURL = try XCTUnwrap(state.projectURL)
        XCTAssertNotEqual(renamedURL, originalURL)
        XCTAssertEqual(renamedURL.lastPathComponent, "Renamed design.lad")
        XCTAssertEqual(recent.urls, [renamedURL, otherURL])
        XCTAssertFalse(FileManager.default.fileExists(atPath: originalURL.path))
    }

    @MainActor
    func testNewAndLoadedProjectsRetainTheOtherRecentEntries() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let recent = RecentProjects(defaults: fixture.defaults)
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: fixture.directory), defaults: TestPreferences().defaults)
        state.onRecentProjectChanged = { recent.record($0, replacing: $1) }
        state.newProjectWithSubmittedRequest()
        state.addInitialRevision()
        await state.prepareToQuit()
        let firstURL = try XCTUnwrap(state.projectURL)
        state.newProjectWithSubmittedRequest()
        state.addInitialRevision(titled: "Second design")
        await state.prepareToQuit()
        let secondURL = try XCTUnwrap(state.projectURL)
        XCTAssertEqual(recent.urls, [secondURL, firstURL])

        let loadedURL = fixture.directory.appendingPathComponent("Loaded design.lad")
        let revision = ProjectRevision(model: .bracket)
        let project = LADProject(messages: [], revisions: [revision], selectedRevisionID: revision.id, projectID: UUID(),
                                 projectName: "Loaded design")
        try ProjectStore.write(project, to: loadedURL)
        state.loadProject(try ProjectStore.read(from: loadedURL), from: loadedURL)
        await state.prepareToQuit()
        XCTAssertEqual(recent.urls, [loadedURL, secondURL, firstURL])
    }

    private struct Fixture {
        let directory: URL
        let defaults = TestPreferences().defaults

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-recent-state-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
