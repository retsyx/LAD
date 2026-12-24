import Foundation
import XCTest
@testable import LAD

/// A design dropped on a window takes the place of the one shown there only
/// once everything in that one is in its file.
@MainActor
final class ProjectWindowReplacementTests: XCTestCase {
    // MARK: A save that fails

    func testAConflictNamesTheDesignThatCouldNotBeSavedAndDroppingAgainWorksOnceSolved() async throws {
        let fixture = try Fixture(self)
        let source = try fixture.design("Bracket"), dropped = try fixture.design("Lid"), state = try fixture.loaded(source)
        try await fixture.waitUntil("the design is open") { !state.hasUnsavedChanges }
        let window = fixture.open(state)
        var project = try ProjectStore.read(from: source, caching: false)
        project.messages.append(ChatMessage(role: "user", content: "Asked elsewhere"))
        // Before the file is looked at again.
        state.messages.append(ChatMessage(role: "user", content: "Asked here"))
        try ProjectStore.write(project, to: source, thumbnail: nil)

        for attempt in 1...2 {
            state.error = nil
            fixture.coordinator.replaceProject(at: dropped, in: window.id)
            try await fixture.waitUntil("the window says why") { state.error != nil || window.session.state !== state }
            let conflict = try XCTUnwrap(state.saveConflict)
            XCTAssertEqual(state.error, "“Lid” was not opened because “Bracket” in this window could not be saved. \(conflict.localizedDescription)")
            XCTAssertTrue(window.session.state === state)
            if attempt == 1 { XCTAssertNotNil(state.unpresentedSaveConflict, "The window asks which version to keep") }
            XCTAssertTrue(fixture.requests.isEmpty)
            XCTAssertEqual(state.messages.map(\.content), ["Make a Bracket", "Asked here"])
            try await state.resolveSaveConflict(.cancel)
        }

        try await state.resolveSaveConflict(.keepBoth)
        XCTAssertEqual(state.messages.map(\.content), ["Make a Bracket", "Asked elsewhere"])
        fixture.coordinator.replaceProject(at: dropped, in: window.id)
        try await fixture.waitUntil("the design shows") { window.session.state !== state }
        XCTAssertEqual(window.session.state.messages.map(\.content), ["Make a Lid"])
        XCTAssertNil(window.session.state.error)
    }

    func testAFailedSaveNamesTheDesignsOfTheSameName() async throws {
        let fixture = try Fixture(self)
        let source = try fixture.design("Bracket"), state = try fixture.loaded(source)
        let dropped = try fixture.design("Bracket", in: "Elsewhere")
        try await fixture.waitUntil("the design is open") { !state.hasUnsavedChanges }
        state.saveRetryDelays = .seconds(3_600)...(.seconds(3_600))
        let window = fixture.open(state)
        state.prompt = "Typed here"
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: source.path)
        fixture.coordinator.replaceProject(at: dropped, in: window.id)
        try await fixture.waitUntil("the window says why") { state.error != nil || window.session.state !== state }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: source.path)
        XCTAssertTrue(state.error?.hasPrefix("“Bracket” was not opened because “Bracket” in this window could not be saved. ") == true, state.error ?? "none")
        XCTAssertTrue(window.session.state === state)
        XCTAssertEqual(state.prompt, "Typed here")
        XCTAssertTrue(state.hasUnsavedChanges)

        state.error = nil
        fixture.coordinator.replaceProject(at: dropped, in: window.id)
        try await fixture.waitUntil("the design shows") { window.session.state !== state }
        XCTAssertEqual(window.session.sourceURL, ProjectFileOrigin.canonicalURL(dropped))
        XCTAssertEqual(try ProjectStore.read(from: source, caching: false).draftPrompt, "Typed here")
    }

    func testAnUnreadableDesignIsNamedAndNothingElseHappens() async throws {
        for draft in [false, true] {
            let fixture = try Fixture(self)
            let dropped = try fixture.design("Lid"), state = draft ? fixture.state() : try fixture.loaded(try fixture.design("Bracket"))
            if draft { state.start(restoringRecent: false); state.prompt = "Make a box" }
            else { try await fixture.waitUntil("the design is open") { !state.hasUnsavedChanges } }
            try Data("damaged".utf8).write(to: dropped.appendingPathComponent("project.json"))
            let window = fixture.open(state)
            fixture.coordinator.replaceProject(at: dropped, in: window.id)
            try await fixture.waitUntil("the window says why") { state.error != nil }
            XCTAssertTrue(state.error?.hasPrefix("Unable to open “Lid”. ") == true, state.error ?? "none")
            XCTAssertTrue(window.session.state === state)
            XCTAssertTrue(fixture.requests.isEmpty)
            XCTAssertEqual(state.prompt, draft ? "Make a box" : "")
        }
    }

    // MARK: Fixture

    @MainActor
    private final class Fixture {
        let root: URL
        let coordinator: ProjectWindowCoordinator
        private(set) var requests: [ProjectWindowRequest] = []
        private let preferences: TestPreferences
        private let codex: FakeCodex
        private let store: ProjectAutosaveStore
        private var states: [AppState] = []
        private var designs: URL { root.appendingPathComponent("LAD", isDirectory: true) }

        init(_ test: XCTestCase) throws {
            root = ProjectFileOrigin.canonicalURL(FileManager.default.temporaryDirectory)
                .appendingPathComponent("LAD-replacement-\(UUID())", isDirectory: true)
            let designs = root.appendingPathComponent("LAD", isDirectory: true)
            try FileManager.default.createDirectory(at: designs, withIntermediateDirectories: true)
            codex = try FakeCodex(responseJSON: #"{"status":"message","message":"Done.","model":null,"assetIDs":[]}"#)
            let preferences = TestPreferences(codex: codex.executable.path)
            self.preferences = preferences
            store = ProjectAutosaveStore(rootDirectory: designs)
            coordinator = ProjectWindowCoordinator(defaults: preferences.defaults, saveUnsavedProject: { _ in
                XCTFail("Every design saves")
                return true
            }, loadProject: { project, url in
                let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: designs), python: "/missing/python",
                                     geometryCache: nil, defaults: preferences.defaults)
                state.loadProject(project, from: url)
                return state
            })
            coordinator.onReopenProjectWindow = { [unowned self] in requests.append($0) }
            coordinator.finishLaunching()
            test.addTeardownBlock { @MainActor [self] in
                coordinator.onReopenProjectWindow = nil
                for state in states { state.cancel(); state.newProject() }
                codex.remove()
                try? FileManager.default.removeItem(at: root)
                ProjectPackage.clearSessionCache()
            }
        }

        func state() -> AppState {
            let state = AppState(autosaveStore: store, thumbnailRenderer: { _, _ in throw CancellationError() },
                                 geometryCache: nil, defaults: preferences.defaults)
            states.append(state)
            return state
        }

        func loaded(_ url: URL) throws -> AppState {
            let state = state()
            state.loadProject(try ProjectAutosaveStore.readProject(from: url), from: url)
            return state
        }

        func design(_ name: String, in folder: String? = nil) throws -> URL {
            let directory = folder.map { root.appendingPathComponent($0, isDirectory: true) } ?? designs
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("\(name).lad")
            try ProjectStore.write(LADProject(messages: [ChatMessage(role: "user", content: "Make a \(name)")], revisions: [],
                                              selectedRevisionID: nil, projectID: UUID(),
                                              codexSettings: CodexProjectSettings(vendor: .codex, model: "model", reasoningEffort: "high"),
                                              projectName: name), to: url)
            return url
        }

        func open(_ state: AppState) -> (session: ProjectWindowSession, id: UUID) {
            let session = ProjectWindowSession(state: state), id = UUID()
            coordinator.register(session, id: id, sourceURL: state.projectURL)
            return (session, id)
        }

        func waitUntil(_ description: String, file: StaticString = #filePath, line: UInt = #line,
                       _ condition: () throws -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(15)
            while try !condition() {
                guard ContinuousClock.now < deadline else {
                    XCTFail("Timed out waiting until \(description).", file: file, line: line)
                    throw CancellationError()
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }
}
