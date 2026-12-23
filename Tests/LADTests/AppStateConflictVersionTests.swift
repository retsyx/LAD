import AppKit
import CryptoKit
import SwiftUI
import XCTest
@testable import LAD

/// Versions of a design iCloud set aside after two Macs changed it at once.
/// One Mac can't make such a conflict, so `FakeICloud` lists and settles them.
@MainActor
final class AppStateConflictVersionTests: XCTestCase {
    func testAVersionIsSavedAsADesignOfItsOwnBeforeICloudMayDeleteIt() async throws {
        let fixture = try Fixture(self), document = Data("A drawing only the other Mac has".utf8)
        let version = try fixture.setAside("Asked on the other Mac") {
            $0.library = [ProjectLibraryItem(name: "Drawing.txt", addedBy: .user, data: document, sha256: SHA256.hexDigest(document))]
        }
        let copy = fixture.directory.appendingPathComponent("Bracket copy.lad"), shown = try ProjectStore.read(from: fixture.url, caching: false).messages
        fixture.iCloud.whenResolving = { _ in FileManager.default.fileExists(atPath: copy.appendingPathComponent("project.json").path) }
        let state = try fixture.open()
        var recent: [String] = []
        state.onRecentProjectChanged = { url, _ in recent.append(url.lastPathComponent) }
        try await fixture.waitUntil("the version is found") { state.unpresentedConflictVersion == version }

        var asked: [String] = []
        state.presentConflictVersion(in: fixture.window) { version, name, _ in asked.append("\(name), \(version.computer ?? "")"); return .keepBoth }
        try await fixture.waitUntil("it is kept") { fixture.iCloud.resolved == [version.id] }
        try await fixture.waitUntil("that shows") { state.notice == "The other version was saved as “Bracket copy”" }
        XCTAssertEqual(asked, ["Bracket, Studio Mac"])
        XCTAssertEqual(fixture.iCloud.answers, [true], "The copy was complete when iCloud was told")
        XCTAssertFalse(FileManager.default.fileExists(atPath: version.url.path), "iCloud deleted its version")
        let kept = try ProjectStore.read(from: copy, caching: false)
        XCTAssertEqual(kept.messages.last?.content, "Asked on the other Mac")
        XCTAssertEqual(kept.library?.first?.data, document)
        XCTAssertEqual(kept.projectName, "Bracket copy")
        XCTAssertNotEqual(kept.projectID, fixture.projectID, "It is a design of its own")
        XCTAssertEqual(recent, ["Bracket copy.lad"])
        XCTAssertNil(state.unpresentedConflictVersion)
        XCTAssertNil(state.error)

        // The open design is as it was.
        XCTAssertEqual(state.messages, shown)
        XCTAssertEqual(state.projectURL?.lastPathComponent, "Bracket.lad")
        try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges }
        XCTAssertEqual(try ProjectStore.read(from: fixture.url, caching: false).messages, shown)
        XCTAssertEqual(try fixture.designs(), ["Bracket copy.lad", "Bracket.lad"])
    }

    func testAVersionThatCannotBeKeptStaysInICloud() async throws {
        let fixture = try Fixture(self), document = Data("A drawing that has not arrived".utf8), hash = SHA256.hexDigest(document)
        let version = try fixture.setAside("Asked on the other Mac") {
            $0.library = [ProjectLibraryItem(name: "Drawing.txt", addedBy: .user, data: document, sha256: hash)]
        }
        try FileManager.default.removeItem(at: version.url.appendingPathComponent("assets/sha256/\(hash.prefix(2))/\(hash)"))
        let state = try fixture.open()
        try await fixture.waitUntil("the version is found") { state.unpresentedConflictVersion != nil }
        state.presentConflictVersion(in: fixture.window) { _, _, _ in .keepBoth }
        try await fixture.waitUntil("the failure shows") { state.error != nil }
        XCTAssertTrue(state.error?.hasPrefix("The other version could not be saved as a copy.") == true, state.error ?? "")
        XCTAssertNil(state.notice)
        XCTAssertEqual(fixture.iCloud.resolved, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: version.url.path))
        XCTAssertEqual(try fixture.designs(), ["Bracket.lad"])
        try await fixture.assertAsksNothing(state, "It is not asked about again and again")
    }

    func testAVersionTheFolderHasNoRoomForStaysInICloud() async throws {
        let fixture = try Fixture(self)
        _ = try fixture.setAside("Asked on the other Mac")
        let state = try fixture.open()
        try await fixture.waitUntil("the version is found") { state.unpresentedConflictVersion != nil && !state.hasUnsavedChanges }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: fixture.directory.path)
        state.presentConflictVersion(in: fixture.window) { _, _, _ in .keepBoth }
        try await fixture.waitUntil("the failure shows") { state.error != nil }
        XCTAssertEqual(fixture.iCloud.resolved, [])
    }

    func testVersionsAreAskedAboutOneByOneAndOnlyADiscardedOneIsSettled() async throws {
        let fixture = try Fixture(self)
        let first = try fixture.setAside("First"), second = try fixture.setAside("Second"), third = try fixture.setAside("Third")
        let state = try fixture.open()
        try await fixture.waitUntil("the versions are found") { state.unpresentedConflictVersion == first }
        state.presentConflictVersion(in: fixture.window) { _, _, _ in .discard }
        XCTAssertNil(state.unpresentedConflictVersion, "One question at a time")
        try await fixture.waitUntil("the next one is asked about") { state.unpresentedConflictVersion == second }
        XCTAssertEqual(fixture.iCloud.resolved, [first.id])
        XCTAssertEqual(try fixture.designs(), ["Bracket.lad"])

        // Putting one off puts off the others found with it.
        state.presentConflictVersion(in: fixture.window) { _, _, _ in .cancel }
        try await Task.sleep(for: .milliseconds(100))
        try await fixture.assertAsksNothing(state, "Put off until LAD starts again")
        XCTAssertEqual(fixture.iCloud.resolved, [first.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.url.path) && FileManager.default.fileExists(atPath: third.url.path))
        await state.prepareToQuit()
        try await fixture.assertAsksNothing(try fixture.open(), "Also in another window")

        // One that arrives later is another question.
        fixture.coordinator.register(state, id: UUID(), sourceURL: fixture.url)
        try await fixture.assertAsksNothing(state, "Still put off")
        let fourth = try fixture.setAside("Fourth")
        fixture.coordinator.checkForNewerFiles()
        try await fixture.waitUntil("the later one is asked about") { state.unpresentedConflictVersion == fourth }
    }

    func testVersionsAreLookedForWhenADesignBecomesActiveAndWhenICloudReportsOne() async throws {
        let fixture = try Fixture(self), state = try fixture.open()
        try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges }
        try await fixture.assertAsksNothing(state, "There is none")
        let first = try fixture.setAside("First")
        state.setActiveProject(true)
        try await fixture.waitUntil("the first is found") { state.unpresentedConflictVersion == first }
        state.presentConflictVersion(in: fixture.window) { _, _, _ in .cancel }

        let second = try fixture.setAside("Second")
        let presenter = try XCTUnwrap(NSFileCoordinator.filePresenters.first { $0.presentedItemURL.map(ProjectFileOrigin.canonicalURL) == ProjectFileOrigin.canonicalURL(fixture.url) })
        let any = try NSFileVersion.addOfItem(at: fixture.url, withContentsOf: second.url, options: [])
        presenter.presentedItemDidGain?(any)
        try await fixture.waitUntil("the second is found") { state.unpresentedConflictVersion == second }

        // Another Mac settles it.
        fixture.iCloud.settleElsewhere(second)
        presenter.presentedItemDidResolveConflict?(any)
        try await fixture.waitUntil("nothing is left to ask") { state.unpresentedConflictVersion == nil }
        try any.remove()
    }

    func testTheQuestionWaitsForWorkAndForAChangedFile() async throws {
        let fixture = try Fixture(self), state = try fixture.open()
        try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges }
        state.isWorking = true
        let version = try fixture.setAside("Asked on the other Mac")
        state.checkForConflictVersions()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(state.unpresentedConflictVersion)
        state.isWorking = false
        XCTAssertEqual(state.unpresentedConflictVersion, version)

        state.setQuitting(true)
        XCTAssertNil(state.unpresentedConflictVersion)
        state.setQuitting(false)
        state.messages.append(ChatMessage(role: "user", content: "Asked here"))
        var changed = try ProjectStore.read(from: fixture.url, caching: false)
        changed.messages.append(ChatMessage(role: "user", content: "Asked elsewhere"))
        try ProjectStore.write(changed, to: fixture.url)
        await state.prepareToQuit()
        XCTAssertNotNil(state.unpresentedSaveConflict)
        XCTAssertNil(state.unpresentedConflictVersion, "The changed file is settled first")
        try await state.resolveSaveConflict(.overwrite)
        XCTAssertEqual(state.unpresentedConflictVersion, version)
    }

    /// The part of macOS's own store of versions that one Mac can show: a
    /// design's version is a whole package there, and an ordinary one, which
    /// is no conflict, is never offered.
    func testAVersionInTheSystemsOwnStoreReadsAsADesign() async throws {
        let fixture = try Fixture(self), other = try fixture.setAside("Asked on the other Mac")
        let added = try NSFileVersion.addOfItem(at: fixture.url, withContentsOf: other.url, options: [])
        defer { try? added.remove() }
        XCTAssertEqual(ProjectConflictVersions.iCloud.unresolved(fixture.url), [])
        let id = try XCTUnwrap(added.persistentIdentifier as? NSObject)
        let version = ProjectConflictVersion(id: .init(value: id), url: added.url, computer: added.localizedNameOfSavingComputer, date: added.modificationDate)
        try ProjectConflictVersions.iCloud.resolve(version, fixture.url)
        XCTAssertEqual(NSFileVersion.otherVersionsOfItem(at: fixture.url)?.count, 1, "Only conflicts are ever settled")

        let copy = try await ProjectAutosaveStore(rootDirectory: fixture.directory).keepConflictVersion(version, of: fixture.url)
        XCTAssertEqual(copy.lastPathComponent, "Bracket copy.lad")
        XCTAssertEqual(try ProjectStore.read(from: copy, caching: false).messages.last?.content, "Asked on the other Mac")
    }

    func testTheDesignsWindowAsks() async throws {
        TestScreen.hold()
        let fixture = try Fixture(self)
        let first = try fixture.setAside("First"), second = try fixture.setAside("Second")
        let state = try fixture.open(), window = try fixture.showDesign(state)
        try await fixture.waitUntil("the window asks") { window.attachedSheet != nil }
        let sheet = try XCTUnwrap(window.attachedSheet), views = Fixture.descendants(try XCTUnwrap(sheet.contentView))
        let texts = views.compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(texts.contains("“Bracket” was also changed on Studio Mac."), "\(texts)")
        XCTAssertEqual(views.compactMap { $0 as? NSButton }.map(\.title).filter { !$0.isEmpty }.sorted(), ["Cancel", "Discard", "Keep Both"])
        // Drawn whole, with only the choice that deletes a version in red.
        for (title, isRed) in [("Keep Both", false), ("Discard", true), ("Cancel", false)] {
            let button = try XCTUnwrap(views.compactMap { $0 as? NSButton }.first { $0.title == title })
            XCTAssertEqual(try Fixture.redPixels(of: button, in: try XCTUnwrap(sheet.contentView)) > 20, isRed, title)
        }
        try XCTUnwrap(views.compactMap { $0 as? NSButton }.first { $0.title == "Keep Both" }).performClick(nil)
        try await fixture.waitUntil("it asks about the other version") { fixture.iCloud.resolved == [first.id] && window.attachedSheet.map { $0 !== sheet } == true }
        XCTAssertEqual(try fixture.designs(), ["Bracket copy.lad", "Bracket.lad"])
        let cancel = Fixture.descendants(try XCTUnwrap(window.attachedSheet?.contentView)).compactMap { $0 as? NSButton }.first { $0.title == "Cancel" }
        try XCTUnwrap(cancel).performClick(nil)
        try await fixture.waitUntil("the sheet closes") { window.attachedSheet == nil }
        state.setActiveProject(true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(window.attachedSheet, "It was put off")
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.url.path))
    }

    /// Lists and settles versions as iCloud does, where settling one deletes it.
    private final class FakeICloud: @unchecked Sendable {
        private let lock = NSLock()
        private var versions: [ProjectConflictVersion] = []
        private var settled: [ProjectConflictVersion.ID] = []
        private var results: [Bool] = []
        /// Asked at the moment a version is settled.
        var whenResolving: @Sendable (ProjectConflictVersion) -> Bool = { _ in true }

        var resolved: [ProjectConflictVersion.ID] { lock.withLock { settled } }
        var answers: [Bool] { lock.withLock { results } }

        func add(_ version: ProjectConflictVersion) { lock.withLock { versions.append(version) } }
        func settleElsewhere(_ version: ProjectConflictVersion) { lock.withLock { versions.removeAll { $0.id == version.id } } }

        var source: ProjectConflictVersions {
            ProjectConflictVersions(unresolved: { [self] _ in lock.withLock { versions } }, resolve: { [self] version, _ in
                let answer = whenResolving(version)
                lock.withLock { results.append(answer); settled.append(version.id); versions.removeAll { $0.id == version.id } }
                try FileManager.default.removeItem(at: version.url)
            })
        }
    }

    @MainActor
    private final class Fixture {
        let root: URL
        let directory: URL
        let url: URL
        let projectID = UUID()
        let iCloud = FakeICloud()
        let window: NSWindow
        let coordinator: ProjectWindowCoordinator
        private let preferences: TestPreferences
        private var states: [AppState] = []

        init(_ test: XCTestCase) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-conflict-version-\(UUID())", isDirectory: true)
            directory = root.appendingPathComponent("designs", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("versions"), withIntermediateDirectories: true)
            preferences = TestPreferences(codex: root.appendingPathComponent("missing-codex").path)
            coordinator = ProjectWindowCoordinator(defaults: preferences.defaults)
            url = directory.appendingPathComponent("Bracket.lad")
            try ProjectStore.write(LADProject(messages: [ChatMessage(role: "user", content: "Make a bracket")], revisions: [],
                                              selectedRevisionID: nil, projectID: projectID, projectName: "Bracket"), to: url)
            _ = NSApplication.shared
            window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1280, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isReleasedWhenClosed = false
            test.addTeardownBlock { @MainActor [self] in
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
                if let sheet = window.attachedSheet { window.endSheet(sheet) }
                window.orderOut(nil); window.contentView = nil; window.close()
                for state in states { state.cancel(); state.newProject() }
                preferences.remove()
                try? FileManager.default.removeItem(at: root)
            }
        }

        func open() throws -> AppState {
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory, conflictVersions: iCloud.source),
                                 python: "/nonexistent/python", defaults: preferences.defaults)
            states.append(state)
            state.loadProject(try ProjectAutosaveStore.readProject(from: url), from: url)
            return state
        }

        /// Another Mac's version of the design, with a request of its own.
        func setAside(_ request: String, computer: String? = "Studio Mac", _ change: (inout LADProject) -> Void = { _ in }) throws -> ProjectConflictVersion {
            var project = try ProjectStore.read(from: url, caching: false)
            project.messages.append(ChatMessage(role: "user", content: request))
            change(&project)
            let place = root.appendingPathComponent("versions/\(UUID().uuidString).lad")
            try ProjectStore.write(project, to: place)
            let version = ProjectConflictVersion(id: .init(value: UUID().uuidString as NSString), url: place, computer: computer,
                                                 date: Date(timeIntervalSince1970: 1_798_000_000))
            iCloud.add(version)
            return version
        }

        func showDesign(_ state: AppState) throws -> NSWindow {
            guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required to show the design.") }
            let host = NSHostingView(rootView: WorkspaceView(state: state))
            host.sizingOptions = []
            host.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            return window
        }

        /// Looks again the way returning to the design does.
        func assertAsksNothing(_ state: AppState, _ message: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            for _ in 0..<3 {
                state.setActiveProject(true)
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertNil(state.unpresentedConflictVersion, message, file: file, line: line)
            }
        }

        /// The red pixels a button has where the whole dialog is drawn.
        static func redPixels(of button: NSView, in dialog: NSView) throws -> Int {
            dialog.layoutSubtreeIfNeeded()
            let area = dialog.convert(button.bounds, from: button).intersection(dialog.bounds)
            let image = try XCTUnwrap(dialog.bitmapImageRepForCachingDisplay(in: area))
            dialog.cacheDisplay(in: area, to: image)
            var count = 0
            for y in 0..<image.pixelsHigh {
                for x in 0..<image.pixelsWide {
                    guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.5 else { continue }
                    if color.redComponent > 0.6, color.redComponent > color.greenComponent + 0.35, color.redComponent > color.blueComponent + 0.35 { count += 1 }
                }
            }
            return count
        }

        static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

        func designs() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".lad") }.sorted()
        }

        /// Records its own failure, which SwiftUI can hide when the test throws.
        func waitUntil(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(30)
            while !condition() {
                guard ContinuousClock.now < deadline else {
                    XCTFail("Timed out waiting until \(what).", file: file, line: line)
                    throw CancellationError()
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }
}
