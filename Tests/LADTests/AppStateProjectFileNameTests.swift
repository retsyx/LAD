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
                preferences.remove()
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
