import AppKit
import Foundation
import XCTest
@testable import LAD

final class ProjectRequestStopConfirmationTests: XCTestCase {
    private static let canceledNote = "Generation canceled. The last validated design is still available."

    @MainActor
    func testQuittingStopsOnlyRequestsInProgressAndSavesTheCanceledNote() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let working = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), defaults: TestPreferences().defaults)
        working.newProject()
        let finished = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), defaults: TestPreferences().defaults)
        finished.newProjectWithSubmittedRequest()
        let coordinator = ProjectWindowCoordinator(defaults: TestPreferences().defaults, saveUnsavedProject: { _ in
            XCTFail("Both designs save at quit")
            return false
        })
        coordinator.register(working, id: UUID(), sourceURL: nil)
        coordinator.register(finished, id: UUID(), sourceURL: nil)
        XCTAssertTrue(coordinator.projectsWithRequestsInProgress.isEmpty)

        // Quit before yielding the main actor, so no agent starts.
        working.prompt = "Create a design"
        working.submit()
        XCTAssertTrue(coordinator.projectsWithRequestsInProgress.elementsEqual([working], by: ===))
        let shouldQuit = await coordinator.prepareToQuit()

        XCTAssertTrue(shouldQuit)
        XCTAssertFalse(working.hasRequestInProgress)
        XCTAssertEqual(working.messages.map(\.content), ["Create a design", Self.canceledNote])
        XCTAssertEqual(try ProjectStore.read(from: XCTUnwrap(working.projectURL)).messages.map(\.content),
                       ["Create a design", Self.canceledNote])
        XCTAssertFalse(finished.messages.contains { $0.content == Self.canceledNote })
    }

    @MainActor
    func testOnlyClosingTheLastWindowOfADesignStopsItsRequestAndSavesTheCanceledNote() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), defaults: TestPreferences().defaults)
        state.newProject()
        let coordinator = ProjectWindowCoordinator(defaults: TestPreferences().defaults, saveUnsavedProject: { _ in
            XCTFail("The closed design saves")
            return false
        })
        let first = UUID(), second = UUID()
        coordinator.register(state, id: first, sourceURL: nil)
        coordinator.register(state, id: second, sourceURL: nil)
        XCTAssertNil(coordinator.projectStoppedByClosing(first))

        // Close before yielding the main actor, so no agent starts.
        state.prompt = "Create a design"
        state.submit()
        XCTAssertNil(coordinator.projectStoppedByClosing(first), "The design's other window keeps the request")
        coordinator.windowClosed(first)
        XCTAssertTrue(state.hasRequestInProgress)
        XCTAssertTrue(coordinator.projectStoppedByClosing(second) === state)
        coordinator.windowClosed(second)
        XCTAssertFalse(state.hasRequestInProgress)
        await coordinator.prepareToQuit()

        XCTAssertEqual(state.messages.map(\.content), ["Create a design", Self.canceledNote])
        XCTAssertEqual(try ProjectStore.read(from: XCTUnwrap(state.projectURL)).messages.map(\.content),
                       ["Create a design", Self.canceledNote])
    }

    @MainActor
    func testWindowAsksBeforeClosingStopsARequestAndForwardsItsOtherDelegateMessages() async throws {
        TestScreen.hold()
        _ = NSApplication.shared
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required to close a window.") }
        let state = AppState(defaults: TestPreferences().defaults)
        var stopped: AppState? = state
        var answers = [false, true]
        var asked = 0
        let original = RecordingWindowDelegate()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let confirmation = ProjectWindowCloseConfirmation(original: original, projectStoppedByClosing: { stopped }) { project, sheetWindow in
            XCTAssertTrue(project === state)
            XCTAssertTrue(sheetWindow === window)
            asked += 1
            return answers.removeFirst()
        }
        window.delegate = confirmation
        window.orderFront(nil)
        defer { window.close() }

        window.setContentSize(NSSize(width: 240, height: 120))
        XCTAssertEqual(original.resizes, 1)
        window.performClose(nil)
        window.performClose(nil)
        try await waitUntil { asked == 1 }
        await Task.yield()
        XCTAssertEqual(asked, 1, "One close request is asked about at a time")
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(original.shouldCloseRequests, 0)

        window.performClose(nil)
        try await waitUntil { !window.isVisible }
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(original.shouldCloseRequests, 1)

        stopped = nil
        window.orderFront(nil)
        window.performClose(nil)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(original.shouldCloseRequests, 2)
    }

    @MainActor
    func testDroppingAnotherDesignAsksBeforeStoppingTheWindowsRequest() async throws {
        let fixture = try RequestFixture()
        defer { fixture.cleanUp() }
        let dropped = fixture.directory.appendingPathComponent("Lid.lad")
        try ProjectStore.write(LADProject(messages: [], revisions: [], selectedRevisionID: nil, projectID: UUID()), to: dropped)
        let state = fixture.state()
        var answers = [false, true]
        var asked: [(url: URL, project: AppState)] = []
        let coordinator = ProjectWindowCoordinator(defaults: TestPreferences().defaults, saveUnsavedProject: { _ in
            XCTFail("Both designs save")
            return false
        }, loadProject: { project, url in
            let incoming = AppState(autosaveStore: fixture.autosaveStore(), defaults: fixture.preferences.defaults)
            incoming.loadProject(project, from: url)
            return incoming
        }, confirmOpen: { url, project, _ in
            asked.append((url, project))
            return answers.removeFirst()
        })
        let session = ProjectWindowSession(state: state)
        let id = UUID()
        _ = coordinator.register(session, id: id, sourceURL: nil)
        state.prompt = "Create a design"
        state.submit()

        coordinator.replaceProject(at: dropped, in: id)
        coordinator.replaceProject(at: dropped, in: id)
        try await waitUntil { asked.count == 1 }
        await Task.yield()
        XCTAssertEqual(asked.count, 1, "One drop is asked about at a time")
        XCTAssertEqual(asked.first?.url, dropped)
        XCTAssertTrue(asked.first?.project === state)
        XCTAssertTrue(session.state === state)
        XCTAssertTrue(state.hasRequestInProgress, "Declining keeps the request running")

        coordinator.replaceProject(at: dropped, in: id)
        try await waitUntil { session.state !== state }
        XCTAssertEqual(asked.count, 2)
        XCTAssertFalse(state.hasRequestInProgress)
        XCTAssertEqual(state.messages.map(\.content), ["Create a design", Self.canceledNote])
        XCTAssertEqual(try ProjectStore.read(from: XCTUnwrap(state.projectURL)).messages.map(\.content),
                       ["Create a design", Self.canceledNote])
        await coordinator.prepareToQuit()
    }

    @MainActor
    func testWindowAnchorWrapsTheWindowsDelegateToAskBeforeClosingStopsItsRequest() async throws {
        TestScreen.hold()
        _ = NSApplication.shared
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required to close a window.") }
        let fixture = try RequestFixture()
        defer { fixture.cleanUp() }
        let state = fixture.state()
        var answers = [false, true]
        var asked = 0
        let coordinator = ProjectWindowCoordinator(defaults: TestPreferences().defaults, saveUnsavedProject: { _ in
            XCTFail("The closed design saves")
            return false
        }, confirmClose: { project, _ in
            XCTAssertTrue(project === state)
            asked += 1
            return answers.removeFirst()
        })
        let id = UUID()
        coordinator.register(state, id: id, sourceURL: nil)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let original = RecordingWindowDelegate()
        window.delegate = original
        let anchor = ProjectWindowAnchor()
        window.contentView?.addSubview(anchor)
        anchor.configure(id: id, state: state, coordinator: coordinator)
        XCTAssertTrue((window.delegate as? ProjectWindowCloseConfirmation)?.original === original)

        // Another owner may replace the wrapper. The next update wraps its delegate.
        let replacement = RecordingWindowDelegate()
        window.delegate = replacement
        anchor.configure(id: id, state: state, coordinator: coordinator)
        let confirmation = try XCTUnwrap(window.delegate as? ProjectWindowCloseConfirmation)
        XCTAssertTrue(confirmation.original === replacement)
        anchor.configure(id: id, state: state, coordinator: coordinator)
        XCTAssertTrue(window.delegate === confirmation, "An installed wrapper stays")

        window.orderFront(nil)
        state.prompt = "Create a design"
        state.submit()
        window.performClose(nil)
        try await waitUntil { asked == 1 }
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(state.hasRequestInProgress, "Declining keeps the request running")
        XCTAssertEqual(replacement.shouldCloseRequests, 0)

        window.performClose(nil)
        try await waitUntil { !window.isVisible }
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(replacement.shouldCloseRequests, 1)
        XCTAssertFalse(state.hasRequestInProgress)
        XCTAssertEqual(state.messages.map(\.content), ["Create a design", Self.canceledNote])

        anchor.disconnect()
        XCTAssertTrue(window.delegate === replacement)
        await coordinator.prepareToQuit()
    }

    @MainActor
    func testConfirmationsNameTheDesignsWithRequestsInProgress() {
        let one = ProjectRequestStopConfirmation.quitText(naming: ["Bracket"])
        XCTAssertEqual(one.message, "Stop the request in progress and quit?")
        XCTAssertEqual(one.information, "The agent is still working on “Bracket”.")
        let two = ProjectRequestStopConfirmation.quitText(naming: ["Lid", "Bracket"])
        XCTAssertEqual(two.message, "Stop 2 requests in progress and quit?")
        XCTAssertTrue(two.information.hasPrefix("Agents are still working on “Bracket”"))
        XCTAssertTrue(two.information.hasSuffix("“Lid”."))
        let close = ProjectRequestStopConfirmation.closeText(naming: "Bracket")
        XCTAssertEqual(close.message, "Stop the request in progress and close?")
        XCTAssertEqual(close.information, "The agent is still working on “Bracket”.")
        let open = ProjectRequestStopConfirmation.openText(opening: "Lid", stopping: "Bracket")
        XCTAssertEqual(open.message, "Stop the request in progress and open “Lid”?")
        XCTAssertEqual(open.information, "The agent is still working on “Bracket”.")
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw LADError.message("The condition was not met.") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-request-quit-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }
}

/// A design whose agent answers only after a minute, so its request stays in progress.
@MainActor
private struct RequestFixture {
    private static let response = #"{"status":"message","message":"The walls are 2 mm thick.","model":null,"assetIDs":[]}"#
    let codex: FakeCodex
    let autosaves: URL
    let preferences: TestPreferences
    var directory: URL { codex.directory }

    init() throws {
        codex = try FakeCodex(responseJSON: Self.response, delay: 60)
        autosaves = codex.directory.appendingPathComponent("autosaves", isDirectory: true)
        try FileManager.default.createDirectory(at: autosaves, withIntermediateDirectories: false)
        preferences = TestPreferences(codex: codex.executable.path)
    }

    func autosaveStore() -> ProjectAutosaveStore { ProjectAutosaveStore(rootDirectory: autosaves) }

    func state() -> AppState {
        let state = AppState(autosaveStore: autosaveStore(), defaults: preferences.defaults)
        state.newProject()
        state.selectAgentVendor(.codex)
        return state
    }

    func cleanUp() {
        codex.remove()
    }
}

@MainActor
private final class RecordingWindowDelegate: NSObject, NSWindowDelegate {
    var shouldCloseRequests = 0
    var resizes = 0

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        shouldCloseRequests += 1
        return true
    }

    func windowDidResize(_ notification: Notification) { resizes += 1 }
}
