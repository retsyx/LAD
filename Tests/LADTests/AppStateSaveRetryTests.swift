import AppKit
import XCTest
@testable import LAD

/// A design that could not be saved for a passing reason, such as a full or
/// disconnected disk.
@MainActor
final class AppStateSaveRetryTests: XCTestCase {
    func testAFailedSaveIsTriedAgainWithGrowingWaitsUntilItSucceeds() async throws {
        let fixture = try await Fixture(self), state = fixture.state
        state.saveRetryDelays = .milliseconds(100)...(.milliseconds(400))
        try fixture.setWritable(false)
        state.messages.append(ChatMessage(role: "user", content: "Typed with a full disk"))
        let first = state.startedSaves + 1, start = ContinuousClock.now
        state.showGrid = false
        try await fixture.waitUntil("the save fails") { state.retriesSave }
        let message = try XCTUnwrap(state.saveStatus)
        XCTAssertTrue(message.hasPrefix("Not saved:"), message)

        // The time each further attempt starts at the earliest, and the wait after it.
        let schedule = [(100, 200), (300, 400), (700, 400), (1_100, 400)]
        var attempts = 0
        while attempts < schedule.count {
            guard start.duration(to: .now) < .seconds(30) else { return XCTFail("Only \(attempts) further attempts") }
            XCTAssertEqual(state.saveStatus, message, "LAD's own attempts leave the header alone")
            if state.startedSaves > first + attempts {
                attempts = min(state.startedSaves - first, schedule.count)
                let (earliest, wait) = schedule[attempts - 1]
                XCTAssertEqual(state.saveRetryDelay, .milliseconds(wait), "Attempt \(attempts)")
                XCTAssertGreaterThanOrEqual(start.duration(to: .now), .milliseconds(earliest), "Attempt \(attempts)")
            }
            try await Task.sleep(for: .milliseconds(2))
        }

        try fixture.setWritable(true)
        try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges }
        XCTAssertNil(state.saveStatus)
        XCTAssertFalse(state.retriesSave)
        XCTAssertEqual(try ProjectStore.read(from: fixture.url, caching: false).messages.last?.content, "Typed with a full disk")
        let saves = state.startedSaves
        state.retrySave(); state.retrySave(automatically: true)
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(state.startedSaves, saves, "Nothing is left to save")
    }

    func testOtherAttemptsStartOverWithTheShortestWait() async throws {
        let fixture = try await Fixture(self), state = fixture.state
        state.saveRetryDelays = .milliseconds(50)...(.seconds(3_600))
        try fixture.setWritable(false)
        state.showGrid = false
        try await fixture.waitUntil("several attempts failed") { state.saveRetryDelay >= .milliseconds(400) }
        state.retrySave()
        XCTAssertEqual(state.saveRetryDelay, .milliseconds(50))
        XCTAssertEqual(state.saveStatus, "Saving…", "An attempt the user asked for shows")
        try await fixture.waitUntil("several more failed") { state.saveRetryDelay >= .milliseconds(400) }
        state.retrySave(automatically: true)
        XCTAssertEqual(state.saveRetryDelay, .milliseconds(50), "As when a volume is mounted")
        try await fixture.waitUntil("several more failed") { state.saveRetryDelay >= .milliseconds(400) }
        state.showGrid = true
        XCTAssertEqual(state.saveRetryDelay, .milliseconds(50))
    }

    func testNothingIsTriedAgainDuringAConflict() async throws {
        let fixture = try await Fixture(self), state = fixture.state
        state.saveRetryDelays = .seconds(1)...(.seconds(1))
        try fixture.setWritable(false)
        state.messages.append(ChatMessage(role: "user", content: "Asked here"))
        state.showGrid = false
        try await fixture.waitUntil("the save fails") { state.retriesSave }
        try fixture.setWritable(true)
        // Both hold a request the other lacks.
        try fixture.changeElsewhere(at: fixture.url)
        state.retrySave()
        try await fixture.waitUntil("the conflict is found") { state.saveConflict != nil }
        XCTAssertFalse(state.retriesSave)
        let saves = state.startedSaves, bytes = try ProjectStore.readArchive(from: fixture.url)
        state.retrySave(); state.retrySave(automatically: true)
        try await Task.sleep(for: .milliseconds(1_500))
        XCTAssertEqual(state.startedSaves, saves)
        XCTAssertEqual(try ProjectStore.readArchive(from: fixture.url), bytes)
        XCTAssertTrue(state.hasUnsavedChanges)
    }

    func testAClosedDesignIsTriedAgainOnlyOnceItShowsAgain() async throws {
        let fixture = try await Fixture(self), state = fixture.state, coordinator = fixture.coordinator
        state.saveRetryDelays = .milliseconds(20)...(.milliseconds(20))
        let window = UUID()
        coordinator.register(state, id: window, sourceURL: fixture.url)
        try fixture.setWritable(false)
        state.messages.append(ChatMessage(role: "user", content: "Asked before closing"))
        state.showGrid = false
        try await fixture.waitUntil("the save fails") { state.retriesSave }

        coordinator.windowClosed(window)
        try await Task.sleep(for: .milliseconds(300))
        let saves = state.startedSaves
        coordinator.retryFailedSaves(); state.retrySave(); state.retrySave(automatically: true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(state.startedSaves, saves)
        XCTAssertTrue(state.hasUnsavedChanges)

        var request: ProjectWindowRequest?
        coordinator.openProject(at: fixture.url) { request = $0 }
        try await fixture.waitUntil("its window opens again") { request != nil }
        try fixture.setWritable(true)
        let session = ProjectWindowSession(state: AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: fixture.directory), defaults: fixture.defaults))
        coordinator.register(session, id: try XCTUnwrap(request).id, sourceURL: fixture.url)
        XCTAssertTrue(session.state === state)
        try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges }
        XCTAssertEqual(try ProjectStore.read(from: fixture.url, caching: false).messages.last?.content, "Asked before closing")
    }

    func testReturningToLADTriesAgain() async throws {
        let fixture = try await Fixture(self), state = fixture.state
        fixture.coordinator.register(state, id: UUID(), sourceURL: fixture.url)
        state.saveRetryDelays = .seconds(3_600)...(.seconds(3_600))
        try fixture.setWritable(false)
        state.showGrid = false
        try await fixture.waitUntil("the save fails") { state.retriesSave }
        try fixture.setWritable(true)
        fixture.coordinator.retryFailedSaves()
        try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges }
        XCTAssertEqual(try ProjectStore.read(from: fixture.url, caching: false).showGrid, false)
    }

    func testReconnectingADriveSavesItsDesignAndNeverOpensADialog() async throws {
        let volume = try TestVolume.mount(TestVolume.exFAT, in: self)
        let fixture = try await Fixture(self, in: volume), state = fixture.state
        fixture.coordinator.register(state, id: UUID(), sourceURL: fixture.url)
        state.saveRetryDelays = .seconds(3_600)...(.seconds(3_600))
        try TestVolume.disconnect(volume)
        state.messages.append(ChatMessage(role: "user", content: "Asked while disconnected"))
        state.showGrid = false
        try await fixture.waitUntil("the save fails") { state.retriesSave }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: volume.path), [], "Nothing is written in the drive's place")
        try TestVolume.reconnect(volume)
        try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges }
        XCTAssertEqual(try ProjectStore.read(from: fixture.url, caching: false).messages.last?.content, "Asked while disconnected")

        // It comes back changed on another Mac, in a way that needs a choice.
        try TestVolume.disconnect(volume)
        state.messages.append(ChatMessage(role: "user", content: "Asked here"))
        state.showGrid = true
        try await fixture.waitUntil("the save fails") { state.retriesSave }
        let elsewhere = volume.deletingLastPathComponent().appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        try TestVolume.reconnect(volume, at: elsewhere)
        try fixture.changeElsewhere(at: elsewhere.appendingPathComponent(fixture.url.lastPathComponent))
        try TestVolume.disconnect(elsewhere)
        var presented = false
        withObservationTracking { _ = state.unpresentedSaveConflict } onChange: { Task { @MainActor in presented = state.unpresentedSaveConflict != nil } }
        try TestVolume.reconnect(volume)
        try await fixture.waitUntil("the conflict shows in the header") { state.saveConflict != nil }
        await Task.yield()
        XCTAssertFalse(presented)
        XCTAssertNil(state.unpresentedSaveConflict)
        XCTAssertEqual(state.saveStatus, "Not saved: The design was also changed elsewhere. Choose which version to keep.")
        XCTAssertEqual(try ProjectStore.read(from: fixture.url, caching: false).messages.last?.content, "Asked elsewhere")
    }

    @MainActor
    private final class Fixture {
        let directory: URL
        let url: URL
        let state: AppState
        let coordinator: ProjectWindowCoordinator
        private let preferences: TestPreferences
        var defaults: UserDefaults { preferences.defaults }

        init(_ test: XCTestCase, in folder: URL? = nil) async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-save-retry-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            directory = folder ?? root
            url = directory.appendingPathComponent("Design.lad")
            let preferences = TestPreferences(codex: root.appendingPathComponent("missing-codex").path)
            self.preferences = preferences
            coordinator = ProjectWindowCoordinator(defaults: preferences.defaults)
            state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root), python: "/nonexistent/python", defaults: preferences.defaults)
            let project = LADProject(messages: [ChatMessage(role: "user", content: "Make a bracket")], revisions: [],
                                     selectedRevisionID: nil, projectID: UUID(), projectName: "Design")
            try ProjectStore.write(project, to: url)
            state.loadProject(try ProjectAutosaveStore.readProject(from: url), from: url)
            test.addTeardownBlock { @MainActor [self] in
                try? setWritable(true)
                state.cancel(); state.newProject()
                preferences.remove()
                try? FileManager.default.removeItem(at: root)
            }
            try await waitUntil("the design is open and saved") { !self.state.isWorking && !self.state.hasUnsavedChanges }
        }

        /// A read-only package stands in for a full disk.
        func setWritable(_ writable: Bool) throws {
            try FileManager.default.setAttributes([.posixPermissions: writable ? 0o755 : 0o555], ofItemAtPath: url.path)
        }

        func changeElsewhere(at place: URL) throws {
            var project = try ProjectStore.read(from: place, caching: false)
            project.messages.append(ChatMessage(role: "user", content: "Asked elsewhere"))
            try ProjectStore.write(project, to: place)
        }

        func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(60)
            while !condition() {
                guard ContinuousClock.now < deadline else {
                    throw LADError.message("Timed out waiting until \(what). Status: \(state.saveStatus ?? "none")")
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }
}
