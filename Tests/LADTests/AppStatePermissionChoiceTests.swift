import AppKit
import XCTest
@testable import LAD

/// Which design an open window's permission choice belongs to.
@MainActor
final class AppStatePermissionChoiceTests: XCTestCase {
    func testAChoiceIsKeptThroughTheFirstSaveRenamesAndALaunch() async throws {
        let fixture = try Fixture(self)
        let state = fixture.state()
        state.newProjectWithSubmittedRequest()
        fixture.choose(.alwaysAllow, in: state)
        XCTAssertFalse(fixture.isRecorded, "The design has no file yet.")
        state.addInitialRevision(titled: "Bracket")
        try await fixture.save(state)
        XCTAssertEqual(fixture.choice(in: state), .alwaysAllow)
        let first = try XCTUnwrap(state.projectURL)

        try state.renameProject(to: "Shelf bracket")
        try await fixture.save(state)
        let renamed = try XCTUnwrap(state.projectURL)
        XCTAssertNotEqual(renamed, first)
        XCTAssertEqual(fixture.choice(in: state), .alwaysAllow)

        // The user renames the open design's file in Finder.
        let last = fixture.designs.appendingPathComponent("My bracket.lad")
        try FileManager.default.moveItem(at: renamed, to: last)
        state.messages.append(ChatMessage(role: "user", content: "Asked here")); state.showGrid.toggle()
        try await fixture.waitUntil("the design is saved there") { !state.hasUnsavedChanges && state.projectURL?.lastPathComponent == "My bracket.lad" }
        XCTAssertEqual(fixture.choice(in: state), .alwaysAllow)

        fixture.relaunch()
        let reopened = try fixture.open(last)
        XCTAssertEqual(fixture.choice(in: reopened), .alwaysAllow)
        try fixture.assertNothingSaved(in: last)
        // Without the record, or on another Mac, it asks.
        try FileManager.default.removeItem(at: fixture.record)
        fixture.relaunch()
        XCTAssertEqual(fixture.choice(in: try fixture.open(last)), .ask)
    }

    func testCopiesStartByAskingAndTheOriginalKeepsItsChoice() async throws {
        let fixture = try Fixture(self)
        let state = try await fixture.savedState(titled: "Bracket")
        let original = try XCTUnwrap(state.projectURL)
        fixture.choose(.alwaysAllow, in: state)

        let copied = fixture.elsewhere.appendingPathComponent("Copied.lad")
        try FileManager.default.copyItem(at: original, to: copied)
        XCTAssertEqual(fixture.choice(in: try fixture.open(copied)), .ask)

        let savedAs = fixture.elsewhere.appendingPathComponent("Saved as.lad")
        state.runSaveAsPanel = { _ in savedAs }
        func saveAs() async throws {
            var listed: URL?
            state.onRecentProjectChanged = { url, _ in listed = url }
            state.saveProject(as: true)
            // Open Recent lists the copy once it is written.
            try await fixture.waitUntil("the copy is saved") { listed == savedAs || state.error != nil }
            XCTAssertNil(state.error)
        }
        try await saveAs()
        let copy = try fixture.open(savedAs)
        XCTAssertEqual(fixture.choice(in: copy), .ask)
        // Saved over a copy that was allowed, the new one has not been asked about.
        fixture.choose(.alwaysAllow, in: copy)
        copy.newProject()
        try await saveAs()
        XCTAssertEqual(fixture.choice(in: try fixture.open(savedAs)), .ask)

        let savedNew = fixture.elsewhere.appendingPathComponent("Saved new.lad")
        state.runSaveNewPanel = { _ in savedNew }
        var opened: URL?
        state.onOpenProject = { opened = $0 }
        state.saveNewProject()
        try await fixture.waitUntil("the new design is saved") { opened != nil || state.error != nil }
        XCTAssertEqual(fixture.choice(in: try fixture.open(try XCTUnwrap(opened))), .ask)
        XCTAssertEqual(fixture.choice(in: state), .alwaysAllow)
        XCTAssertEqual(fixture.choice(in: try fixture.open(original)), .alwaysAllow)
    }

    func testAWindowTurnsToTheChoiceOfTheDesignItOpens() async throws {
        let fixture = try Fixture(self)
        let first = try await fixture.savedState(titled: "First"), second = try await fixture.savedState(titled: "Second")
        let files = try [first, second].map { try XCTUnwrap($0.projectURL) }
        // A copy that shares the design's identity.
        let copy = fixture.elsewhere.appendingPathComponent("First.lad")
        try FileManager.default.copyItem(at: files[0], to: copy)
        fixture.choose(.alwaysAllow, in: first)
        fixture.choose(.alwaysDeny, in: second)

        let window = fixture.state()
        window.newProject()
        fixture.choose(.alwaysAllow, in: window)
        for _ in 0..<2 {
            for (file, choice) in [(files[0], AgentPermissionPolicy.alwaysAllow), (files[1], .alwaysDeny), (files[0], .alwaysAllow), (copy, .ask), (files[0], .alwaysAllow), (copy, .ask)] {
                window.loadProject(try ProjectAutosaveStore.readProject(from: file), from: file)
                XCTAssertEqual(fixture.choice(in: window), choice, file.path)
                XCTAssertEqual([first, second].map(fixture.choice(in:)), [.alwaysAllow, .alwaysDeny])
            }
            window.newProject()
            XCTAssertEqual(fixture.choice(in: window), .ask)
        }
        // Windows on the same design agree.
        let again = try fixture.open(files[0])
        fixture.choose(.ask, in: again)
        XCTAssertEqual(fixture.choice(in: first), .ask)
        XCTAssertEqual(fixture.choice(in: second), .alwaysDeny)
    }

    func testAChoiceIsTheDesignsAndNotItsAgents() async throws {
        let fixture = try Fixture(self)
        let state = try await fixture.savedState(titled: "Bracket")
        fixture.choose(.alwaysDeny, in: state)
        for vendor in AgentVendor.allCases {
            state.selectAgentVendor(vendor)
            XCTAssertEqual(fixture.choice(in: state), .alwaysDeny)
        }
        try await fixture.save(state)
        try? FileManager.default.removeItem(at: fixture.sessions)
        fixture.relaunch()
        XCTAssertEqual(fixture.choice(in: try fixture.open(try XCTUnwrap(state.projectURL))), .alwaysDeny)
    }

    @MainActor
    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-permission-choice-\(UUID().uuidString)", isDirectory: true)
        var designs: URL { root.appendingPathComponent("LAD", isDirectory: true) }
        var elsewhere: URL { root.appendingPathComponent("Elsewhere", isDirectory: true) }
        var record: URL { root.appendingPathComponent("Caches/permissions.json") }
        var sessions: URL { root.appendingPathComponent("Caches/Agents", isDirectory: true) }
        var isRecorded: Bool { FileManager.default.fileExists(atPath: record.path) }
        private let preferences = TestPreferences(codex: "/nonexistent/codex")
        private var permissions: AgentPermissionController!
        private var states: [AppState] = []

        init(_ test: XCTestCase) throws {
            for folder in [designs, elsewhere] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            relaunch()
            test.addTeardownBlock { @MainActor [self] in
                for state in states { state.cancel(); state.newProject() }
                try? FileManager.default.removeItem(at: root)
                ProjectPackage.clearSessionCache()
            }
        }

        /// What LAD's next launch knows of the choices.
        func relaunch() { permissions = AgentPermissionController(choices: AgentPermissionChoices(url: record)) }

        func state() -> AppState {
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: designs), python: "/nonexistent/python",
                                 geometryCache: nil, defaults: preferences.defaults, permissionController: permissions)
            states.append(state)
            return state
        }

        func open(_ file: URL) throws -> AppState {
            let state = state()
            state.loadProject(try ProjectAutosaveStore.readProject(from: file), from: file)
            return state
        }

        func savedState(titled title: String) async throws -> AppState {
            let state = state()
            state.newProjectWithSubmittedRequest()
            state.addInitialRevision(titled: title)
            try await save(state)
            return state
        }

        func save(_ state: AppState) async throws {
            await state.prepareToQuit()
            XCTAssertFalse(state.hasUnsavedChanges, state.saveStatus ?? "")
        }

        func choose(_ choice: AgentPermissionPolicy, in state: AppState) { state.permissions.choose(choice, for: state.permissionProject) }
        func choice(in state: AppState) -> AgentPermissionPolicy { state.permissions.choice(for: state.permissionProject) }

        /// Neither the saved design nor its files mention a choice.
        func assertNothingSaved(in design: URL) throws {
            let files = try XCTUnwrap(FileManager.default.enumerator(at: design, includingPropertiesForKeys: [.isRegularFileKey])?.allObjects as? [URL])
            XCTAssertFalse(files.isEmpty)
            for file in files where try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                XCTAssertNil(try Data(contentsOf: file).range(of: Data("alwaysAllow".utf8)), file.path)
            }
        }

        func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(20)
            while !condition() {
                guard ContinuousClock.now < deadline else { throw LADError.message("It did not happen that \(what).") }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
    }
}
