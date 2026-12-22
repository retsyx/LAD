import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import LAD

/// A design's file changed by another Mac while the design is open here. The
/// other Mac is a writer with its own store, or a file changed directly.
@MainActor
final class AppStateNewerFileTests: XCTestCase {
    private static let updated = "Updated with changes made elsewhere"

    func testClosingAnUntouchedDesignWhoseFileIsNewerLeavesNothingUnsaved() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        let newer = try fixture.changeElsewhere { $0.messages.append(ChatMessage(role: "user", content: "Asked elsewhere")) }

        await state.prepareToQuit()

        XCTAssertFalse(state.hasUnsavedChanges, state.saveStatus ?? "")
        XCTAssertNil(state.saveConflict)
        XCTAssertEqual(try fixture.bytes(), newer, "A design with no changes here never writes over the newer file")
        XCTAssertEqual(state.messages.last?.content, "Asked elsewhere")
    }

    func testANewerVersionLoadsByItselfInTheSameWindow() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        let session = state.projectEditingID, first = try XCTUnwrap(state.selectedRevisionID)
        let version = ProjectRevision(model: try await fixture.cachedModel("second"), parts: fixture.parts)
        let newer = try fixture.changeElsewhere {
            $0.messages.append(ChatMessage(role: "user", content: "Asked elsewhere"))
            $0.revisions.append(version)
            $0.selectedRevisionID = version.id
        }

        // Nothing here asks for the file; its change alone brings it in.
        try await fixture.waitUntil("the newer version shows") { state.mesh != nil && state.selectedRevisionID == version.id && !state.isWorking }
        XCTAssertEqual(state.notice, Self.updated)
        XCTAssertEqual(state.projectEditingID, session, "The window's panes stay open")
        XCTAssertEqual(state.revisions.map(\.id), [first, version.id])
        XCTAssertFalse(state.hasUnsavedChanges)
        XCTAssertNil(state.saveStatus)

        // The thumbnail this Mac draws of the newer version is not a change.
        try await Task.sleep(for: .milliseconds(1_200))
        XCTAssertEqual(try fixture.bytes(), newer, "An idle window never writes over the newer file")
        await state.prepareToQuit()
        XCTAssertEqual(try fixture.bytes(), newer)

        state.prompt = "A change made here"
        await state.prepareToQuit()
        XCTAssertFalse(state.hasUnsavedChanges)
        XCTAssertEqual(try ProjectStore.read(from: fixture.url).draftPrompt, "A change made here")
        XCTAssertEqual(try ProjectStore.read(from: fixture.url).messages.last?.content, "Asked elsewhere")
    }

    func testUnsentTextAndViewSettingsStayWithTheNewerVersion() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        state.prompt = "Still typing"
        state.projectionMode = .isometric
        try fixture.changeElsewhere { $0.messages.append(ChatMessage(role: "user", content: "Asked elsewhere")) }

        try await fixture.waitUntil("the change here is saved with the newer version") {
            state.messages.last?.content == "Asked elsewhere" && !state.hasUnsavedChanges
        }
        XCTAssertNil(state.saveConflict)
        XCTAssertEqual(state.prompt, "Still typing")
        XCTAssertEqual(state.projectionMode, .isometric)
        let saved = try ProjectStore.read(from: fixture.url)
        XCTAssertEqual(saved.messages.last?.content, "Asked elsewhere")
        XCTAssertEqual(saved.draftPrompt, "Still typing")
        XCTAssertEqual(saved.projectionMode, .isometric)
    }

    func testAPartlyDeliveredFileIsLoadedOnceItIsComplete() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        let messages = state.messages
        // Deliver the manifest before the file it refers to.
        let staging = fixture.directory.appendingPathComponent("staged", isDirectory: true).appendingPathComponent("Design.lad")
        try FileManager.default.createDirectory(at: staging.deletingLastPathComponent(), withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: fixture.url, to: staging)
        var project = try ProjectStore.read(from: staging)
        project.messages.append(ChatMessage(role: "user", content: "Asked elsewhere"))
        try ProjectStore.write(project, to: staging)
        let added = try Self.files(in: staging).subtracting(Self.files(in: fixture.url))
        XCTAssertFalse(added.isEmpty)
        try Data(contentsOf: staging.appendingPathComponent("project.json"))
            .write(to: fixture.url.appendingPathComponent("project.json"), options: .atomic)
        state.checkForNewerFile()
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(state.messages, messages)
        XCTAssertNil(state.saveConflict)
        XCTAssertNil(state.error)
        XCTAssertFalse(state.hasUnsavedChanges)

        for path in try Self.files(in: staging) where path != "project.json" {
            let target = fixture.url.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contentsOf: staging.appendingPathComponent(path)).write(to: target, options: .atomic)
        }
        try await fixture.waitUntil("the complete file loads") { state.messages.last?.content == "Asked elsewhere" }
        XCTAssertFalse(state.hasUnsavedChanges)
        XCTAssertNil(state.saveConflict)
    }

    func testKeepBothSavesACopyAndOpensTheNewerFile() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        var recents: [URL] = []
        state.onRecentProjectChanged = { url, _ in recents.append(url) }
        try fixture.changeBothSides()
        let newer = try fixture.bytes()
        try await fixture.waitUntil("the design asks which version to keep") { state.saveConflict != nil }
        XCTAssertTrue(state.hasUnsavedChanges)
        XCTAssertEqual(state.messages.last?.content, "Asked here", "Nothing is replaced before the choice")
        state.prompt = "Still typing"

        try await state.resolveSaveConflict(.keepBoth)

        XCTAssertNil(state.saveConflict)
        XCTAssertEqual(state.messages.last?.content, "Asked elsewhere")
        XCTAssertEqual(state.prompt, "Still typing")
        XCTAssertEqual(state.projectURL?.standardizedFileURL, fixture.url.standardizedFileURL)
        XCTAssertEqual(state.notice, "Your version was saved as “Design copy”")
        let copyURL = fixture.directory.appendingPathComponent("Design copy.lad")
        let copy = try ProjectStore.read(from: copyURL)
        XCTAssertEqual(copy.messages.last?.content, "Asked here")
        XCTAssertEqual(copy.draftPrompt, "Still typing")
        XCTAssertEqual(copy.projectName, "Design copy")
        XCTAssertNotEqual(copy.projectID, state.projectDocumentID)
        XCTAssertEqual(recents.map(\.lastPathComponent).suffix(2), ["Design copy.lad", "Design.lad"])
        // Only the unsent text is added to the newer file.
        try await fixture.waitUntil("the unsent text is saved") { !state.hasUnsavedChanges }
        let saved = try ProjectStore.read(from: fixture.url)
        XCTAssertEqual(saved.messages.last?.content, "Asked elsewhere")
        XCTAssertEqual(saved.draftPrompt, "Still typing")
        XCTAssertNotEqual(try fixture.bytes(), newer)

        // A second copy never replaces the first.
        try fixture.changeBothSides()
        try await fixture.waitUntil("the design asks again") { state.saveConflict != nil }
        try await state.resolveSaveConflict(.keepBoth)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("Design copy 2.lad").path))
        XCTAssertEqual(try ProjectStore.read(from: copyURL).messages, copy.messages)
    }

    func testUseNewerVersionGivesUpTheChangesHereWithoutWriting() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        try fixture.changeBothSides()
        let newer = try fixture.bytes()
        try await fixture.waitUntil("the design asks which version to keep") { state.saveConflict != nil }

        try await state.resolveSaveConflict(.useNewer)

        XCTAssertNil(state.saveConflict)
        XCTAssertFalse(state.hasUnsavedChanges)
        XCTAssertEqual(state.messages.last?.content, "Asked elsewhere")
        XCTAssertEqual(try fixture.bytes(), newer)
        XCTAssertEqual(try fixture.designs(), ["Design.lad"])
    }

    func testKeepBothGoesOnInTheCopyWhenTheNewerFileCannotBeRead() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        try fixture.changeBothSides()
        try await fixture.waitUntil("the design asks which version to keep") { state.saveConflict != nil }
        try Data("{".utf8).write(to: fixture.url.appendingPathComponent("project.json"), options: .atomic)
        do {
            try await state.resolveSaveConflict(.useNewer)
            XCTFail("An unreadable version cannot be used")
        } catch {}
        XCTAssertNotNil(state.saveConflict)
        XCTAssertEqual(state.messages.last?.content, "Asked here")

        try await state.resolveSaveConflict(.keepBoth)
        XCTAssertEqual(state.projectURL?.lastPathComponent, "Design copy.lad")
        XCTAssertEqual(state.messages.last?.content, "Asked here")
        XCTAssertFalse(state.hasUnsavedChanges)
        XCTAssertNotNil(state.error)
        state.prompt = "Later"
        await state.prepareToQuit()
        XCTAssertFalse(state.hasUnsavedChanges, state.saveStatus ?? "")
        XCTAssertEqual(try ProjectStore.read(from: fixture.directory.appendingPathComponent("Design copy.lad")).draftPrompt, "Later")
    }

    func testTwoMacsWithTheDesignOpenSettleAfterEachChange() async throws {
        let fixture = try await Fixture(self)
        let here = fixture.state, there = try fixture.openElsewhere()
        try await fixture.waitUntil("both are idle") { !here.hasUnsavedChanges && !there.hasUnsavedChanges && !there.isWorking }
        try await Task.sleep(for: .milliseconds(1_000))

        here.messages.append(ChatMessage(role: "user", content: "Asked here"))
        here.prompt = "One"
        try await fixture.waitUntil("the other Mac follows") { there.messages.last?.content == "Asked here" && there.prompt == "One" }
        there.showGrid.toggle()
        try await fixture.waitUntil("this Mac follows") { here.showGrid == there.showGrid }
        there.prompt = ""
        try await fixture.waitUntil("the draft is gone from both") { here.prompt.isEmpty && !there.hasUnsavedChanges }

        try await Task.sleep(for: .milliseconds(1_000))
        let bytes = try fixture.bytes(), saves = (here.startedSaves, there.startedSaves)
        try await Task.sleep(for: .milliseconds(1_500))
        XCTAssertEqual(try fixture.bytes(), bytes)
        XCTAssertEqual(here.startedSaves, saves.0)
        XCTAssertEqual(there.startedSaves, saves.1)
        XCTAssertNil(here.saveConflict)
        XCTAssertNil(there.saveConflict)
    }

    func testANewerFileWaitsForTheWorkInProgress() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        state.isWorking = true
        try fixture.changeElsewhere { $0.messages.append(ChatMessage(role: "user", content: "Asked elsewhere")) }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNotEqual(state.messages.last?.content, "Asked elsewhere")
        state.isWorking = false
        try await fixture.waitUntil("the newer version shows") { state.messages.last?.content == "Asked elsewhere" }
        XCTAssertFalse(state.hasUnsavedChanges)
    }

    func testARunningRequestFinishesBeforeTheDesignAsksAndTheQueueWaitsForTheChoice() async throws {
        let codex = try FakeCodex(responseJSON: #"{"status":"message","message":"The walls are 2 mm thick.","model":null,"assetIDs":[]}"#, delay: 5)
        let fixture = try await Fixture(self, codex: codex)
        let state = fixture.state
        state.prompt = "Asked here"
        state.submit()
        XCTAssertTrue(state.hasRequestInProgress)
        state.prompt = "Queued here"
        state.submit()
        XCTAssertEqual(state.queuedRequests.count, 1)
        try await fixture.waitUntil("the request is saved") {
            (try? ProjectStore.read(from: fixture.url).messages.last?.content) == "Asked here"
        }

        // View settings changed elsewhere don't hold up the request's saves.
        try fixture.changeElsewhere { $0.showGrid = false }
        state.checkForNewerFile()
        try await fixture.waitUntil("the request's saves go on") {
            (try? ProjectStore.read(from: fixture.url).queuedRequests?.count) == 1 && !state.hasUnsavedChanges
        }
        XCTAssertNil(state.saveConflict)

        try fixture.changeElsewhere { $0.messages.append(ChatMessage(role: "user", content: "Asked elsewhere")) }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(state.hasRequestInProgress)
        XCTAssertNil(state.saveConflict, "The design asks once the request has finished")

        try await fixture.waitUntil("the design asks which version to keep") { state.saveConflict != nil }
        XCTAssertFalse(state.hasRequestInProgress)
        XCTAssertTrue(state.messages.contains { $0.content == "The walls are 2 mm thick." })
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(state.queuedRequests.count, 1, "The next request waits for the choice")
        XCTAssertFalse(state.isWorking)
        try await state.resolveSaveConflict(.overwrite)
        XCTAssertFalse(state.hasUnsavedChanges)
        XCTAssertTrue(try ProjectStore.read(from: fixture.url).messages.contains { $0.content == "The walls are 2 mm thick." })
    }

    func testARequestIsMadeOnTheNewestVersion() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        try fixture.changeElsewhere { $0.messages.append(ChatMessage(role: "user", content: "Asked elsewhere")) }
        state.prompt = "Asked here"
        state.submit() // Before the change to the file could be reported.

        try await fixture.waitUntil("the newer version shows") { state.messages.last?.content == "Asked elsewhere" }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(state.hasRequestInProgress)
        XCTAssertEqual(state.prompt, "Asked here", "The request waits in the composer for the user to see the newer version")

        // Rewriting the same bytes is no newer version, so the request goes out.
        try fixture.bytes().write(to: fixture.url.appendingPathComponent("project.json"), options: .atomic)
        try await fixture.waitUntil("the draft is saved") { !state.hasUnsavedChanges }
        state.submit()
        try await fixture.waitUntil("the request is sent") { state.messages.last?.content == "Asked here" || state.messages.contains { $0.content == "Asked here" } }
        state.cancel()
    }

    func testReopeningAnUntouchedClosedDesignShowsTheNewerFile() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        let coordinator = ProjectWindowCoordinator(saveUnsavedProject: { _ in
            XCTFail("Nothing was changed here")
            return false
        })
        let id = UUID()
        coordinator.register(state, id: id, sourceURL: fixture.url)
        try fixture.changeElsewhere { $0.messages.append(ChatMessage(role: "user", content: "Asked elsewhere")) }
        coordinator.windowClosed(id)
        var requests: [ProjectWindowRequest] = []
        coordinator.openProject(at: fixture.url) { requests.append($0) }
        try await fixture.waitUntil("the design reopens") { !requests.isEmpty }
        let reopened = ProjectWindowSession(state: fixture.newState())
        XCTAssertTrue(coordinator.register(reopened, id: requests[0].id, sourceURL: requests[0].fileURL),
                      "The closed window's state is gone, so the file is read again")
        let quits = await coordinator.prepareToQuit()
        XCTAssertTrue(quits)
    }

    func testQuittingOffersTheSameChoicesAndCancelingKeepsTheDesignOpen() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        var answers: [ProjectSaveConflictPrompt.Choice] = [.cancel, .keepBoth]
        let coordinator = ProjectWindowCoordinator(saveUnsavedProject: {
            await ProjectQuitSave.save($0, chooseAction: { _ in XCTFail("The newer file is the only problem"); return .cancel },
                                       resolveConflict: { _ in answers.removeFirst() })
        })
        coordinator.register(state, id: UUID(), sourceURL: fixture.url)
        state.prompt = "Still typing"
        try fixture.changeBothSides()
        let newer = try fixture.bytes()

        let canceled = await coordinator.prepareToQuit()
        XCTAssertFalse(canceled)
        XCTAssertEqual(try fixture.bytes(), newer)
        XCTAssertEqual(state.messages.last?.content, "Asked here")
        XCTAssertNil(state.unpresentedSaveConflict, "The question was just answered with Cancel")
        XCTAssertNotNil(state.saveConflict)

        let quits = await coordinator.prepareToQuit()
        XCTAssertTrue(quits)
        XCTAssertTrue(answers.isEmpty)
        XCTAssertEqual(try ProjectStore.read(from: fixture.directory.appendingPathComponent("Design copy.lad")).messages.last?.content, "Asked here")
        let saved = try ProjectStore.read(from: fixture.url)
        XCTAssertEqual(saved.messages.last?.content, "Asked elsewhere")
        XCTAssertEqual(saved.draftPrompt, "Still typing", "Unsent text is saved before LAD quits")
    }

    func testCancelingQuitShowsTheNewerVersionFoundWhileSaving() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        let other = fixture.newState()
        other.newProjectWithSubmittedRequest()
        let coordinator = ProjectWindowCoordinator(closeSession: {
            await $0.prepareToQuit()
            if $0 === other { other.prompt = "Unsaved" }
        }, saveUnsavedProject: { _ in false })
        coordinator.register(state, id: UUID(), sourceURL: fixture.url)
        coordinator.register(other, id: UUID(), sourceURL: nil)
        let version = ProjectRevision(model: try await fixture.cachedModel("second"), parts: fixture.parts)
        try fixture.changeElsewhere { $0.revisions.append(version); $0.selectedRevisionID = version.id }

        let quits = await coordinator.prepareToQuit()
        XCTAssertFalse(quits)
        try await fixture.waitUntil("the newer version shows") { !state.isWorking && state.mesh != nil && state.selectedRevisionID == version.id }
        XCTAssertFalse(state.hasUnsavedChanges)
    }

    func testAnotherDesignInTheFilesPlaceAsksAndCanReplaceTheOneShown() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        let identity = UUID()
        var other = try ProjectStore.read(from: fixture.url, caching: false)
        other.projectID = identity; other.messages = [ChatMessage(role: "user", content: "Another design")]
        let elsewhere = fixture.url.deletingLastPathComponent().appendingPathComponent(".other")
        try ProjectStore.write(other, to: elsewhere, thumbnail: other.thumbnailData)
        _ = try FileManager.default.replaceItemAt(fixture.url, withItemAt: elsewhere)
        try await fixture.waitUntil("the design asks which version to keep") { state.saveConflict != nil }
        XCTAssertEqual(state.messages.last?.content, "Make a bracket")
        try await state.resolveSaveConflict(.useNewer)
        XCTAssertEqual(state.projectDocumentID, identity)
        XCTAssertEqual(state.messages.last?.content, "Another design")
        state.prompt = "Later"
        await state.prepareToQuit()
        XCTAssertFalse(state.hasUnsavedChanges, state.saveStatus ?? "")
        XCTAssertEqual(try ProjectStore.read(from: fixture.url).projectID, identity)
        XCTAssertEqual(try fixture.designs(), ["Design.lad"])
    }

    func testAnUntouchedDesignWhoseFileIsGoneStillOffersToSave() async throws {
        let fixture = try await Fixture(self)
        try FileManager.default.removeItem(at: fixture.url)
        await fixture.state.prepareToQuit()
        XCTAssertTrue(fixture.state.hasUnsavedChanges, "The window holds the only copy")
        XCTAssertNil(fixture.state.saveConflict)
    }

    func testTheWindowKeepsItsCameraAndSaysWhatHappened() async throws {
        TestScreen.hold()
        let fixture = try await Fixture(self)
        let state = fixture.state
        let window = try fixture.showWindow()
        try await fixture.waitUntil("the viewport shows the design") { state.viewportView?.requestViewport() != nil }
        state.viewportCommand = ViewportCommand(.front)
        try await fixture.waitUntil("the camera turns to the front") { abs((state.viewportView?.userCameraRig.elevation ?? 1)) < 0.001 }
        let camera = try XCTUnwrap(state.viewportView?.userCameraRig)
        XCTAssertFalse(try fixture.statusBarShowsText(window), "Nothing is said while nothing happens")

        let version = ProjectRevision(model: try await fixture.cachedModel("second"), parts: fixture.parts)
        try fixture.changeElsewhere { $0.revisions.append(version); $0.selectedRevisionID = version.id }
        try await fixture.waitUntil("the newer version shows") { state.mesh != nil && state.selectedRevisionID == version.id && !state.isWorking }
        try await fixture.waitUntil("the viewport shows it") { state.viewportView?.requestViewport() != nil }
        try await Task.sleep(for: .milliseconds(400))
        let kept = try XCTUnwrap(state.viewportView?.userCameraRig)
        XCTAssertEqual(kept.yaw, camera.yaw, accuracy: 0.001)
        XCTAssertEqual(kept.elevation, camera.elevation, accuracy: 0.001)
        XCTAssertEqual(kept.distance, camera.distance, accuracy: 0.001)
        XCTAssertTrue(try fixture.statusBarShowsText(window))
        XCTAssertNil(window.attachedSheet)
    }

    func testTheWindowAsksWithKeepBothAsTheDefault() async throws {
        TestScreen.hold()
        let fixture = try await Fixture(self)
        let state = fixture.state
        let window = try fixture.showWindow()
        try fixture.changeBothSides()
        try await fixture.waitUntil("the window asks") { window.attachedSheet != nil }
        let sheet = try XCTUnwrap(window.attachedSheet)
        let buttons = Fixture.descendants(try XCTUnwrap(sheet.contentView)).compactMap { $0 as? NSButton }.filter { !$0.title.isEmpty }
        XCTAssertEqual(Set(buttons.map(\.title)), ["Keep Both", "Use Newer Version", "Overwrite", "Cancel"])
        XCTAssertEqual(sheet.defaultButtonCell?.title, "Keep Both")
        XCTAssertEqual(buttons.first { $0.keyEquivalent == "\u{1b}" }?.title, "Cancel")
        try XCTUnwrap(buttons.first { $0.title == "Keep Both" }).performClick(nil)
        try await fixture.waitUntil("both are kept") { state.saveConflict == nil && state.messages.last?.content == "Asked elsewhere" }
        XCTAssertEqual(try fixture.designs(), ["Design copy.lad", "Design.lad"])
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(window.attachedSheet, "One conflict is asked about once")

        // Cancel leaves the question to the save status.
        try fixture.changeBothSides()
        try await fixture.waitUntil("the window asks again") { window.attachedSheet != nil }
        let cancel = Fixture.descendants(try XCTUnwrap(window.attachedSheet?.contentView)).compactMap { $0 as? NSButton }.first { $0.title == "Cancel" }
        try XCTUnwrap(cancel).performClick(nil)
        try await fixture.waitUntil("the sheet closes") { window.attachedSheet == nil }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(window.attachedSheet)
        XCTAssertNotNil(state.saveConflict)
        state.retrySaveConflict(in: window)
        try await fixture.waitUntil("the status asks again") { window.attachedSheet != nil }
        let newer = Fixture.descendants(try XCTUnwrap(window.attachedSheet?.contentView)).compactMap { $0 as? NSButton }.first { $0.title == "Use Newer Version" }
        try XCTUnwrap(newer).performClick(nil)
        try await fixture.waitUntil("the newer version shows") { state.saveConflict == nil }
        XCTAssertEqual(state.messages.last?.content, "Asked elsewhere")
    }

    func testReadingTheSameFileAgainIsTheSameConflict() {
        let url = URL(fileURLWithPath: "/tmp/Design.lad")
        let conflict = ProjectSaveConflict(file: ProjectFileOrigin(url: url, data: Data("newer".utf8)))
        XCTAssertEqual(conflict, ProjectSaveConflict(file: ProjectFileOrigin(url: url, data: Data("newer".utf8))))
        XCTAssertNotEqual(conflict, ProjectSaveConflict(file: ProjectFileOrigin(url: url, data: Data("newest".utf8))))
    }

    func testTheMonitorReportsChangesMadeWithoutFileCoordination() async throws {
        let fixture = try await Fixture(self)
        let changed = expectation(description: "Reported")
        changed.assertForOverFulfill = false
        let monitor = ProjectFileMonitor(url: fixture.url) { changed.fulfill() }
        try await Task.sleep(for: .milliseconds(200))
        try fixture.changeElsewhere { $0.showGrid = false }
        await fulfillment(of: [changed], timeout: 5)
        withExtendedLifetime(monitor) {}
    }

    private static func files(in folder: URL) throws -> Set<String> {
        Set(try FileManager.default.subpathsOfDirectory(atPath: folder.path).filter {
            var isFolder: ObjCBool = false
            return FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path, isDirectory: &isFolder) && !isFolder.boolValue
        })
    }

    /// A saved, displayed design with one version, open in one window.
    @MainActor
    private final class Fixture {
        let directory: URL
        let url: URL
        let state: AppState
        let parts = [PartNode(id: "body", name: "Body", solidIndices: [0])]
        private let cache: CADGeometryCache
        private let preferences: TestPreferences
        private var states: [AppState] = []
        private var window: NSWindow?
        /// Requests start only with a real runtime.
        private let python: String?

        init(_ test: XCTestCase, codex: FakeCodex? = nil) async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-newer-file-\(UUID())", isDirectory: true)
            directory = root.appendingPathComponent("designs", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            cache = CADGeometryCache(directory: root.appendingPathComponent("geometry", isDirectory: true))
            let preferences = TestPreferences(codex: codex?.executable.path ?? root.appendingPathComponent("missing-codex").path)
            self.preferences = preferences
            python = codex == nil ? "/nonexistent/python" : nil
            url = directory.appendingPathComponent("Design.lad")
            state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), python: python,
                             thumbnailRenderer: { _, _ in Self.thumbnail }, geometryCache: cache, defaults: preferences.defaults)
            let revision = ProjectRevision(model: try await cachedModel("first"), parts: parts)
            let project = LADProject(messages: [ChatMessage(role: "user", content: "Make a bracket")], revisions: [revision],
                                     selectedRevisionID: revision.id, projectID: UUID(),
                                     codexSettings: CodexProjectSettings(vendor: .codex, model: "model", reasoningEffort: "high"))
            try ProjectStore.write(project, to: url)
            state.loadProject(try ProjectAutosaveStore.readProject(from: url), from: url)
            states.append(state)
            try await waitUntil("the design is open") { !self.state.isWorking && self.state.mesh != nil }
            // Its first thumbnail is saved too.
            try await waitUntil("the design is saved") {
                !self.state.hasUnsavedChanges && (try? ProjectStore.read(from: self.url, caching: false))?.thumbnailData != nil
            }
            test.addTeardownBlock { @MainActor [self] in
                if let window {
                    if let sheet = window.attachedSheet { window.endSheet(sheet) }
                    window.orderOut(nil); window.contentView = nil; window.close()
                }
                for state in states { state.cancel(); state.newProject() }
                preferences.remove()
                codex?.remove()
                try? FileManager.default.removeItem(at: root)
            }
        }

        func newState() -> AppState {
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), python: python,
                                 thumbnailRenderer: { _, _ in Self.thumbnail }, geometryCache: cache, defaults: preferences.defaults)
            states.append(state)
            return state
        }

        func openElsewhere() throws -> AppState {
            let state = newState()
            state.loadProject(try ProjectAutosaveStore.readProject(from: url), from: url)
            return state
        }

        /// A version whose geometry displays from the cache, without an engine.
        func cachedModel(_ script: String) async throws -> ModelSpec {
            let model = ModelSpec(title: "Design", summary: "Fixture.", units: "mm", script: script)
            let artifacts = try EngineBuildArtifacts.create(in: FileManager.default.temporaryDirectory, token: UUID(), containsSTEP: false)
            let brep = artifacts.folder.appendingPathComponent("model.brep")
            try Data("DBRep_DrawableShape\n\nCASCADE Topology V3\n".utf8).write(to: brep)
            let preview = PreviewMesh(vertices: [[0, 0, 0], [1, 0, 0], [0, 1, 0]], triangles: [[0, 1, 2]], edges: [[0, 0, 0, 1, 0, 0]],
                                      bounds: [0, 0, 0, 1, 1, 0], volume: 1, area: 0.5, solids: 1, faces: 1, buildSeconds: 0, threads: 1,
                                      stepPath: artifacts.folder.appendingPathComponent("model.step").path, triangleSolids: [0], edgeSolids: [0],
                                      parts: parts, brepPath: brep.path, normals: [[0, 0, 1], [0, 0, 1], [0, 0, 1]],
                                      validatedHash: String(repeating: "a", count: 64), buildArtifacts: artifacts)
            await cache.store(preview, for: model, python: state.python).value
            return model
        }

        /// Changes the file directly, as iCloud does, and returns its manifest.
        @discardableResult
        func changeElsewhere(_ change: (inout LADProject) throws -> Void) throws -> Data {
            var project = try ProjectStore.read(from: url, caching: false)
            try change(&project)
            try ProjectStore.write(project, to: url, thumbnail: project.thumbnailData)
            return try bytes()
        }

        func changeBothSides() throws {
            state.messages.append(ChatMessage(role: "user", content: "Asked here"))
            try changeElsewhere { $0.messages.append(ChatMessage(role: "user", content: "Asked elsewhere")) }
        }

        /// The design's window as it ships.
        func showWindow() throws -> NSWindow {
            guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required to show the design.") }
            _ = NSApplication.shared
            let host = NSHostingView(rootView: WorkspaceView(state: state))
            host.sizingOptions = []
            host.appearance = NSAppearance(named: .darkAqua)
            let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1280, height: 800),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            self.window = window
            return window
        }

        /// Whether the strip along the window's bottom draws anything but one color.
        func statusBarShowsText(_ window: NSWindow) throws -> Bool {
            let host = try XCTUnwrap(window.contentView)
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsHigh) / host.bounds.height
            // The bar crosses the whole width in one color, its text over it on the left.
            let row = bitmap.pixelsHigh - Int(3 * scale)
            guard let bar = bitmap.colorAt(x: Int(8 * scale), y: row), bar == bitmap.colorAt(x: bitmap.pixelsWide / 2, y: row),
                  bar == bitmap.colorAt(x: bitmap.pixelsWide - Int(8 * scale), y: row) else { return false }
            for y in bitmap.pixelsHigh - Int(20 * scale) ..< bitmap.pixelsHigh - Int(8 * scale) {
                for x in Int(34 * scale) ..< Int(150 * scale) {
                    if let color = bitmap.colorAt(x: x, y: y), color.redComponent > bar.redComponent + 0.2 { return true }
                }
            }
            return false
        }

        static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

        func bytes() throws -> Data { try ProjectStore.readArchive(from: url) }

        func designs() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".lad") }.sorted()
        }

        func waitUntil(_ description: String, timeout: Duration = .seconds(15), file: StaticString = #filePath, line: UInt = #line,
                       _ condition: () throws -> Bool) async throws {
            let deadline = ContinuousClock.now + timeout
            while try !condition() {
                guard ContinuousClock.now < deadline else {
                    XCTFail("Timed out waiting until \(description). Status: \(state.saveStatus ?? "none"), error: \(state.error ?? "none")", file: file, line: line)
                    throw CancellationError()
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        private static let thumbnail: Data = {
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
                                          hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            return bitmap.representation(using: .png, properties: [:])!
        }()
    }
}
