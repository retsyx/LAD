import AppKit
import XCTest
@testable import LAD

/// LAD saves what it works out by itself about a design, such as its receipt
/// and thumbnail, where it can. Losing them costs the user nothing, so only a
/// change someone made is ever called unsaved.
@MainActor
final class AppStateDerivedSaveTests: XCTestCase {
    func testADesignThatCannotBeWrittenStaysQuietUntilSomeoneChangesIt() async throws {
        let fixture = try Fixture(self), state = fixture.state
        try fixture.setWritable(false)
        let bytes = try fixture.bytes()
        try await fixture.open()
        XCTAssertEqual(fixture.statuses, [])
        XCTAssertFalse(state.hasUnsavedChanges)
        XCTAssertFalse(state.retriesSave)
        XCTAssertEqual(state.agentPersistenceStatus["status"] as? String, "saved")
        let saves = state.startedSaves
        XCTAssertGreaterThan(saves, 0, "LAD tried to save the thumbnail")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(state.startedSaves, saves, "Nothing is tried again")
        XCTAssertEqual(try fixture.bytes(), bytes)

        state.messages.append(ChatMessage(role: "user", content: "Asked here"))
        state.saveProject()
        try await fixture.waitUntil("the change is reported") { state.saveStatus?.hasPrefix("Not saved: ") == true }
        XCTAssertTrue(state.hasUnsavedChanges)
        XCTAssertTrue(state.retriesSave)
        try await fixture.waitUntil("it is tried again") { state.startedSaves > saves + 2 }
        try fixture.setWritable(true)
        try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges }
        let saved = try ProjectStore.read(from: fixture.url, caching: false)
        XCTAssertEqual(saved.messages.last?.content, "Asked here")
        XCTAssertEqual(saved.thumbnailData, Fixture.thumbnail)
    }

    func testADesignThatCanBeWrittenGetsItsThumbnail() async throws {
        let fixture = try Fixture(self)
        try await fixture.open()
        XCTAssertEqual(try ProjectStore.read(from: fixture.url, caching: false).thumbnailData, Fixture.thumbnail)
        XCTAssertFalse(fixture.state.hasUnsavedChanges)
        XCTAssertEqual(fixture.statuses, [])
    }

    func testClosingQuittingAndReplacingAnUnchangedDesignAskNothing() async throws {
        let fixture = try Fixture(self), state = fixture.state
        try fixture.setWritable(false)
        try await fixture.open()
        var asked = 0
        let coordinator = ProjectWindowCoordinator(defaults: fixture.defaults, saveUnsavedProject: { _ in asked += 1; return false })
        coordinator.register(state, id: UUID(), sourceURL: fixture.url)
        try await state.flushForReplacement()
        XCTAssertFalse(state.hasUnsavedChanges)
        let quits = await coordinator.prepareToQuit()
        XCTAssertTrue(quits)
        XCTAssertEqual(asked, 0)
        XCTAssertEqual(fixture.statuses, [])
    }

    /// A change can come while the file is being written for LAD alone.
    func testAChangeMadeDuringLADsOwnSaveIsReported() async throws {
        for typed in [true, false] {
            let gate = Gate()
            let fixture = try Fixture(self, gate: gate), state = fixture.state
            try fixture.setWritable(false)
            state.loadProject(try fixture.project(), from: fixture.url)
            try await fixture.waitUntil("LAD's own save is under way") { gate.isWaiting }
            if typed { state.prompt = "Typed meanwhile" }
            else {
                state.messages.append(ChatMessage(role: "user", content: "Asked meanwhile"))
                state.saveProject()
            }
            gate.open()
            try await fixture.waitUntil("the change is reported") { state.saveStatus?.hasPrefix("Not saved: ") == true }
            try await Task.sleep(for: .milliseconds(1_200))
            XCTAssertTrue(state.hasUnsavedChanges)
            XCTAssertTrue(state.saveStatus?.hasPrefix("Not saved: ") == true, state.saveStatus ?? "none")
            try fixture.setWritable(true)
            try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges }
            let saved = try ProjectStore.read(from: fixture.url, caching: false)
            if typed { XCTAssertEqual(saved.draftPrompt, "Typed meanwhile") }
            else { XCTAssertEqual(saved.messages.last?.content, "Asked meanwhile") }
        }
    }

    func testAChangeTakenBackLeavesNothingUnsaved() async throws {
        let fixture = try Fixture(self), state = fixture.state
        try fixture.setWritable(false)
        try await fixture.open()
        state.saveRetryDelays = .seconds(3_600)...(.seconds(3_600))
        state.showGrid.toggle()
        try await fixture.waitUntil("the change is reported") { state.retriesSave }
        state.showGrid.toggle()
        try await fixture.waitUntil("nothing is left to save") { !state.hasUnsavedChanges }
        XCTAssertNil(state.saveStatus)
        XCTAssertFalse(state.retriesSave)
    }

    /// The file has the name Finder gave it, so the design finds it again.
    func testANameGivenInFinderIsNoUnsavedChange() async throws {
        let fixture = try Fixture(self, name: "Design", file: "Named in Finder"), state = fixture.state
        try fixture.setWritable(false)
        try await fixture.open()
        XCTAssertEqual(state.projectDisplayName, "Named in Finder")
        await state.prepareToQuit()
        XCTAssertFalse(state.hasUnsavedChanges, state.saveStatus ?? "")
        XCTAssertNil(state.saveStatus)
        // A name given here is the user's own change.
        state.continueShowing()
        try state.renameProject(to: "Named here")
        try await fixture.waitUntil("the name is reported") { state.saveStatus?.hasPrefix("Not saved: ") == true }
        XCTAssertTrue(state.hasUnsavedChanges)
    }

    /// The window alone has a design whose file is gone.
    func testAnUnchangedDesignWhoseFileIsGoneIsReported() async throws {
        let fixture = try Fixture(self), state = fixture.state
        let project = try fixture.project()
        try FileManager.default.removeItem(at: fixture.url)
        state.loadProject(project, from: fixture.url)
        try await fixture.waitUntil("the design is reported") { state.saveStatus?.hasPrefix("Not saved: ") == true }
        await state.prepareToQuit()
        XCTAssertTrue(state.hasUnsavedChanges)
        XCTAssertTrue(state.saveStatus?.hasPrefix("Not saved: ") == true)
    }

    /// A design from before LAD kept receipts and parts, on a read-only disk.
    func testAnOlderDesignOnAReadOnlyDiskIsCheckedWithoutBeingCalledUnsaved() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to verify saved design replays.")
        }
        let volume = try TestVolume.mount(TestVolume.hfs, in: self), url = volume.appendingPathComponent("Older.lad")
        let revision = ProjectRevision(model: ModelSpec(title: "Box", summary: "A box.", units: "mm", script: "result = cq.Solid.makeBox(2,3,4)"))
        let project = LADProject(messages: [ChatMessage(role: "user", content: "Make a box")], revisions: [revision],
                                 selectedRevisionID: revision.id, projectID: UUID(), projectName: "Older")
        try ProjectStore.write(project, to: url)
        for readOnly in [true, false] {
            try TestVolume.disconnect(volume)
            try TestVolume.reconnect(volume, readOnly: readOnly)
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("LAD-\(UUID())")),
                                 geometryCache: nil, defaults: TestPreferences(codex: "/nonexistent/codex").defaults)
            addTeardownBlock { @MainActor in state.cancel(); state.newProject() }
            var statuses: [String?] = []
            let observation = ObservationRecorder({ state.saveStatus }) { statuses.append($0) }
            state.loadProject(try ProjectAutosaveStore.readProject(from: url), from: url)
            let deadline = ContinuousClock.now + .seconds(90)
            while state.revisions.first?.validatedHash == nil || state.projectThumbnailWork.renders == 0 || state.hasUnsavedChanges ||
                    (!readOnly && (try? ProjectStore.read(from: url, caching: false))?.thumbnailData == nil) {
                guard ContinuousClock.now < deadline, state.error == nil else {
                    return XCTFail("The design was not checked: \(state.saveStatus ?? "none"), \(state.error ?? "none")")
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(statuses, [])
            await state.prepareToQuit()
            XCTAssertFalse(state.hasUnsavedChanges, state.saveStatus ?? "")
            let saved = try ProjectStore.read(from: url, caching: false)
            XCTAssertEqual(saved.revisions[0].validatedHash == nil, readOnly)
            XCTAssertEqual(saved.thumbnailData == nil, readOnly)
            withExtendedLifetime(observation) {}
        }
    }

    /// Holds the first save once it has checked the file.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock(), opened = DispatchSemaphore(value: 0)
        private var waits = false, passed = false
        var isWaiting: Bool { lock.withLock { waits } }

        func pass() {
            guard lock.withLock({ if passed { return false }; passed = true; waits = true; return true }) else { return }
            _ = opened.wait(timeout: .now() + 20)
        }

        func open() { opened.signal() }
    }

    /// A design with one version and no thumbnail yet, whose preview is ready.
    @MainActor
    private final class Fixture {
        static let thumbnail: Data = {
            let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            for y in 0..<2 { for x in 0..<2 { image.setColor(NSColor(deviceRed: 0.2, green: 0.3, blue: 0.5, alpha: 1), atX: x, y: y) } }
            return image.representation(using: .png, properties: [:])!
        }()

        let url: URL
        let state: AppState
        let preferences = TestPreferences(codex: "/nonexistent/codex")
        var defaults: UserDefaults { preferences.defaults }
        private(set) var statuses: [String?] = []
        private var observation: ObservationRecorder?

        init(_ test: XCTestCase, name: String = "Design", file: String? = nil, gate: Gate? = nil) throws {
            guard getuid() != 0 else { throw XCTSkip("Filesystem permission failures need an unprivileged test process.") }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-derived-save-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            url = folder.appendingPathComponent("\(file ?? name).lad")
            state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: folder, didReach: gate.map { gate in { @Sendable step, _ in if step == .checked { gate.pass() } } }),
                             python: "/nonexistent/python", thumbnailRenderer: { _, _ in Fixture.thumbnail }, geometryCache: nil,
                             defaults: preferences.defaults)
            state.saveRetryDelays = .milliseconds(20)...(.milliseconds(20))
            let parts = [PartNode(id: "body", name: "Body", solidIndices: [0])]
            let revision = ProjectRevision(model: ModelSpec(title: "Fixture", summary: "A solid", units: "mm", script: "result = cq.Solid.makeBox(1, 1, 1)"),
                                           parts: parts, validatedHash: String(repeating: "a", count: 64))
            try ProjectStore.write(LADProject(messages: [ChatMessage(role: "user", content: "Make a box")], revisions: [revision],
                                              selectedRevisionID: revision.id, projectID: UUID(), projectName: name), to: url)
            observation = ObservationRecorder({ [state] in state.saveStatus }) { [weak self] in self?.statuses.append($0) }
            test.addTeardownBlock { @MainActor [self] in
                gate?.open()
                try? setWritable(true)
                state.cancel(); state.newProject()
                try? FileManager.default.removeItem(at: folder)
            }
        }

        func project() throws -> LADProject {
            var project = try ProjectAutosaveStore.readProject(from: url)
            project.revisions[0].preview = PreviewMesh(vertices: [[0,0,0],[1,0,0],[0,1,0],[0,0,1]], triangles: [[0,2,1],[0,1,3],[0,3,2],[1,2,3]],
                edges: [], bounds: [0,0,0,1,1,1], volume: 1.0 / 6, area: 2.366, solids: 1, faces: 4, buildSeconds: 0, threads: 1,
                stepPath: "/nonexistent/model.step", parts: project.revisions[0].parts, validatedHash: project.revisions[0].validatedHash)
            return project
        }

        /// Until LAD has rendered the thumbnail and tried to save it.
        func open() async throws {
            state.loadProject(try project(), from: url)
            let saves = state.startedSaves
            try await waitUntil("LAD tried to save the thumbnail") { self.state.startedSaves > saves }
            for _ in 0..<250 where state.hasUnsavedChanges { try await Task.sleep(for: .milliseconds(20)) }
        }

        func setWritable(_ writable: Bool) throws {
            let folder = url.deletingLastPathComponent(), manager = FileManager.default
            let folders = try [folder, url] + manager.subpathsOfDirectory(atPath: url.path).map(url.appendingPathComponent).filter {
                var isDirectory: ObjCBool = false
                return manager.fileExists(atPath: $0.path, isDirectory: &isDirectory) && isDirectory.boolValue
            }
            for folder in folders { try manager.setAttributes([.posixPermissions: writable ? 0o755 : 0o555], ofItemAtPath: folder.path) }
        }

        func bytes() throws -> Data { try ProjectStore.readArchive(from: url) }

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
