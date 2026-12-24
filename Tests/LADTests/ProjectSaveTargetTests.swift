import AppKit
import XCTest
@testable import LAD

/// Saving a design never replaces one that another window has.
@MainActor
final class ProjectSaveTargetTests: XCTestCase {
    private static let openElsewhere = "“Shelf” is open in another window. Choose another name or place."

    func testSaveNewLeavesADesignInAnotherWindowAlone() async throws {
        let fixture = try Fixture(self)
        let shelf = try await fixture.design(named: "Shelf"), bracket = try await fixture.design(named: "Bracket")
        let file = try XCTUnwrap(shelf.projectURL), before = try fixture.contents(of: file)
        XCTAssertEqual(fixture.refusalInPanel(of: bracket, at: file), Self.openElsewhere)
        try await fixture.saveNew(bracket, at: file)
        XCTAssertEqual(bracket.error, "Could not save the new design. \(Self.openElsewhere)")
        XCTAssertEqual(try fixture.contents(of: file), before)
        XCTAssertEqual(fixture.opened, [])
        // The other window goes on without a conflict.
        shelf.addInitialRevision(titled: "Taller shelf")
        await shelf.prepareToQuit()
        XCTAssertFalse(shelf.hasUnsavedChanges, shelf.saveStatus ?? "")
        XCTAssertNil(shelf.saveConflict)
        XCTAssertEqual(try ProjectStore.read(from: file, caching: false).revisions.map(\.model.title), ["shelf", "Taller shelf"])

        // The same panel takes another name.
        bracket.error = nil
        try await fixture.saveNew(bracket, at: fixture.elsewhere.appendingPathComponent("Shelf.lad"))
        XCTAssertNil(bracket.error)
        XCTAssertEqual(fixture.opened.map(\.lastPathComponent), ["Shelf.lad"])
    }

    func testSaveDesignAsLeavesADesignInAnotherWindowAlone() async throws {
        let fixture = try Fixture(self)
        let shelf = try await fixture.design(named: "Shelf"), bracket = try await fixture.design(named: "Bracket")
        let file = try XCTUnwrap(shelf.projectURL), before = try fixture.contents(of: file), saves = bracket.startedSaves
        var refusal: String?
        bracket.runSaveAsPanel = { panel in refusal = Self.refusal(panel, file); return file }
        bracket.saveProject(as: true)
        XCTAssertEqual(refusal, Self.openElsewhere)
        XCTAssertEqual(bracket.error, Self.openElsewhere)
        XCTAssertEqual(bracket.startedSaves, saves)
        XCTAssertNil(bracket.saveStatus, "The design itself is saved.")
        XCTAssertFalse(bracket.hasUnsavedChanges)
        XCTAssertEqual(try fixture.contents(of: file), before)
    }

    func testSavingAtQuitLeavesADesignInAnotherWindowAloneAndAsksAgain() async throws {
        let fixture = try Fixture(self)
        let shelf = try await fixture.design(named: "Shelf"), bracket = try await fixture.design(named: "Bracket")
        let file = try XCTUnwrap(shelf.projectURL), free = fixture.elsewhere.appendingPathComponent("Rescued.lad")
        var failures: [String] = [], places = [file, free]
        fixture.saveAtQuit = { state in
            await ProjectQuitSave.save(state, chooseAction: { _ in .save }, chooseURL: { _ in places.removeFirst() },
                                       onFailure: { failures.append($0.localizedDescription) })
        }
        // Its own file can't be written from now on.
        let own = try XCTUnwrap(bracket.projectURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: own.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: own.path) }
        bracket.prompt = "Unsaved"
        let quits = await fixture.coordinator.prepareToQuit()
        XCTAssertTrue(quits)
        XCTAssertEqual(failures, [Self.openElsewhere])
        XCTAssertEqual(places, [])
        XCTAssertEqual(try ProjectStore.read(from: file, caching: false).projectID, shelf.projectDocumentID)
        XCTAssertEqual(try ProjectStore.read(from: free, caching: false).draftPrompt, "Unsaved")
    }

    func testOtherPathsToAnOpenDesignAreTheSameDesign() async throws {
        let fixture = try Fixture(self)
        let shelf = try await fixture.design(named: "Gehäuse"), bracket = try await fixture.design(named: "Bracket")
        let file = try XCTUnwrap(shelf.projectURL), folder = file.deletingLastPathComponent()
        let link = fixture.elsewhere.appendingPathComponent("Link.lad"), folderLink = fixture.elsewhere.appendingPathComponent("Designs")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        try FileManager.default.createSymbolicLink(at: folderLink, withDestinationURL: folder)
        var paths = [link, folderLink.appendingPathComponent("Gehäuse.lad"),
                     folder.appendingPathComponent("Gehäuse.lad".precomposedStringWithCanonicalMapping),
                     folder.appendingPathComponent("Gehäuse.lad".decomposedStringWithCanonicalMapping)]
        let otherCase = folder.appendingPathComponent("GEHÄUSE.lad")
        if FileManager.default.fileExists(atPath: otherCase.path) { paths.append(otherCase) }
        let before = try fixture.contents(of: file)
        for path in paths {
            let refusal = "“\(path.deletingPathExtension().lastPathComponent)” is open in another window. Choose another name or place."
            XCTAssertEqual(fixture.refusalInPanel(of: bracket, at: path), refusal)
            bracket.error = nil
            try await fixture.saveNew(bracket, at: path)
            XCTAssertEqual(bracket.error, "Could not save the new design. \(refusal)")
        }
        XCTAssertEqual(try fixture.contents(of: file), before)
        // A copy is another file, although it holds the same design.
        let copy = fixture.elsewhere.appendingPathComponent("Gehäuse copy.lad")
        try FileManager.default.copyItem(at: file, to: copy)
        XCTAssertNil(fixture.refusalInPanel(of: bracket, at: copy))
    }

    func testAnOpenDesignRenamedInFinderIsStillOpen() async throws {
        let fixture = try Fixture(self)
        let shelf = try await fixture.design(named: "Case"), bracket = try await fixture.design(named: "Bracket")
        let former = try XCTUnwrap(shelf.projectURL), file = former.deletingLastPathComponent().appendingPathComponent("Shelf.lad")
        try FileManager.default.moveItem(at: former, to: file)
        // As when LAD becomes active again.
        fixture.coordinator.checkForNewerFiles()
        try await fixture.waitUntil("the design follows its file") { shelf.projectURL?.lastPathComponent == "Shelf.lad" }
        XCTAssertEqual(fixture.refusalInPanel(of: bracket, at: file), Self.openElsewhere)
        XCTAssertNil(fixture.refusalInPanel(of: bracket, at: former), "Nothing has the former name any more.")
    }

    func testADesignAWindowIsAboutToShowIsNotReplaced() async throws {
        let fixture = try Fixture(self)
        let bracket = try await fixture.design(named: "Bracket"), closed = try await fixture.design(named: "Shelf")
        let file = try XCTUnwrap(closed.projectURL)
        try await fixture.close(closed)
        XCTAssertNil(fixture.refusalInPanel(of: bracket, at: file))
        let before = try fixture.contents(of: file)

        // The window opens while the panel asks.
        bracket.runSaveNewPanel = { panel in
            XCTAssertNil(Self.refusal(panel, file))
            fixture.coordinator.openProject(at: file) { fixture.requests.append($0) }
            return file
        }
        bracket.saveNewProject()
        try await fixture.waitUntil("the save is refused") { bracket.error != nil }
        XCTAssertEqual(bracket.error, "Could not save the new design. \(Self.openElsewhere)")

        // The window is there, and has not read the file yet.
        let id = try XCTUnwrap(fixture.requests.first?.id), opening = fixture.state()
        fixture.coordinator.register(opening, id: id, sourceURL: file)
        XCTAssertFalse(opening.hasStartedProjectSession)
        XCTAssertEqual(fixture.refusalInPanel(of: bracket, at: file), Self.openElsewhere)
        XCTAssertEqual(try fixture.contents(of: file), before)

        // One that could not read the file goes on with a new design.
        try FileManager.default.removeItem(at: file.appendingPathComponent("project.json"))
        opening.start(restoringRecent: false, opening: file)
        XCTAssertEqual(fixture.refusalInPanel(of: bracket, at: file), Self.openElsewhere, "It is being read.")
        try await fixture.waitUntil("the file could not be opened") { opening.error != nil }
        XCTAssertNil(fixture.refusalInPanel(of: bracket, at: file))
    }

    func testADesignDroppedIntoAWindowLeavesOthersAloneToo() async throws {
        let fixture = try Fixture(self)
        let shelf = try await fixture.design(named: "Shelf"), closed = try await fixture.design(named: "Lamp")
        let dropped = try XCTUnwrap(closed.projectURL), window = UUID()
        try await fixture.close(closed)
        let session = ProjectWindowSession(state: fixture.state())
        session.state.start(restoringRecent: false)
        fixture.coordinator.register(session, id: window, sourceURL: nil)
        fixture.coordinator.replaceProject(at: dropped, in: window)
        // The file is another design's as soon as it is dropped.
        XCTAssertEqual(fixture.refusalInPanel(of: shelf, at: dropped), "“Lamp” is open in another window. Choose another name or place.")
        try await fixture.waitUntil("the window shows the dropped design") { session.state.projectURL != nil && session.state.canSaveNew }
        XCTAssertEqual(fixture.refusalInPanel(of: session.state, at: try XCTUnwrap(shelf.projectURL)), Self.openElsewhere)
        XCTAssertEqual(fixture.refusalInPanel(of: shelf, at: dropped), "“Lamp” is open in another window. Choose another name or place.")
    }

    func testAClosedDesignIsNotReplacedUntilItIsSaved() async throws {
        let fixture = try Fixture(self)
        let bracket = try await fixture.design(named: "Bracket")
        let closed = [try await fixture.design(named: "Shelf"), try await fixture.design(named: "Lamp")]
        let files = try closed.map { try XCTUnwrap($0.projectURL) }
        let stillSaving = ["Shelf", "Lamp"].map { "“\($0)” has not finished saving. Choose another name or place." }
        func allowWriting(_ allowed: Bool) throws {
            for file in files { try FileManager.default.setAttributes([.posixPermissions: allowed ? 0o755 : 0o555], ofItemAtPath: file.path) }
        }
        try allowWriting(false)
        defer { try? allowWriting(true) }
        for state in closed {
            state.prompt = "Unsaved"
            fixture.coordinator.windowClosed(try XCTUnwrap(fixture.windows[ObjectIdentifier(state)]))
        }
        XCTAssertEqual(files.map { fixture.refusalInPanel(of: bracket, at: $0) }, stillSaving, "They are being saved.")
        try await fixture.waitUntil("the saves have failed") { closed.allSatisfy { fixture.closed.contains(ObjectIdentifier($0)) } }
        XCTAssertTrue(closed.allSatisfy(\.hasUnsavedChanges))
        XCTAssertEqual(files.map { fixture.refusalInPanel(of: bracket, at: $0) }, stillSaving, "LAD keeps their changes until it quits.")

        // Quitting saves the first over its own file. Canceled at the second,
        // it leaves the first closed for good.
        try allowWriting(true)
        var asked: [AppState] = []
        fixture.saveAtQuit = { state in
            asked.append(state)
            guard asked.count == 1, let own = state.projectURL else { return false }
            do { try await state.saveProjectForQuit(to: own) } catch { XCTFail("\(error)") }
            return true
        }
        let quits = await fixture.coordinator.prepareToQuit()
        XCTAssertFalse(quits)
        XCTAssertEqual(asked.count, 2)
        for (index, state) in closed.enumerated() {
            XCTAssertEqual(fixture.refusalInPanel(of: bracket, at: files[index]), state === asked.first ? nil : stillSaving[index])
        }
    }

    func testADesignCanStillBeSavedOverItsOwnFile() async throws {
        let fixture = try Fixture(self)
        let bracket = try await fixture.design(named: "Bracket"), file = try XCTUnwrap(bracket.projectURL)
        // Two windows show it.
        fixture.coordinator.register(bracket, id: UUID(), sourceURL: file)
        bracket.addInitialRevision(titled: "Longer bracket")
        var refusal: String?
        bracket.runSaveAsPanel = { panel in refusal = Self.refusal(panel, file); return file }
        let saves = bracket.startedSaves
        bracket.saveProject(as: true)
        try await fixture.waitUntil("the design is saved") { bracket.startedSaves >= saves + 2 && !bracket.hasUnsavedChanges || bracket.error != nil }
        XCTAssertNil(refusal)
        XCTAssertNil(bracket.error)
        XCTAssertNil(bracket.saveConflict)
        let saved = try ProjectStore.read(from: file, caching: false)
        XCTAssertEqual(saved.projectID, bracket.projectDocumentID)
        XCTAssertEqual(saved.revisions.map(\.model.title), ["bracket", "Longer bracket"])

        // A new design never takes the place of the one it comes from.
        try await fixture.saveNew(bracket, at: file)
        XCTAssertEqual(bracket.error, "Could not save the new design. Choose a different filename to keep the open design’s complete history.")
        XCTAssertEqual(try ProjectStore.read(from: file, caching: false).projectID, bracket.projectDocumentID)
    }

    func testAWindowShowsTheNewDesignSavedOverAClosedOne() async throws {
        let fixture = try Fixture(self)
        let bracket = try await fixture.design(named: "Bracket"), shelf = try await fixture.design(named: "Shelf")
        let file = try XCTUnwrap(shelf.projectURL)
        // It was read before, too.
        XCTAssertEqual(try ProjectAutosaveStore.readProject(from: file).revisions.map(\.model.title), ["shelf"])
        try await fixture.close(shelf)
        try await fixture.saveNew(bracket, at: file)
        XCTAssertNil(bracket.error)
        let request = try XCTUnwrap(fixture.requests.first), session = ProjectWindowSession(state: fixture.state())
        XCTAssertEqual(request.fileURL, ProjectFileOrigin.canonicalURL(file))
        XCTAssertTrue(fixture.coordinator.register(session, id: request.id, sourceURL: request.fileURL))
        session.state.start(restoringRecent: false, opening: request.fileURL)
        try await fixture.waitUntil("the new design is open") { session.state.projectURL != nil }
        XCTAssertEqual(session.state.revisions.map(\.model.title), ["bracket"])
        XCTAssertEqual(session.state.projectName, "Shelf")
        XCTAssertNotEqual(session.state.projectDocumentID, shelf.projectDocumentID)
        // Now it is open, and safe from the next one.
        XCTAssertEqual(fixture.refusalInPanel(of: bracket, at: file), Self.openElsewhere)
    }

    func testTheSavePanelsProcessGetsTheReason() {
        let error = ProjectFileInUse(name: "Shelf") as NSError
        XCTAssertEqual(error.userInfo[NSLocalizedDescriptionKey] as? String, Self.openElsewhere)
    }

    /// What the panel says about a place the user confirmed.
    private static func refusal(_ panel: NSSavePanel, _ url: URL) -> String? {
        do { try (panel.delegate as? SavePanelPresentation)?.panel(panel, validate: url); return nil }
        catch { return error.localizedDescription }
    }

    @MainActor
    private final class Fixture {
        /// The default folder for designs, and another one.
        let designs: URL, elsewhere: URL
        private let preferences = TestPreferences(codex: "/nonexistent/codex")
        private var states: [AppState] = []
        private(set) var coordinator: ProjectWindowCoordinator!
        private(set) var windows: [ObjectIdentifier: UUID] = [:]
        private(set) var closed: Set<ObjectIdentifier> = []
        private(set) var opened: [URL] = []
        var requests: [ProjectWindowRequest] = []
        var saveAtQuit: @MainActor (AppState) async -> Bool = { _ in true }

        init(_ test: XCTestCase) throws {
            // macOS makes no save panel at times, such as while the display sleeps.
            guard NSSavePanel.perform(NSSelectorFromString("savePanel"))?.takeUnretainedValue() is NSSavePanel else {
                throw XCTSkip("macOS made no save panel.")
            }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-save-target-\(UUID())", isDirectory: true)
            designs = root.appendingPathComponent("LAD", isDirectory: true)
            elsewhere = root.appendingPathComponent("Elsewhere", isDirectory: true)
            for folder in [designs, elsewhere] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            coordinator = ProjectWindowCoordinator(defaults: preferences.defaults, closeSession: { [unowned self] state in
                await state.prepareToQuit()
                closed.insert(ObjectIdentifier(state))
            }, saveUnsavedProject: { [unowned self] in await saveAtQuit($0) }, loadProject: { [unowned self] project, url in
                let state = state()
                state.loadProject(project, from: url)
                return state
            })
            test.addTeardownBlock { @MainActor [self] in
                for state in states { state.cancel(); state.newProject() }
                try? FileManager.default.removeItem(at: root)
                ProjectPackage.clearSessionCache()
            }
        }

        func state() -> AppState {
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: designs), python: "/nonexistent/python",
                                 geometryCache: nil, defaults: preferences.defaults)
            state.onOpenProject = { [unowned self] url in
                opened.append(url)
                coordinator.openProject(at: url) { self.requests.append($0) }
            }
            states.append(state)
            return state
        }

        /// A saved design in a window.
        func design(named name: String) async throws -> AppState {
            let state = state(), window = UUID()
            state.newProjectWithSubmittedRequest()
            state.addInitialRevision(titled: name.lowercased())
            try state.renameProject(to: name)
            await state.prepareToQuit()
            state.continueShowing()
            XCTAssertFalse(state.hasUnsavedChanges, state.saveStatus ?? "")
            coordinator.register(state, id: window, sourceURL: state.projectURL)
            windows[ObjectIdentifier(state)] = window
            return state
        }

        func close(_ state: AppState) async throws {
            coordinator.windowClosed(try XCTUnwrap(windows[ObjectIdentifier(state)]))
            try await waitUntil("the window has closed") { closed.contains(ObjectIdentifier(state)) }
            await Task.yield()
        }

        /// What Save New's panel says when the user picks a place there.
        func refusalInPanel(of state: AppState, at url: URL) -> String? {
            var refusal: String?
            state.runSaveNewPanel = { refusal = ProjectSaveTargetTests.refusal($0, url); return nil }
            state.saveNewProject()
            return refusal
        }

        /// Saves a new design at a place the panel let through.
        func saveNew(_ state: AppState, at url: URL) async throws {
            let count = opened.count
            state.runSaveNewPanel = { _ in url }
            state.saveNewProject()
            try await waitUntil("the new design is saved or refused") { opened.count > count || state.error != nil }
        }

        /// Every file in a design with its bytes, and the design's number.
        func contents(of url: URL) throws -> [String: Data] {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            var result = ["": Data("\(attributes[.systemFileNumber] ?? "")".utf8)]
            for path in try FileManager.default.subpathsOfDirectory(atPath: url.path) {
                result[path] = (try? Data(contentsOf: url.appendingPathComponent(path))) ?? Data()
            }
            return result
        }

        func waitUntil(_ description: String, file: StaticString = #filePath, line: UInt = #line,
                       _ condition: () throws -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(15)
            while try !condition() {
                guard ContinuousClock.now < deadline else {
                    XCTFail("Timed out waiting until \(description).", file: file, line: line)
                    throw CancellationError()
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
    }
}
