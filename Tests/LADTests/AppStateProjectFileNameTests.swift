import AppKit
import XCTest
@testable import LAD

/// The names designs take from the files their user chose or renamed.
@MainActor
final class AppStateProjectFileNameTests: XCTestCase {
    func testSaveNewAcceptsAccentedFilenames() async throws {
        let fixture = try Fixture(self)
        for (title, chosen, expected) in [
            ("Gehäuse", nil, "Gehäuse copy"), ("Bracket", "Café holder", "Café holder"), ("Bracket", "한글 부품", "한글 부품"),
            // Finder and save panels show the colon as a slash.
            ("Bracket", "ガイド 1:4", "ガイド 1 4"),
        ] as [(String, String?, String)] {
            let state = try await fixture.savedState(titled: title)
            state.runSaveNewPanel = { panel in
                let name = chosen.map { "\($0).lad" } ?? panel.nameFieldStringValue
                return fixture.elsewhere.appendingPathComponent(name, isDirectory: true)
            }
            var opened: URL?
            state.onOpenProject = { opened = $0 }
            state.saveNewProject()
            try await fixture.waitUntil("“\(expected)” is saved") { opened != nil || state.error != nil }
            XCTAssertNil(state.error, expected)
            let url = try XCTUnwrap(opened, expected)
            let saved = try ProjectStore.read(from: url)
            XCTAssertEqual(saved.projectName, expected)
            XCTAssertNotEqual(saved.projectID, state.projectDocumentID)
        }
        // The new design goes by the suggested name, however long the first one's is.
        for (name, expected) in [("Bracket 2.5mm", "Bracket 2.5mm copy"), (String(repeating: "é", count: 110), String(repeating: "é", count: 107) + " copy")] {
            let state = try await fixture.savedState(titled: "Bracket")
            try state.renameProject(to: name)
            await state.prepareToQuit()
            state.runSaveNewPanel = { fixture.elsewhere.appendingPathComponent($0.nameFieldStringValue, isDirectory: true) }
            var opened: URL?
            state.onOpenProject = { opened = $0 }
            state.saveNewProject()
            try await fixture.waitUntil("“\(expected)” is saved") { opened != nil || state.error != nil }
            XCTAssertNil(state.error, expected)
            XCTAssertEqual(try ProjectStore.read(from: XCTUnwrap(opened, expected)).projectName, expected)
        }
    }

    func testANameChosenInSaveDesignAsStaysWithTheCopy() async throws {
        let fixture = try Fixture(self)
        for name in ["For Anna", "Bracket (2)", "bracket", "Bracket v2.1 [USB-C]", "Gehäuse"] {
            let state = try await fixture.savedState(titled: "Bracket")
            let original = try XCTUnwrap(state.projectURL)
            let copy = try await fixture.saveAs(name == "bracket" ? "Elsewhere/bracket" : "LAD/\(name)", from: state)
            XCTAssertNil(state.projectName)
            XCTAssertEqual(try ProjectStore.read(from: copy, caching: false).projectID, state.projectDocumentID)
            await state.prepareToQuit()
            XCTAssertEqual(state.projectURL, original)
            let moved = fixture.designs.appendingPathComponent(copy.lastPathComponent)
            if moved.path != copy.path {
                try FileManager.default.removeItem(at: original)
                try FileManager.default.moveItem(at: copy, to: moved)
            }
            try await fixture.assertKeepsName(name, at: moved)
            try fixture.empty()
        }
    }

    func testACopySavedUnderTheSuggestedNameFollowsItsTitle() async throws {
        let fixture = try Fixture(self)
        for (title, suggested) in [("Bracket", "Bracket"), ("Bracket v2.1 / with: slots", "Bracket v2 1 with slots")] {
            let state = try await fixture.savedState(titled: title)
            let copy = try await fixture.saveAs("Elsewhere/", from: state)
            XCTAssertEqual(copy.deletingPathExtension().lastPathComponent, suggested)
            try fixture.empty(except: copy)
            let moved = fixture.designs.appendingPathComponent(copy.lastPathComponent)
            try FileManager.default.moveItem(at: copy, to: moved)
            try await fixture.assertFollowsTitle(at: moved)
            try fixture.empty()
        }
        // So does one whose file has a number from LAD, as the header shows it.
        _ = try await fixture.savedState(titled: "Bracket")
        let second = try await fixture.savedState(titled: "Bracket")
        let numbered = try await fixture.saveAs("Elsewhere/", from: second)
        XCTAssertEqual(numbered.lastPathComponent, "Bracket (2).lad")
        XCTAssertNil(try ProjectStore.read(from: numbered, caching: false).projectName)
        try fixture.empty(except: numbered)
        let moved = fixture.designs.appendingPathComponent(numbered.lastPathComponent)
        try FileManager.default.moveItem(at: numbered, to: moved)
        try await fixture.assertFollowsTitle(at: moved)
        try fixture.empty()
        // The user's own name is suggested as it is.
        let state = try await fixture.savedState(titled: "Bracket")
        try state.renameProject(to: "Case v2.1 [USB-C]")
        await state.prepareToQuit()
        let copy = try await fixture.saveAs("Elsewhere/", from: state)
        XCTAssertEqual(copy.lastPathComponent, "Case v2.1 [USB-C].lad")
    }

    func testANameChosenAtQuitStaysWithTheDesign() async throws {
        let fixture = try Fixture(self)
        let state = try await fixture.savedState(titled: "Bracket")
        let rescued = fixture.designs.appendingPathComponent("Rescued.lad")
        state.prompt = "Unsaved"
        try await state.saveProjectForQuit(to: rescued)
        XCTAssertEqual(state.projectName, "Rescued")
        // Another design canceled quitting, and work goes on.
        state.addInitialRevision(titled: "Slotted bracket")
        await state.prepareToQuit()
        XCTAssertEqual(state.projectURL?.lastPathComponent, "Rescued.lad")
        try await fixture.assertKeepsName("Rescued", at: rescued)
        try fixture.empty()

        // Saved over its own file, whose number LAD added, it still follows its title.
        _ = try await fixture.savedState(titled: "Bracket")
        let second = try await fixture.savedState(titled: "Bracket")
        let own = try XCTUnwrap(second.projectURL)
        XCTAssertEqual(own.lastPathComponent, "Bracket (2).lad")
        second.prompt = "Unsaved"
        try await second.saveProjectForQuit(to: own)
        XCTAssertNil(second.projectName)
        try await fixture.assertFollowsTitle(at: own)
    }

    func testAFileNamedInFinderWhileClosedNamesTheDesign() async throws {
        let fixture = try Fixture(self)
        for name in ["Shelf holder", "Bracket copy", "Bracket copy 2", "Bracket 2", "BRACKET", "Gehäuse", "Bracket (draft)", "Bracket (1)"] {
            let state = try await fixture.savedState(titled: "Bracket")
            let original = try XCTUnwrap(state.projectURL), renamed = fixture.designs.appendingPathComponent("\(name).lad")
            // Finder duplicates with the copy keeping everything inside.
            if name.contains("copy") { try FileManager.default.copyItem(at: original, to: renamed) }
            else { try FileManager.default.moveItem(at: original, to: renamed) }
            try await fixture.assertKeepsName(name, at: renamed)
            try fixture.empty()
        }
        // A name the user gave in LAD gives way too, also to the title.
        for name in ["Shelf holder", "Bracket", "Case copy"] {
            let state = try await fixture.savedState(titled: "Bracket")
            try state.renameProject(to: "Case")
            await state.prepareToQuit()
            let renamed = fixture.designs.appendingPathComponent("\(name).lad")
            try FileManager.default.moveItem(at: try XCTUnwrap(state.projectURL), to: renamed)
            try await fixture.assertKeepsName(name, at: renamed)
            try fixture.empty()
        }
    }

    func testTheLastDesignKeepsTheNameItWasGivenWhileLADWasClosed() async throws {
        let fixture = try Fixture(self)
        let state = try await fixture.savedState(titled: "Bracket")
        state.setActiveProject(true)
        let renamed = fixture.designs.appendingPathComponent("Shelf holder.lad")
        try FileManager.default.moveItem(at: try XCTUnwrap(state.projectURL), to: renamed)
        let next = fixture.state()
        next.start()
        try await fixture.waitUntil("the design is open") { next.projectURL != nil || next.error != nil }
        XCTAssertEqual(next.projectName, "Shelf holder")
        XCTAssertFalse(next.hasUnsavedChanges)
        // Opened instead, another file is the last design at once.
        let copy = fixture.designs.appendingPathComponent("Shelf holder copy.lad")
        try FileManager.default.copyItem(at: renamed, to: copy)
        let opened = fixture.state()
        opened.setActiveProject(true)
        opened.loadProject(try ProjectAutosaveStore.readProject(from: copy), from: copy)
        XCTAssertEqual(opened.projectName, "Shelf holder copy")
        XCTAssertEqual(AppState.recentProjectURL(defaults: fixture.defaults)?.lastPathComponent, "Shelf holder copy.lad")
        try FileManager.default.removeItem(at: copy)
        next.addInitialRevision(titled: "Slotted bracket")
        await next.prepareToQuit()
        XCTAssertEqual(try fixture.names(), ["Shelf holder.lad"])
        XCTAssertEqual(try ProjectStore.read(from: renamed, caching: false).projectName, "Shelf holder")
    }

    func testAFilenameFromLADKeepsFollowingTheTitle() async throws {
        let fixture = try Fixture(self)
        // As LAD named it, with a number, after the first version or before it.
        for name in ["Bracket v2 1 with slots", "Bracket v2 1 with slots (2)", "First title", "First title (3)", "Untitled design"] {
            let state = try await fixture.savedState(titled: "First title")
            state.addInitialRevision(titled: "Bracket v2.1 / with: slots")
            await state.prepareToQuit()
            XCTAssertEqual(try fixture.names(), ["Bracket v2 1 with slots.lad"])
            let file = fixture.designs.appendingPathComponent("\(name).lad")
            if name != "Bracket v2 1 with slots" { try FileManager.default.moveItem(at: try XCTUnwrap(state.projectURL), to: file) }
            try await fixture.assertFollowsTitle(at: file)
            try fixture.empty()
        }
    }

    func testAPathInAnotherCaseDoesNotNameTheDesign() async throws {
        let fixture = try Fixture(self)
        let saved = try await fixture.savedState(titled: "Bracket"), original = try XCTUnwrap(saved.projectURL)
        let path = original.deletingLastPathComponent().appendingPathComponent("bracket.lad")
        guard FileManager.default.fileExists(atPath: path.path) else { throw XCTSkip("The disk tells upper from lower case.") }
        let state = fixture.state()
        state.loadProject(try ProjectAutosaveStore.readProject(from: path), from: path)
        XCTAssertNil(state.projectName)
        await state.prepareToQuit()
        XCTAssertEqual(try fixture.names(), ["Bracket.lad"])
    }

    func testAFileOutsideTheDefaultFolderDoesNotNameTheDesign() async throws {
        let fixture = try Fixture(self)
        let state = try await fixture.savedState(titled: "Bracket")
        let file = fixture.elsewhere.appendingPathComponent("Shelf holder.lad")
        try FileManager.default.moveItem(at: try XCTUnwrap(state.projectURL), to: file)
        let opened = fixture.state()
        opened.loadProject(try ProjectAutosaveStore.readProject(from: file), from: file)
        XCTAssertNil(opened.projectName)
        opened.addInitialRevision(titled: "Slotted bracket")
        await opened.prepareToQuit()
        XCTAssertEqual(opened.projectURL?.lastPathComponent, "Shelf holder.lad")
    }

    @MainActor
    private final class Fixture {
        /// The default folder for designs, and another one.
        let designs: URL, elsewhere: URL
        private let preferences = TestPreferences(codex: "/nonexistent/codex")
        private var states: [AppState] = []

        init(_ test: XCTestCase) throws {
            // macOS makes no save panel at times, such as while the display sleeps.
            guard NSSavePanel.perform(NSSelectorFromString("savePanel"))?.takeUnretainedValue() is NSSavePanel else {
                throw XCTSkip("macOS made no save panel.")
            }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-file-names-\(UUID())", isDirectory: true)
            designs = root.appendingPathComponent("LAD", isDirectory: true)
            elsewhere = root.appendingPathComponent("Elsewhere", isDirectory: true)
            for folder in [designs, elsewhere] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            test.addTeardownBlock { @MainActor [self] in
                for state in states { state.cancel(); state.newProject() }
                try? FileManager.default.removeItem(at: root)
                ProjectPackage.clearSessionCache()
            }
        }

        var defaults: UserDefaults { preferences.defaults }

        func state() -> AppState {
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: designs), python: "/nonexistent/python",
                                 geometryCache: nil, defaults: preferences.defaults)
            states.append(state)
            return state
        }

        /// A design with one version, saved in the default folder.
        func savedState(titled title: String) async throws -> AppState {
            let state = state()
            state.newProjectWithSubmittedRequest()
            state.addInitialRevision(titled: title)
            await state.prepareToQuit()
            XCTAssertFalse(state.hasUnsavedChanges, state.saveStatus ?? "")
            return state
        }

        /// Saves a copy at "folder/name", under the suggested name when that is empty.
        func saveAs(_ place: String, from state: AppState) async throws -> URL {
            var target: URL?
            state.runSaveAsPanel = { [self] panel in
                target = designs.deletingLastPathComponent().appendingPathComponent(place.hasSuffix("/") ? place + panel.nameFieldStringValue : "\(place).lad")
                return target
            }
            var listed: URL?
            state.onRecentProjectChanged = { url, _ in listed = url }
            state.saveProject(as: true)
            // Open Recent lists the copy once it is written.
            try await waitUntil("the copy is saved") { listed == target || state.error != nil }
            state.onRecentProjectChanged = nil
            XCTAssertNil(state.error)
            return try XCTUnwrap(target)
        }

        /// Opens the design, which goes by `name` from now on, also when its title changes.
        func assertKeepsName(_ name: String, at url: URL, line: UInt = #line) async throws {
            let before = try ProjectStore.read(from: url, caching: false)
            let state = state()
            state.loadProject(try ProjectAutosaveStore.readProject(from: url), from: url)
            XCTAssertEqual(state.projectName, name, line: line)
            XCTAssertEqual(state.projectDisplayName, name, line: line)
            try await waitUntil("“\(name)” is saved", line: line) { !state.hasUnsavedChanges }
            XCTAssertEqual(state.projectURL?.lastPathComponent, "\(name).lad", line: line)
            if before.projectName != name {
                XCTAssertEqual(try ProjectStore.read(from: url, caching: false).projectName, before.projectName, "Opening alone writes nothing.", line: line)
            }
            state.addInitialRevision(titled: "A later title")
            await state.prepareToQuit()
            XCTAssertFalse(state.hasUnsavedChanges, state.saveStatus ?? "", line: line)
            XCTAssertTrue(try names().contains("\(name).lad"), line: line)
            XCTAssertFalse(try names().contains("A later title.lad"), line: line)
            let saved = try ProjectStore.read(from: url, caching: false)
            XCTAssertEqual(saved.projectName, name, line: line)
            XCTAssertEqual(saved.revisions.count, before.revisions.count + 1, line: line)
        }

        /// Opens the design, whose file goes on being named after its title.
        func assertFollowsTitle(at url: URL, line: UInt = #line) async throws {
            let state = state()
            state.loadProject(try ProjectAutosaveStore.readProject(from: url), from: url)
            XCTAssertNil(state.projectName, line: line)
            state.addInitialRevision(titled: "A later title")
            await state.prepareToQuit()
            XCTAssertFalse(state.hasUnsavedChanges, state.saveStatus ?? "", line: line)
            XCTAssertEqual(state.projectURL?.lastPathComponent, "A later title.lad", line: line)
            XCTAssertNil(try ProjectStore.read(from: XCTUnwrap(state.projectURL), caching: false).projectName, line: line)
        }

        func names() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: designs.path).map(\.precomposedStringWithCanonicalMapping).filter { $0.hasSuffix(".lad") }.sorted()
        }

        func empty(except kept: URL? = nil) throws {
            for state in states { state.newProject() }
            for folder in [designs, elsewhere] {
                for item in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                    where item.lastPathComponent != kept?.lastPathComponent || folder == designs { try FileManager.default.removeItem(at: item) }
            }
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
