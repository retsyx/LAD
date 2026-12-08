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
        let working = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory))
        working.newProject()
        let finished = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory))
        finished.newProjectWithSubmittedRequest()
        let coordinator = ProjectWindowCoordinator(saveUnsavedProject: { _ in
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
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory))
        state.newProject()
        let coordinator = ProjectWindowCoordinator(saveUnsavedProject: { _ in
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
        _ = NSApplication.shared
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required to close a window.") }
        let state = AppState()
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
