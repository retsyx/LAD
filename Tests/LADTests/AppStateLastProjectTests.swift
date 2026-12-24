import AppKit
import SwiftUI
import XCTest
@testable import LAD

/// What opens at launch when the last design's file is not where it was.
@MainActor
final class AppStateLastProjectTests: XCTestCase {
    func testARenamedFileOpensWhateverTookItsPlace() async throws {
        let fixture = try Fixture(self)
        let original = try await fixture.saveLast("Bracket", in: fixture.elsewhere)
        let renamed = fixture.elsewhere.appendingPathComponent("Shelf holder.lad")
        try FileManager.default.moveItem(at: original, to: renamed)
        // Copies of it, one of them newer and one under its former name.
        for copy in [original, fixture.elsewhere.appendingPathComponent("Another.lad"), fixture.designs.appendingPathComponent("Bracket.lad")] {
            try fixture.copy(renamed, to: copy, prompt: "In a copy")
        }
        let state = try await fixture.launch()
        XCTAssertNil(state.error)
        XCTAssertEqual(state.projectURL.map(ProjectFileOrigin.canonicalURL), ProjectFileOrigin.canonicalURL(renamed))
        XCTAssertEqual(state.prompt, "In the last design")
    }

    func testAPackageReplacedWhileOpenIsStillKnownOnceRenamed() async throws {
        let fixture = try Fixture(self)
        let url = try await fixture.saveLast("Bracket", in: fixture.elsewhere)
        let open = try await fixture.launch()
        // iCloud can deliver a version as a new package.
        try fixture.copy(url, to: fixture.elsewhere.appendingPathComponent(".new.lad"), prompt: "From elsewhere")
        _ = try FileManager.default.replaceItemAt(url, withItemAt: fixture.elsewhere.appendingPathComponent(".new.lad"))
        open.checkForNewerFile()
        try await fixture.waitUntil("the new version shows") { open.prompt == "From elsewhere" }
        await open.prepareToQuit()
        try FileManager.default.moveItem(at: url, to: fixture.elsewhere.appendingPathComponent("Shelf holder.lad"))
        let state = try await fixture.launch()
        XCTAssertNil(state.error)
        XCTAssertEqual(state.projectURL?.lastPathComponent, "Shelf holder.lad")
    }

    func testAnotherFileOfTheDesignOpensWithAWarning() async throws {
        let fixture = try Fixture(self)
        for sameFolder in [true, false] {
            let original = try await fixture.saveLast("Bracket", in: fixture.elsewhere)
            let folder = sameFolder ? fixture.elsewhere : fixture.designs
            let copy = folder.appendingPathComponent(sameFolder ? "Bracket copy.lad" : "Bracket.lad")
            try fixture.copy(original, to: copy, prompt: "In an older copy")
            try FileManager.default.removeItem(at: original)
            let state = try await fixture.launch()
            XCTAssertEqual(state.prompt, "In an older copy")
            let elsewhere = fixture.elsewhere.path, designs = fixture.designs.path
            XCTAssertEqual(state.error, sameFolder
                ? "“Bracket” could not be found in \(elsewhere). This window shows “Bracket copy”, which holds the same design but may be an older copy."
                : "“Bracket” could not be found in \(elsewhere). This window shows “Bracket” in \(designs), which holds the same design but may be an older copy.")
            // Said once: work goes on in the file the window shows.
            await state.prepareToQuit()
            let next = try await fixture.launch()
            XCTAssertNil(next.error)
            XCTAssertEqual(next.projectURL?.lastPathComponent, copy.lastPathComponent)
            await next.prepareToQuit()
            try FileManager.default.removeItem(at: copy)
        }
    }

    /// As on a Mac that has shown no design yet.
    func testTheFirstLaunchPassesOverADesignThatCannotBeRead() async throws {
        for hasAnother in [true, false] {
            let fixture = try Fixture(self), readable = fixture.designs.appendingPathComponent("Bracket.lad")
            let damaged = fixture.designs.appendingPathComponent("Damaged.lad")
            for url in hasAnother ? [readable, damaged] : [damaged] {
                try ProjectStore.write(LADProject(messages: [ChatMessage(role: "user", content: "Make a bracket")], revisions: [],
                                                  projectID: UUID(), projectName: "Bracket", draftPrompt: "In the last design"), to: url)
            }
            if hasAnother { try FileManager.default.setAttributes([.modificationDate: Date.now - 600], ofItemAtPath: readable.path) }
            try Data("{".utf8).write(to: damaged.appendingPathComponent("project.json"))
            let state = fixture.state()
            state.start()
            try await fixture.waitUntil("the launch is over") { !state.isWorking }
            XCTAssertNil(state.error)
            XCTAssertEqual(state.projectURL?.lastPathComponent, hasAnother ? "Bracket.lad" : nil)
            XCTAssertEqual(state.prompt, hasAnother ? "In the last design" : "")
            XCTAssertEqual(state.activity, "Ready")
            XCTAssertEqual(try Data(contentsOf: damaged.appendingPathComponent("project.json")), Data("{".utf8))
            guard hasAnother else { continue }
            state.messages.append(ChatMessage(role: "user", content: "Make it wider")); state.showGrid.toggle()
            try await fixture.waitUntil("the design is saved") { state.projectURL != nil && !state.hasUnsavedChanges }
            let saved = try ProjectStore.read(from: try XCTUnwrap(state.projectURL), caching: false)
            XCTAssertEqual(saved.messages.last?.content, "Make it wider")
        }
    }

    func testTheWarningTellsICloudDriveFromItsLADFolder() {
        let designs = ProjectSaveLocation.cloudDirectory(), copies = designs.deletingLastPathComponent()
        func warning(_ missing: URL, _ shown: URL) -> String? {
            AppState.warning(restoring: .init(project: LADProject(messages: [], revisions: []), url: shown.appendingPathComponent("Bracket.lad"), mayBeCopy: true),
                             insteadOf: missing.appendingPathComponent("Bracket.lad"))
        }
        XCTAssertEqual(warning(designs, copies),
            "“Bracket” could not be found in iCloud Drive/LAD. This window shows “Bracket” in iCloud Drive (top level), which holds the same design but may be an older copy.")
        XCTAssertEqual(warning(copies, designs),
            "“Bracket” could not be found in iCloud Drive (top level). This window shows “Bracket” in iCloud Drive/LAD, which holds the same design but may be an older copy.")
    }

    func testTheWarningStaysWhenThePreviewFailsToo() async throws {
        let fixture = try Fixture(self)
        let original = try await fixture.saveLast("Bracket", in: fixture.elsewhere, versions: 1)
        try fixture.copy(original, to: fixture.designs.appendingPathComponent("Bracket.lad"))
        try FileManager.default.removeItem(at: original)
        let state = try await fixture.launch()
        try await fixture.waitUntil("the preview failed") { !state.isWorking }
        XCTAssertEqual(state.activity, "Preview needs attention")
        XCTAssertTrue(state.error?.contains("may be an older copy.\n\n") == true, state.error ?? "none")
    }

    func testARestoredWindowWarnsAboutAnotherFileToo() async throws {
        let fixture = try Fixture(self)
        let original = try await fixture.saveLast("Bracket", in: fixture.elsewhere)
        let id = try XCTUnwrap(ProjectStore.read(from: original).projectID)
        try fixture.copy(original, to: fixture.designs.appendingPathComponent("Bracket.lad"))
        let renamed = fixture.elsewhere.appendingPathComponent("Shelf holder.lad")
        try FileManager.default.moveItem(at: original, to: renamed)
        var state = fixture.state()
        state.start(restoringRecent: false, opening: original, restoringProjectID: id)
        try await fixture.waitUntil("the design is open") { state.projectURL != nil || state.error != nil }
        XCTAssertNil(state.error)
        XCTAssertEqual(state.projectURL?.lastPathComponent, "Shelf holder.lad")
        await state.prepareToQuit()

        try FileManager.default.removeItem(at: renamed)
        state = fixture.state()
        state.start(restoringRecent: false, opening: original, restoringProjectID: id)
        try await fixture.waitUntil("a design is open") { state.projectURL != nil && state.error != nil }
        XCTAssertTrue(state.error?.hasPrefix("“Bracket” could not be found") == true, state.error ?? "")
    }

    func testAnUnavailableFolderIsNamedInsteadOfOpeningACopy() async throws {
        let fixture = try Fixture(self)
        let original = try await fixture.saveLast("Bracket", in: fixture.elsewhere)
        let copy = fixture.designs.appendingPathComponent("Bracket.lad")
        try fixture.copy(original, to: copy)
        let bytes = try ProjectStore.readArchive(from: copy)
        let away = fixture.elsewhere.deletingLastPathComponent().appendingPathComponent("Away")
        try FileManager.default.moveItem(at: fixture.elsewhere, to: away)
        var state = try await fixture.launch()
        XCTAssertNil(state.projectURL)
        XCTAssertFalse(state.canSaveProject)
        XCTAssertEqual(state.error, "“Bracket” is in \(fixture.elsewhere.path), which is not available. Open the design once it is, or start a new design.")
        await state.prepareToQuit()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.elsewhere.path))
        XCTAssertEqual(try ProjectStore.readArchive(from: copy), bytes)

        // It opens as before when the folder is back.
        try FileManager.default.moveItem(at: away, to: fixture.elsewhere)
        state = try await fixture.launch()
        XCTAssertNil(state.error)
        XCTAssertEqual(state.projectURL?.path, original.path)
    }

    func testADisconnectedDiskIsNamedInsteadOfOpeningACopy() async throws {
        let fixture = try Fixture(self)
        let original = try await fixture.saveLast("Bracket", in: fixture.elsewhere)
        try fixture.copy(original, to: fixture.designs.appendingPathComponent("Bracket.lad"))
        let disk = "LAD test \(UUID())"
        for path in ["/Volumes/\(disk)/Designs/Bracket.lad", "/Volumes/\(disk)/Bracket.lad"] {
            fixture.defaults.set(path, forKey: "lastAutosavedProjectPath")
            let state = try await fixture.launch()
            XCTAssertNil(state.projectURL)
            XCTAssertEqual(state.error, "“Bracket” is on the disk “\(disk)”, which is not connected. Connect it and open the design again, or start a new design.")
        }
    }

    func testAMissingDesignWithoutCopiesIsReported() async throws {
        let fixture = try Fixture(self)
        let original = try await fixture.saveLast("Bracket", in: fixture.elsewhere)
        _ = try await fixture.saveLast("Other design", in: fixture.designs)
        fixture.defaults.set(original.path, forKey: "lastAutosavedProjectPath")
        fixture.defaults.set(try ProjectStore.read(from: original).projectID?.uuidString, forKey: "lastAutosavedProjectID")
        try FileManager.default.removeItem(at: original)
        for hasIdentity in [true, false] {
            if !hasIdentity { fixture.defaults.removeObject(forKey: "lastAutosavedProjectID") }
            let state = try await fixture.launch()
            XCTAssertNil(state.projectURL)
            XCTAssertEqual(state.error, "“Bracket” could not be found in \(fixture.elsewhere.path). Open its .lad file or start a new design.")
        }
    }

    func testTheWindowShowsTheWarningAboveTheComposerUntilItIsDismissed() async throws {
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required to show the design.") }
        let fixture = try Fixture(self)
        let original = try await fixture.saveLast("Bracket", in: fixture.elsewhere)
        try fixture.copy(original, to: fixture.designs.appendingPathComponent("Bracket.lad"))
        try FileManager.default.removeItem(at: original)
        let state = try await fixture.launch()
        for width in [1080, 1800] as [CGFloat] {
            let warning = state.error
            let window = fixture.show(state, width: width)
            let shown = try fixture.warningHeight(in: window, named: "warning-\(Int(width))")
            XCTAssertGreaterThan(shown, 40)
            state.error = nil
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(try fixture.warningHeight(in: window), 0)
            state.error = warning
            fixture.close(window)
        }
    }

    func testTheWindowSaysWhyTheLastDesignIsUnavailable() async throws {
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required to show the design.") }
        let fixture = try Fixture(self)
        let original = try await fixture.saveLast("Bracket", in: fixture.elsewhere)
        try fixture.copy(original, to: fixture.designs.appendingPathComponent("Bracket.lad"))
        let long = String(repeating: "Bracket for the long shelf ", count: 8)
        for (name, path) in [("disk", "/Volumes/LAD test disk/Designs/Bracket.lad"), ("long", "/Volumes/LAD test disk/\(long)/\(long).lad"),
                             ("folder", "/Users/Shared/LAD test folder/Bracket.lad")] {
            fixture.defaults.set(path, forKey: "lastAutosavedProjectPath")
            let state = try await fixture.launch()
            let window = fixture.show(state, width: 1080)
            XCTAssertGreaterThan(try fixture.warningHeight(in: window, named: "unavailable-\(name)"), 40, name)
            fixture.close(window)
        }
    }

    @MainActor
    private final class Fixture {
        /// The default folder for designs, and another one.
        let designs: URL, elsewhere: URL
        private let preferences = TestPreferences(codex: "/nonexistent/codex")
        private var states: [AppState] = []
        var defaults: UserDefaults { preferences.defaults }

        init(_ test: XCTestCase) throws {
            let root = ProjectFileOrigin.canonicalURL(FileManager.default.temporaryDirectory)
                .appendingPathComponent("LAD-last-design-\(UUID())", isDirectory: true)
            designs = root.appendingPathComponent("LAD", isDirectory: true)
            elsewhere = root.appendingPathComponent("Elsewhere", isDirectory: true)
            for folder in [designs, elsewhere] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            test.addTeardownBlock { @MainActor [self] in
                for state in states { state.cancel(); state.newProject() }
                try? FileManager.default.removeItem(at: root)
                ProjectPackage.clearSessionCache()
            }
        }

        func state() -> AppState {
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: designs), python: "/nonexistent/python",
                                 geometryCache: nil, defaults: preferences.defaults)
            state.setActiveProject(true)
            states.append(state)
            return state
        }

        /// Saves a design that LAD showed last.
        func saveLast(_ name: String, in folder: URL, versions: Int = 0) async throws -> URL {
            let url = folder.appendingPathComponent("\(name).lad")
            let revisions = (0..<versions).map { _ in ProjectRevision(model: .bracket) }
            try ProjectStore.write(LADProject(messages: [ChatMessage(role: "user", content: "Make a bracket")], revisions: revisions,
                                              selectedRevisionID: revisions.last?.id, projectID: UUID(), projectName: name), to: url)
            let state = state()
            state.loadProject(try ProjectAutosaveStore.readProject(from: url), from: url)
            state.prompt = "In the last design"
            await state.prepareToQuit()
            XCTAssertFalse(state.hasUnsavedChanges, state.saveStatus ?? "")
            return url
        }

        func copy(_ source: URL, to url: URL, prompt: String? = nil) throws {
            try FileManager.default.copyItem(at: source, to: url)
            guard let prompt else { return }
            var project = try ProjectStore.read(from: url, caching: false)
            project.draftPrompt = prompt
            try ProjectStore.write(project, to: url)
        }

        func launch() async throws -> AppState {
            let state = state()
            state.start()
            try await waitUntil("the launch is over") { state.projectURL != nil || state.error != nil }
            return state
        }

        /// The design's window as it ships.
        func show(_ state: AppState, width: CGFloat) -> NSWindow {
            _ = NSApplication.shared
            let host = NSHostingView(rootView: WorkspaceView(state: state))
            host.sizingOptions = []
            host.appearance = NSAppearance(named: .darkAqua)
            let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: width, height: 700),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.5))
            return window
        }

        func close(_ window: NSWindow) {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        /// How many points tall the panel is that "Needs attention" shows in,
        /// along its right margin, where it is one color.
        func warningHeight(in window: NSWindow, named name: String? = nil) throws -> Int {
            let host = try XCTUnwrap(window.contentView)
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if let name, let folder = ProcessInfo.processInfo.environment["LAD_RENDER_DIR"] {
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
            }
            func components(_ color: Color) throws -> [CGFloat] {
                let color = try XCTUnwrap(NSColor(color).usingColorSpace(bitmap.colorSpace))
                return [color.redComponent, color.greenComponent, color.blueComponent]
            }
            let expected = zip(try components(Palette.accent), try components(Palette.panel)).map { Int((($0 * 0.07 + $1 * 0.93) * 255).rounded()) }
            let scale = CGFloat(bitmap.pixelsHigh) / host.bounds.height, x = Int((host.bounds.width - 22) * scale)
            let data = try XCTUnwrap(bitmap.bitmapData), first = bitmap.bitmapFormat.contains(.alphaFirst) ? 1 : 0
            return Int(CGFloat((0..<bitmap.pixelsHigh).filter { y in
                let offset = y * bitmap.bytesPerRow + x * bitmap.bitsPerPixel / 8 + first
                return (0..<3).allSatisfy { abs(Int(data[offset + $0]) - expected[$0]) <= 2 }
            }.count) / scale)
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
