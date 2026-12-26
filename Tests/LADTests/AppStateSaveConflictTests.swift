import AppKit
import Foundation
import XCTest
@testable import LAD

final class AppStateSaveConflictTests: XCTestCase {
    @MainActor
    func testEditsDuringConflictResolutionAreSavedAfterTheChosenSnapshot() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        state.newProjectWithSubmittedRequest()
        await state.prepareToQuit()
        let url = try XCTUnwrap(state.projectURL)
        var remote = try ProjectStore.read(from: url)
        remote.messages.append(ChatMessage(role: "user", content: "Remote edit"))
        try ProjectStore.write(remote, to: url)
        state.messages.append(ChatMessage(role: "user", content: "Local edit"))
        await state.prepareToQuit()
        XCTAssertNotNil(state.saveConflict)

        let held = expectation(description: "External coordinator holds the file")
        let release = DispatchSemaphore(value: 0)
        let holding = Task.detached {
            let coordinator = NSFileCoordinator(filePresenter: nil)
            var failure: NSError?
            coordinator.coordinate(writingItemAt: url, options: [], error: &failure) { _ in
                held.fulfill()
                _ = release.wait(timeout: .now() + 5)
            }
        }
        defer { release.signal() }
        await fulfillment(of: [held], timeout: 2)
        let savesBeforeResolution = state.startedSaves
        let resolving = Task { try await state.resolveSaveConflict(.overwrite) }
        // Resolution starts its save once it has captured its snapshot.
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while state.startedSaves == savesBeforeResolution, ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertGreaterThan(state.startedSaves, savesBeforeResolution, "Resolution captured its snapshot")
        state.showGrid = false // A direct autosave request while the writer is waiting.
        release.signal()
        try await resolving.value
        await holding.value
        for _ in 0..<100 {
            if !state.hasUnsavedChanges, try ProjectStore.read(from: url).showGrid == false { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(try ProjectStore.read(from: url).showGrid, false)
        XCTAssertFalse(state.hasUnsavedChanges)
        XCTAssertNil(state.saveConflict)
    }

    @MainActor
    func testSharedViewsAndLaterLayoutUpdatesDoNotRepeatACanceledConflictPrompt() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        state.newProjectWithSubmittedRequest()
        await state.prepareToQuit()
        let url = try XCTUnwrap(state.projectURL)
        var remote = try ProjectStore.read(from: url)
        remote.messages.append(ChatMessage(role: "user", content: "Remote edit"))
        try ProjectStore.write(remote, to: url)
        state.messages.append(ChatMessage(role: "user", content: "Local edit"))
        await state.prepareToQuit()
        XCTAssertNotNil(state.saveConflict)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var prompts = 0
        let choose: @MainActor (ProjectSaveConflict, NSWindow) async -> ProjectSaveConflictPrompt.Choice = { _, _ in
            prompts += 1
            return .cancel
        }
        state.presentSaveConflict(in: window, choose: choose)
        state.presentSaveConflict(in: window, choose: choose)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(prompts, 1)
        state.prompt = "Typing must not reopen the canceled dialog"
        state.presentSaveConflict(in: window, choose: choose)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(prompts, 1)
        XCTAssertTrue(state.hasUnsavedChanges)
        XCTAssertNotNil(state.saveConflict)
    }

    @MainActor
    func testCancelKeepsBothVersionsAndOverwriteUsesTheLatestLocalDraft() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        state.newProjectWithSubmittedRequest()
        await state.prepareToQuit()
        let url = try XCTUnwrap(state.projectURL)
        var remote = try ProjectStore.read(from: url)
        remote.messages.append(ChatMessage(role: "user", content: "Remote edit"))
        try ProjectStore.write(remote, to: url)
        let remoteBytes = try ProjectStore.readArchive(from: url)
        state.messages.append(ChatMessage(role: "user", content: "Local edit"))
        state.prompt = "Local draft"
        await state.prepareToQuit()
        XCTAssertNotNil(state.saveConflict)
        XCTAssertTrue(state.hasUnsavedChanges)
        try await state.resolveSaveConflict(.cancel)
        XCTAssertEqual(try ProjectStore.readArchive(from: url), remoteBytes)
        XCTAssertEqual(state.prompt, "Local draft")
        XCTAssertTrue(state.hasUnsavedChanges)

        state.prompt = "Local draft edited while the conflict is pending"
        try await state.resolveSaveConflict(.overwrite)
        XCTAssertNil(state.saveConflict)
        XCTAssertFalse(state.hasUnsavedChanges)
        XCTAssertNil(state.saveStatus)
        XCTAssertEqual(try ProjectStore.read(from: url).draftPrompt, state.prompt)
        state.prompt = "Later ordinary autosave"
        await state.prepareToQuit()
        XCTAssertNil(state.saveConflict)
        XCTAssertFalse(state.hasUnsavedChanges)
        XCTAssertEqual(try ProjectStore.read(from: url).draftPrompt, state.prompt)
    }

    @MainActor
    func testOverwriteRequiresASecondDecisionWhenTheFileChangesAgain() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        state.newProjectWithSubmittedRequest()
        await state.prepareToQuit()
        let url = try XCTUnwrap(state.projectURL)
        var remote = try ProjectStore.read(from: url)
        remote.messages.append(ChatMessage(role: "user", content: "First remote edit"))
        try ProjectStore.write(remote, to: url)
        state.messages.append(ChatMessage(role: "user", content: "Local edit"))
        await state.prepareToQuit()
        let first = try XCTUnwrap(state.saveConflict)
        remote.messages.append(ChatMessage(role: "user", content: "Second remote edit while the dialog is open"))
        try ProjectStore.write(remote, to: url)
        let secondBytes = try ProjectStore.readArchive(from: url)
        do {
            try await state.resolveSaveConflict(.overwrite)
            XCTFail("An overwrite decision must apply only to the observed file")
        } catch is ProjectSaveConflict {}
        XCTAssertNotEqual(state.saveConflict?.file.sha256, first.file.sha256)
        XCTAssertEqual(try ProjectStore.readArchive(from: url), secondBytes)
        XCTAssertTrue(state.hasUnsavedChanges)
        state.newProject()
        XCTAssertNil(state.saveConflict)
    }

    @MainActor
    func testOverwriteThatCannotRenameTheFileSettlesTheConflict() async throws {
        guard getuid() != 0 else { throw XCTSkip("Filesystem permission failures need an unprivileged test process.") }
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        state.newProjectWithSubmittedRequest()
        await state.prepareToQuit()
        let url = try XCTUnwrap(state.projectURL)
        var remote = try ProjectStore.read(from: url)
        remote.messages.append(ChatMessage(role: "user", content: "Remote edit"))
        try ProjectStore.write(remote, to: url)
        state.messages.append(ChatMessage(role: "user", content: "Local edit"))
        try state.renameProject(to: "Renamed")
        await state.prepareToQuit()
        XCTAssertNotNil(state.saveConflict)

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: fixture.directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.directory.path) }
        do {
            try await state.resolveSaveConflict(.overwrite)
            XCTFail("The folder can't change")
        } catch is ProjectRenameFailure {}
        XCTAssertEqual(try ProjectStore.read(from: url).messages, state.messages, "The file has this window's version")
        XCTAssertNil(state.saveConflict, "Nothing is left to choose")
        XCTAssertTrue(state.hasUnsavedChanges)
        XCTAssertEqual(state.saveStatus?.hasPrefix("Not saved: The design’s file could not be renamed."), true, state.saveStatus ?? "")

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.directory.path)
        await state.prepareToQuit()
        XCTAssertNil(state.saveConflict)
        XCTAssertFalse(state.hasUnsavedChanges, state.saveStatus ?? "")
        XCTAssertEqual(state.projectURL?.lastPathComponent, "Renamed.lad")
    }

    @MainActor
    private struct Fixture {
        let directory: URL
        let state: AppState
        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-save-conflict-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), defaults: TestPreferences().defaults)
        }
        func cleanUp() {
            state.cancel()
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
