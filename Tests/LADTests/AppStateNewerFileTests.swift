import AppKit
import CryptoKit
import Foundation
import os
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

    func testAChangeMadeInTheMiddleOfASaveHereShows() async throws {
        for step in [ProjectAutosaveStore.SaveStep.checked, .published] {
            let changes = OSAllocatedUnfairLock(initialState: false)
            let fixture = try await Fixture(self, didReach: { reached, url in
                guard reached == step, changes.withLock({ now in defer { now = false }; return now }) else { return }
                do {
                    var project = try ProjectStore.read(from: url, caching: false)
                    project.messages.append(ChatMessage(role: "user", content: "Asked elsewhere"))
                    try ProjectStore.write(project, to: url, thumbnail: project.thumbnailData)
                } catch { XCTFail("\(error)") }
            })
            let state = fixture.state
            changes.withLock { $0 = true }
            state.prompt = "Typed here"
            try await fixture.waitUntil("the change shows, and the text typed here is saved with it") {
                state.messages.last?.content == "Asked elsewhere" && !state.hasUnsavedChanges
            }
            XCTAssertNil(state.saveConflict)
            XCTAssertEqual(state.prompt, "Typed here")
            let saved = try ProjectStore.read(from: fixture.url)
            XCTAssertEqual(saved.messages.last?.content, "Asked elsewhere", "\(step)")
            XCTAssertEqual(saved.draftPrompt, "Typed here", "\(step)")
        }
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

    func testGoingOnInACopyWithAccentsInItsNameSavesThere() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        let named = try await fixture.rename(to: "Gehäuse")
        state.messages.append(ChatMessage(role: "user", content: "Asked here"))
        try Data("{".utf8).write(to: named.appendingPathComponent("project.json"), options: .atomic)
        state.newerFileArrivalLimit = .zero
        state.showGrid.toggle()
        try await fixture.waitUntil("the design asks which version to keep") { state.saveConflict != nil }
        try await state.resolveSaveConflict(.keepBoth)
        XCTAssertEqual(state.projectName, "Gehäuse copy")
        state.prompt = "Later"
        await state.prepareToQuit()
        XCTAssertFalse(state.hasUnsavedChanges, state.saveStatus ?? "")
        XCTAssertEqual(try ProjectStore.read(from: fixture.directory.appendingPathComponent("Gehäuse copy.lad")).draftPrompt, "Later")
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

    func testARequestWaitsWhileANewerVersionIsOnItsWayToTheWindow() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        // Nothing here gives up the main actor before the request is made, so
        // the window can't have heard of the version that was read.
        try fixture.changeElsewhere { $0.messages.append(ChatMessage(role: "user", content: "Asked elsewhere")) }
        XCTAssertTrue(fixture.readsNewerFile())
        state.prompt = "Asked here"
        state.submit()
        XCTAssertFalse(state.hasRequestInProgress)
        try await fixture.waitUntil("the newer version shows") { state.messages.last?.content == "Asked elsewhere" }
        XCTAssertEqual(state.prompt, "Asked here")
        XCTAssertNil(state.saveConflict)
    }

    func testARequestWaitsForALookAtTheFileSinceItChanged() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        // This look finds the file as it was, and the window hears of that
        // only after the request is made.
        state.checkForNewerFile()
        await Task.yield()
        XCTAssertFalse(fixture.readsNewerFile())
        try fixture.changeElsewhere { $0.messages.append(ChatMessage(role: "user", content: "Asked elsewhere")) }
        state.prompt = "Asked here"
        state.submit()
        XCTAssertFalse(state.hasRequestInProgress)
        try await fixture.waitUntil("the newer version shows") { state.messages.last?.content == "Asked elsewhere" }
        XCTAssertEqual(state.prompt, "Asked here")
        XCTAssertNil(state.saveConflict)
    }

    func testReopeningAnUntouchedClosedDesignShowsTheNewerFile() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        let coordinator = ProjectWindowCoordinator(defaults: TestPreferences().defaults, saveUnsavedProject: { _ in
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
        let coordinator = ProjectWindowCoordinator(defaults: TestPreferences().defaults, saveUnsavedProject: {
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
        // Another design can't be saved, and its question is answered with Cancel.
        let other = fixture.newState(savingIn: fixture.directory.appendingPathComponent("missing/folder", isDirectory: true))
        other.newProjectWithSubmittedRequest()
        let coordinator = ProjectWindowCoordinator(defaults: TestPreferences().defaults, saveUnsavedProject: { _ in false })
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
        try fixture.replaceWithAnotherDesign(identity)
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

    // MARK: - Work on both Macs at once

    func testTextTypedElsewhereSurvivesARequestRunningHere() async throws {
        let codex = try FakeCodex(responseJSON: Self.reply, delay: 6)
        let fixture = try await Fixture(self, codex: codex)
        let here = fixture.state, there = try fixture.openElsewhere()
        try await fixture.waitUntil("both are idle") { !here.hasUnsavedChanges && !there.hasUnsavedChanges && !there.isWorking }
        here.prompt = "Asked here"
        here.submit()
        XCTAssertTrue(here.hasRequestInProgress)
        try await fixture.waitUntil("the request shows elsewhere") { there.messages.contains { $0.content == "Asked here" } && there.prompt.isEmpty }
        there.prompt = "Typed elsewhere"
        there.showGrid = false
        try await fixture.waitUntil("the text shows here") { here.prompt == "Typed elsewhere" && !here.showGrid }
        XCTAssertTrue(here.hasRequestInProgress)
        try await fixture.waitUntil("the request ends") { !here.hasRequestInProgress && !here.hasUnsavedChanges }
        try await fixture.waitUntil("its reply shows elsewhere") { there.messages.last?.content == "Done." }
        XCTAssertEqual(there.prompt, "Typed elsewhere")
        XCTAssertFalse(there.showGrid)
        let saved = try ProjectStore.read(from: fixture.url, caching: false)
        XCTAssertEqual(saved.draftPrompt, "Typed elsewhere")
        XCTAssertEqual(saved.taskAudits?.map(\.status), ["completed"])
        XCTAssertNil(here.saveConflict); XCTAssertNil(there.saveConflict)
    }

    func testJointsMovedElsewhereMoveHereAndLeaveARunningRequestAlone() async throws {
        let codex = try FakeCodex(responseJSON: Self.reply, delay: 6)
        let fixture = try await Fixture(self, codex: codex, moving: true)
        let here = fixture.state, there = try fixture.openElsewhere()
        func angle(_ state: AppState) -> Double? { state.assemblyPose?.positions["hinge"].map { ($0 * 1_000).rounded() / 1_000 } }
        try await fixture.waitUntil("both are idle") {
            !here.hasUnsavedChanges && !there.hasUnsavedChanges && !there.isWorking && angle(here) == 0 && angle(there) == 0
        }
        there.setJointPosition("hinge", to: 40)
        try await fixture.waitUntil("the arm moves here") { angle(here) == 40 && !here.hasUnsavedChanges }
        here.prompt = "Asked here"
        here.submit()
        XCTAssertTrue(here.hasRequestInProgress)
        try await fixture.waitUntil("the request shows elsewhere") { there.messages.contains { $0.content == "Asked here" } && !there.isSolvingAssembly }
        there.setJointPosition("hinge", to: -75)
        try await fixture.waitUntil("the arm moves here during the request") { angle(here) == -75 }
        XCTAssertTrue(here.hasRequestInProgress)
        try await fixture.waitUntil("the reply shows on both") {
            [here, there].allSatisfy { $0.messages.last?.content == "Done." && !$0.hasUnsavedChanges && !$0.hasRequestInProgress }
        }
        XCTAssertEqual(angle(here), -75); XCTAssertEqual(angle(there), -75)
        XCTAssertEqual(try ProjectStore.read(from: fixture.url, caching: false).revisions.last?.jointPositions?["hinge"] ?? 0, -75, accuracy: 1e-6)
        XCTAssertNil(here.saveConflict); XCTAssertNil(there.saveConflict)
        let saves = here.startedSaves + there.startedSaves
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(here.startedSaves + there.startedSaves, saves)
    }

    func testAnExternalAgentsWorkGoesOnThroughViewChangesElsewhere() async throws {
        let fixture = try await Fixture(self)
        let here = fixture.state, there = try fixture.openElsewhere()
        try await fixture.waitUntil("both are idle") { !here.hasUnsavedChanges && !there.hasUnsavedChanges && !there.isWorking }
        let id = UUID()
        try here.beginExternalAgentAudit(id: id, client: ProjectExternalAgentIdentity(clientID: UUID().uuidString, name: "Agent"), request: "Make it taller")
        try await fixture.waitUntil("the task shows elsewhere") { there.taskAudits.contains { $0.id == id } && !here.hasUnsavedChanges }
        let token = here.agentStateToken
        there.showGrid.toggle()
        try await fixture.waitUntil("the view change shows here") { here.showGrid == there.showGrid && !here.hasUnsavedChanges }
        XCTAssertEqual(here.agentStateToken, token)
        XCTAssertTrue(here.projectActivity.isRunningExternal(id: id))
        here.finishExternalAgentAudit(id: id, status: "completed")
        try await fixture.waitUntil("its end shows elsewhere") { there.taskAudits.first { $0.id == id }?.status == "completed" }
    }

    func testExternalAgentsOnBothMacsDoNotMakeThemSaveInTurns() async throws {
        let fixture = try await Fixture(self)
        let here = fixture.state, there = try fixture.openElsewhere()
        try await fixture.waitUntil("both are idle") { !here.hasUnsavedChanges && !there.hasUnsavedChanges && !there.isWorking }
        let client = ProjectExternalAgentIdentity(clientID: UUID().uuidString, name: "Agent"), first = UUID(), second = UUID()
        try here.beginExternalAgentAudit(id: first, client: client, request: "One")
        try await fixture.waitUntil("the first task shows elsewhere") { there.taskAudits.contains { $0.id == first } }
        try there.beginExternalAgentAudit(id: second, client: client, request: "Two")
        try await fixture.waitUntil("the second task shows here") { here.taskAudits.contains { $0.id == second } }
        try await Task.sleep(for: .seconds(1))
        let saves = here.startedSaves + there.startedSaves
        try await Task.sleep(for: .seconds(2))
        XCTAssertLessThanOrEqual(here.startedSaves + there.startedSaves - saves, 1)
        XCTAssertTrue(here.projectActivity.isRunningExternal(id: first)); XCTAssertTrue(there.projectActivity.isRunningExternal(id: second))
        here.finishExternalAgentAudit(id: first, status: "completed"); there.finishExternalAgentAudit(id: second, status: "completed")
        try await fixture.waitUntil("both ends show on both") {
            [here, there].allSatisfy { state in state.taskAudits.map(\.status) == ["completed", "completed"] && !state.hasUnsavedChanges }
        }
    }

    func testLookingAtAnOlderVersionGoesOnWhileMessagesArrive() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        let first = try XCTUnwrap(state.selectedRevisionID)
        let version = ProjectRevision(model: try await fixture.cachedModel("second"), parts: fixture.parts)
        try fixture.changeElsewhere { $0.revisions.append(version); $0.selectedRevisionID = version.id }
        try await fixture.waitUntil("the new version shows") { state.selectedRevisionID == version.id && !state.isWorking }
        state.selectRevision(first)
        try await fixture.waitUntil("the older one shows") { state.selectedRevisionID == first && !state.isWorking && !state.hasUnsavedChanges }
        try fixture.changeElsewhere { $0.selectedRevisionID = version.id; $0.messages.append(ChatMessage(role: "user", content: "Asked elsewhere")) }
        try await fixture.waitUntil("the message arrives") { state.messages.last?.content == "Asked elsewhere" }
        XCTAssertEqual(state.selectedRevisionID, first)
        XCTAssertFalse(state.hasUnsavedChanges)
    }

    func testBothSidesAttachmentsAreKeptOrAskedAbout() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        func files(_ prefix: String, _ count: Int) -> [SourceAttachment] {
            (0..<count).map { SourceAttachment(name: "\(prefix)\($0).py", path: "/tmp/\(prefix)\($0).py", content: "x = \($0)", sha256: SHA256.hexDigest(Data("x = \($0)".utf8))) }
        }
        state.pendingAttachments = files("here", 2)
        try fixture.changeElsewhere { $0.draftAttachments = files("there", 2) }
        try await fixture.waitUntil("all are kept") { state.pendingAttachments.count == 4 && !state.hasUnsavedChanges }
        state.pendingAttachments = files("again", 3)
        try fixture.changeElsewhere { $0.draftAttachments = files("more", 3) }
        try await fixture.waitUntil("too many for one request ask") { state.saveConflict != nil }
        try await state.resolveSaveConflict(.keepBoth)
        XCTAssertEqual(state.pendingAttachments.map(\.name), ["more0.py", "more1.py", "more2.py"])
        let copy = try ProjectStore.read(from: fixture.directory.appendingPathComponent("Design copy.lad"), caching: false)
        XCTAssertEqual(copy.draftAttachments?.map(\.name), ["again0.py", "again1.py", "again2.py"])
        XCTAssertFalse(state.hasUnsavedChanges, state.saveStatus ?? "")
    }

    func testAFolderCollapsedHereAndRemovedElsewhereLeavesTheDesignSavable() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        state.createPartFolder(named: "Group")
        let folder = try XCTUnwrap(state.partTree.first { $0.isGroup }?.id)
        try await fixture.waitUntil("the folder is saved") { !state.hasUnsavedChanges }
        try fixture.changeElsewhere { try $0.revisions[0].partLayout?.ungroup(folder) }
        state.setPartFolderExpanded(folder, isExpanded: false)
        try await fixture.waitUntil("the folder is gone") { !state.partTree.contains { $0.isGroup } && !state.hasUnsavedChanges }
        XCTAssertNil(state.saveStatus)
    }

    // MARK: - Requests and the newest version

    func testARequestMadeWhileAChoiceIsCarriedOutStaysInTheComposer() async throws {
        for choice in [ProjectSaveConflictPrompt.Choice.useNewer, .keepBoth, .overwrite] {
            let codex = try FakeCodex(responseJSON: Self.reply, delay: 1)
            let fixture = try await Fixture(self, codex: codex)
            let state = fixture.state
            state.prompt = "The next request"
            try fixture.changeBothSides()
            try await fixture.waitUntil("the design asks") { state.saveConflict != nil }
            let resolving = Task { try await state.resolveSaveConflict(choice) }
            await Task.yield()
            state.submit()
            XCTAssertFalse(state.hasRequestInProgress)
            try await resolving.value
            if choice == .overwrite {
                try await fixture.waitUntil("the request is answered") { state.messages.last?.content == "Done." && !state.hasRequestInProgress }
                XCTAssertTrue(state.messages.contains { $0.content == "The next request" })
            } else {
                try await Task.sleep(for: .milliseconds(300))
                XCTAssertFalse(state.hasRequestInProgress)
                XCTAssertEqual(state.prompt, "The next request")
                XCTAssertEqual(state.messages.last?.content, "Asked elsewhere")
            }
        }
    }

    func testARequestSentWithTheColorEditorOpenWaitsForTheNewerVersion() async throws {
        let codex = try FakeCodex(responseJSON: Self.reply, delay: 1)
        let fixture = try await Fixture(self, codex: codex)
        let state = fixture.state
        state.beginPartColorEdit(for: "body")
        XCTAssertNotNil(state.partColorEditor)
        try fixture.changeElsewhere { $0.messages.append(ChatMessage(role: "user", content: "Asked elsewhere")) }
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertNotEqual(state.messages.last?.content, "Asked elsewhere", "The editor stays")
        state.prompt = "Asked here"
        state.submit()
        try await fixture.waitUntil("the newer version shows") { state.messages.last?.content == "Asked elsewhere" }
        XCTAssertFalse(state.hasRequestInProgress)
        XCTAssertEqual(state.prompt, "Asked here")
        XCTAssertNil(state.partColorEditor)
        state.submit()
        try await fixture.waitUntil("the request is answered") { state.messages.last?.content == "Done." && !state.hasUnsavedChanges }
        XCTAssertNil(state.saveConflict)
    }

    func testAResumedQueueStartsOnTheNewestVersion() async throws {
        let codex = try FakeCodex(responseJSON: Self.reply, delay: 1)
        let fixture = try await Fixture(self, codex: codex)
        try fixture.changeElsewhere { $0.queuedRequests = [ProjectQueuedRequest(content: "Queued")]; $0.queuePaused = true }
        let state = fixture.state
        try await fixture.waitUntil("the queued request shows") { state.queuedRequests.count == 1 }
        try fixture.changeElsewhere { $0.messages.append(ChatMessage(role: "user", content: "Asked elsewhere")) }
        state.resumeQueue()
        XCTAssertFalse(state.hasRequestInProgress, "The file is checked first")
        try await fixture.waitUntil("the request is answered") { state.messages.last?.content == "Done." && !state.hasUnsavedChanges }
        let asked = state.messages.filter { $0.role == "user" }.map(\.content)
        XCTAssertEqual(asked, ["Make a bracket", "Asked elsewhere", "Queued"])
        XCTAssertNil(state.saveConflict)
    }

    // MARK: - Files that can't be read

    func testChangesHeldForAFileThatStaysUnreadableAreAskedAbout() async throws {
        for later in [true, false] {
            let fixture = try await Fixture(self)
            let state = fixture.state
            state.newerFileArrivalLimit = .seconds(2)
            state.isWorking = true
            try fixture.changeElsewhere { $0.messages.append(ChatMessage(role: "user", content: "Asked elsewhere")) }
            try await Task.sleep(for: .milliseconds(600))
            state.messages.append(ChatMessage(role: "assistant", content: "Made here"))
            state.showGrid.toggle()
            try fixture.breakFile(later: later)
            state.isWorking = false
            try await fixture.waitUntil("the design asks") { state.saveConflict != nil }
            try await state.resolveSaveConflict(later ? .keepBoth : .overwrite)
            XCTAssertNil(state.saveConflict); XCTAssertFalse(state.hasUnsavedChanges)
            XCTAssertEqual(state.messages.last?.content, "Made here")
            let saved = try ProjectStore.read(from: XCTUnwrap(state.projectURL), caching: false)
            XCTAssertEqual(saved.messages.last?.content, "Made here")
            XCTAssertEqual(state.projectURL?.lastPathComponent, later ? "Design copy.lad" : "Design.lad")
        }
    }

    func testARequestForAFileThatStaysUnreadableAsksFirst() async throws {
        let codex = try FakeCodex(responseJSON: Self.reply, delay: 1)
        let fixture = try await Fixture(self, codex: codex)
        let state = fixture.state
        state.newerFileArrivalLimit = .seconds(2)
        state.prompt = "Asked here"
        try await fixture.waitUntil("the text is saved") { !state.hasUnsavedChanges }
        try fixture.breakFile(later: false)
        state.submit()
        try await fixture.waitUntil("the design asks") { state.saveConflict != nil }
        XCTAssertEqual(state.prompt, "Asked here")
        try await state.resolveSaveConflict(.cancel)
        state.submit()
        XCTAssertTrue(state.hasRequestInProgress, "The user goes on with this version")
        try await fixture.waitUntil("the design asks again") { !state.hasRequestInProgress && state.saveConflict != nil }
        try await state.resolveSaveConflict(.overwrite)
        XCTAssertEqual(try ProjectStore.read(from: fixture.url, caching: false).messages.last?.content, "Done.")
    }

    // MARK: - Names

    func testADesignRenamedByLADElsewhereIsFollowed() async throws {
        let fixture = try await Fixture(self)
        let here = fixture.state, there = try fixture.openElsewhere()
        try await fixture.waitUntil("both are idle") { !here.hasUnsavedChanges && !there.hasUnsavedChanges && !there.isWorking }
        try there.renameProject(to: "Wall bracket")
        try await fixture.waitUntil("the name shows here") { here.projectURL?.lastPathComponent == "Wall bracket.lad" && here.title == "Wall bracket" }
        XCTAssertFalse(here.hasUnsavedChanges)

        // A new title names the file of a design without a name of its own.
        here.messages.append(ChatMessage(role: "user", content: "Asked here")); here.showGrid.toggle()
        try await fixture.waitUntil("the message shows elsewhere") { there.messages.last?.content == "Asked here" && !there.hasUnsavedChanges }
        XCTAssertEqual(try fixture.designs(), ["Wall bracket.lad"])
        await here.prepareToQuit()
        XCTAssertFalse(here.hasUnsavedChanges, here.saveStatus ?? "")
    }

    func testANewTitleElsewhereAndClosingAtOnceLeaveOneFile() async throws {
        let fixture = try await Fixture(self)
        let here = fixture.state, there = try fixture.openElsewhere()
        try await fixture.waitUntil("both are idle") { !here.hasUnsavedChanges && !there.hasUnsavedChanges && !there.isWorking }
        var model = try await fixture.cachedModel("third")
        model.title = "Shelf"
        let version = ProjectRevision(model: model, parts: fixture.parts)
        there.revisions.append(version); there.selectedRevisionID = version.id; there.showGrid.toggle()
        // The other window is untouched and closes before it hears of this.
        await there.prepareToQuit()
        await here.prepareToQuit()
        XCTAssertFalse(here.hasUnsavedChanges, here.saveStatus ?? "")
        XCTAssertNil(here.saveConflict)
        XCTAssertEqual(try fixture.designs(), ["Shelf.lad"])
        XCTAssertEqual(here.revisions.count, 2)
    }

    func testAFileRenamedInFinderNamesTheDesign() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        try FileManager.default.moveItem(at: fixture.url, to: fixture.directory.appendingPathComponent("My bracket.lad"))
        state.messages.append(ChatMessage(role: "user", content: "Asked here")); state.showGrid.toggle()
        try await fixture.waitUntil("the design is saved there") { !state.hasUnsavedChanges && state.projectDisplayName == "My bracket" }
        XCTAssertEqual(try fixture.designs(), ["My bracket.lad"])
        let saved = try ProjectStore.read(from: fixture.directory.appendingPathComponent("My bracket.lad"), caching: false)
        XCTAssertEqual(saved.messages.last?.content, "Asked here")
        XCTAssertEqual(saved.projectName, "My bracket")
    }

    func testAnIdleDesignSavesItsNewFileNameOnlyWhenItCloses() async throws {
        let fixture = try await Fixture(self)
        let here = fixture.state, there = try fixture.openElsewhere()
        try await fixture.waitUntil("both are idle") { !here.hasUnsavedChanges && !there.hasUnsavedChanges && !there.isWorking }
        try await Task.sleep(for: .milliseconds(500))
        let saves = here.startedSaves + there.startedSaves
        let renamed = fixture.directory.appendingPathComponent("My bracket.lad")
        try FileManager.default.moveItem(at: fixture.url, to: renamed)
        try await fixture.waitUntil("both show the name") { here.projectName == "My bracket" && there.projectName == "My bracket" }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(here.startedSaves + there.startedSaves, saves)
        XCTAssertFalse(here.hasUnsavedChanges)
        await here.prepareToQuit()
        XCTAssertFalse(here.hasUnsavedChanges, here.saveStatus ?? "")
        XCTAssertEqual(try ProjectStore.read(from: renamed, caching: false).projectName, "My bracket")
        // The name saved here is no change of the contents there.
        try await Task.sleep(for: .seconds(1))
        XCTAssertNil(there.notice)
        await there.prepareToQuit()
        XCTAssertFalse(there.hasUnsavedChanges, there.saveStatus ?? "")
        XCTAssertNil(there.saveConflict)
        XCTAssertEqual(try fixture.designs(), ["My bracket.lad"])
    }

    func testARenameUndoneInFinderIsFollowedBack() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        state.showGrid.toggle()
        try await fixture.waitUntil("the design is saved from this window") { !state.hasUnsavedChanges }
        try await fixture.rename(to: "My bracket")
        try FileManager.default.moveItem(at: fixture.directory.appendingPathComponent("My bracket.lad"), to: fixture.url)
        try await fixture.waitUntil("the former name shows") { state.projectURL?.lastPathComponent == "Design.lad" && state.projectName == nil }
        XCTAssertFalse(state.hasUnsavedChanges)
        state.messages.append(ChatMessage(role: "user", content: "Asked here")); state.showGrid.toggle()
        try await fixture.waitUntil("the design is saved there") { !state.hasUnsavedChanges }
        XCTAssertEqual(try fixture.designs(), ["Design.lad"])
        XCTAssertEqual(try ProjectStore.read(from: fixture.url, caching: false).messages.last?.content, "Asked here")
        XCTAssertNil(state.projectName)
    }

    func testAFileNamedBackByLADElsewhereIsFollowed() async throws {
        let fixture = try await Fixture(self)
        let here = fixture.state
        let renamed = try await fixture.rename(to: "My bracket")
        let there = fixture.newState()
        there.loadProject(try ProjectAutosaveStore.readProject(from: renamed), from: renamed)
        try await fixture.waitUntil("the design is open elsewhere") { !there.isWorking }
        try there.renameProject(to: "Design")
        try await fixture.waitUntil("the name shows on both") { [here, there].allSatisfy { $0.projectURL?.lastPathComponent == "Design.lad" } && !there.isWorking }
        there.messages.append(ChatMessage(role: "user", content: "Asked elsewhere")); there.showGrid.toggle()
        try await fixture.waitUntil("the message shows here") { here.messages.last?.content == "Asked elsewhere" }
        here.messages.append(ChatMessage(role: "user", content: "Asked here")); here.showGrid.toggle()
        try await fixture.waitUntil("the answer shows elsewhere") { there.messages.last?.content == "Asked here" && !here.hasUnsavedChanges }
        XCTAssertNil(here.saveConflict); XCTAssertNil(there.saveConflict)
        XCTAssertEqual(try fixture.designs(), ["Design.lad"])
    }

    func testANewVersionRenamedAsItArrivesIsFollowed() async throws {
        for pause in [0, 200] {
            let fixture = try await Fixture(self)
            let state = fixture.state
            try await fixture.replaceCoordinated { $0.messages.append(ChatMessage(role: "user", content: "Asked elsewhere")) }
            try await Task.sleep(for: .milliseconds(pause))
            try await fixture.moveCoordinated(to: "Wall bracket.lad")
            try await fixture.waitUntil("the version and name show, after \(pause) ms") {
                state.messages.last?.content == "Asked elsewhere" && state.projectURL?.lastPathComponent == "Wall bracket.lad"
            }
            state.messages.append(ChatMessage(role: "user", content: "Asked here")); state.showGrid.toggle()
            try await fixture.waitUntil("the design is saved there, after \(pause) ms") { !state.hasUnsavedChanges }
            XCTAssertEqual(try fixture.designs(), ["Wall bracket.lad"])
            XCTAssertEqual(try ProjectStore.read(from: fixture.directory.appendingPathComponent("Wall bracket.lad"), caching: false).messages.map(\.content),
                           ["Make a bracket", "Asked elsewhere", "Asked here"])
        }
    }

    /// A change made once the window follows a renamed file, before it has
    /// taken the file's name, never gives the file back its former name.
    func testAChangeMadeAsARenamedFileIsReadKeepsItsName() async throws {
        // The files saves start from once the file is renamed. Saves are
        // made one at a time, so a file renamed back is where the next starts.
        let sources = OSAllocatedUnfairLock<[String]?>(initialState: nil)
        let fixture = try await Fixture(self, didReach: { step, url in
            guard step == .checked else { return }
            sources.withLock { $0?.append(url.lastPathComponent) }
        })
        let state = fixture.state
        // The window has read the file as it is now.
        try await fixture.replaceCoordinated { $0.messages.append(ChatMessage(role: "user", content: "Asked elsewhere")) }
        try await fixture.waitUntil("the version shows") { state.messages.last?.content == "Asked elsewhere" && !state.hasUnsavedChanges }
        withObservationTracking { _ = state.projectURL } onChange: {
            // The next turn of the main actor, while the renamed file is read.
            Task { @MainActor in
                state.messages.append(ChatMessage(role: "user", content: "Asked here")); state.showGrid.toggle()
            }
        }
        sources.withLock { $0 = [] }
        try await fixture.moveCoordinated(to: "Wall bracket.lad")
        try await fixture.waitUntil("the change and the name show") {
            state.messages.last?.content == "Asked here" && state.projectDisplayName == "Wall bracket"
        }
        try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges }
        XCTAssertEqual(try fixture.designs(), ["Wall bracket.lad"])
        XCTAssertEqual(sources.withLock { Set($0 ?? []) }, ["Wall bracket.lad"], "Where saves started")
        XCTAssertEqual(try ProjectStore.read(from: fixture.directory.appendingPathComponent("Wall bracket.lad"), caching: false).messages.map(\.content),
                       ["Make a bracket", "Asked elsewhere", "Asked here"])
    }

    /// A design that closes once its window follows a renamed file, before it
    /// has taken the file's name, saves its last change under that name.
    func testADesignClosedAsARenamedFileIsReadKeepsItsName() async throws {
        for quits in [false, true] {
            let fixture = try await Fixture(self)
            let state = fixture.state
            // The window has read the file as it is now.
            try await fixture.replaceCoordinated { $0.messages.append(ChatMessage(role: "user", content: "Asked elsewhere")) }
            try await fixture.waitUntil("the version shows") { state.messages.last?.content == "Asked elsewhere" && !state.hasUnsavedChanges }
            let closed = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking { _ = state.projectURL } onChange: {
                // The next turn of the main actor, while the renamed file is read.
                Task { @MainActor in
                    state.messages.append(ChatMessage(role: "user", content: "Asked here"))
                    if quits { await state.prepareToQuit() } else { try? await state.flushForReplacement() }
                    closed.withLock { $0 = true }
                }
            }
            try await fixture.moveCoordinated(to: "Wall bracket.lad")
            try await fixture.waitUntil("the design is closed, quitting: \(quits)") { closed.withLock { $0 } }
            XCTAssertEqual(try fixture.designs(), ["Wall bracket.lad"], "quitting: \(quits)")
            XCTAssertEqual(try ProjectStore.read(from: fixture.directory.appendingPathComponent("Wall bracket.lad"), caching: false).messages.map(\.content),
                           ["Make a bracket", "Asked elsewhere", "Asked here"], "quitting: \(quits)")
        }
    }

    /// Another design that takes the window's place while a renamed file is
    /// read saves its changes.
    func testADesignOpenedAsARenamedFileIsReadSavesItsChanges() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        var other = try ProjectStore.read(from: fixture.url, caching: false)
        other.projectID = UUID()
        let otherURL = fixture.directory.appendingPathComponent("Other.lad")
        try ProjectStore.write(other, to: otherURL, thumbnail: other.thumbnailData)
        withObservationTracking { _ = state.projectURL } onChange: {
            // The next turn of the main actor, while the renamed file is read.
            Task { @MainActor in
                do { state.loadProject(try ProjectAutosaveStore.readProject(from: otherURL), from: otherURL) }
                catch { XCTFail("\(error)") }
                state.messages.append(ChatMessage(role: "user", content: "Asked here")); state.showGrid.toggle()
            }
        }
        try await fixture.moveCoordinated(to: "Wall bracket.lad")
        try await fixture.waitUntil("the other design shows") { state.projectURL == otherURL && state.messages.last?.content == "Asked here" }
        try await fixture.waitUntil("its change is saved") { !state.hasUnsavedChanges }
        XCTAssertEqual(try ProjectStore.read(from: otherURL, caching: false).messages.map(\.content), ["Make a bracket", "Asked here"])
    }

    func testANameGivenInFinderSurvivesChangesElsewhere() async throws {
        // A view setting alone doesn't load the contents again, or end an agent's work.
        var fixture = try await Fixture(self)
        var state = fixture.state
        var renamed = try await fixture.rename(to: "My bracket")
        let token = state.agentStateToken
        try fixture.changeElsewhere(at: renamed) { $0.showGrid = false }
        try await fixture.waitUntil("the view setting shows") { !state.showGrid }
        XCTAssertEqual(state.projectDisplayName, "My bracket")
        XCTAssertEqual(state.agentStateToken, token)
        XCTAssertNil(state.notice)
        // New contents load under the name, which the next change saves.
        try fixture.changeElsewhere(at: renamed) { $0.messages.append(ChatMessage(role: "user", content: "Asked elsewhere")) }
        try await fixture.waitUntil("the message shows") { state.messages.last?.content == "Asked elsewhere" }
        XCTAssertEqual(state.projectDisplayName, "My bracket")
        state.showGrid.toggle()
        try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges }
        XCTAssertEqual(try fixture.designs(), ["My bracket.lad"])
        XCTAssertEqual(try ProjectStore.read(from: renamed, caching: false).projectName, "My bracket")

        // The name alone is no reason to ask.
        fixture = try await Fixture(self)
        state = fixture.state
        renamed = try await fixture.rename(to: "My bracket")
        state.messages.append(ChatMessage(role: "user", content: "Asked here"))
        try fixture.changeElsewhere(at: renamed) { $0.showGrid = false }
        state.saveProject()
        try await fixture.waitUntil("both are saved") { !state.hasUnsavedChanges && !state.showGrid }
        XCTAssertNil(state.saveConflict)
        let saved = try ProjectStore.read(from: renamed, caching: false)
        XCTAssertEqual(saved.messages.last?.content, "Asked here"); XCTAssertEqual(saved.projectName, "My bracket")
        XCTAssertEqual(try fixture.designs(), ["My bracket.lad"])
    }

    func testAnExternalAgentsWorkGoesInAfterTheFileIsRenamedAgain() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        let renamed = try await fixture.rename(to: "My bracket")
        let id = UUID()
        try state.beginExternalAgentAudit(id: id, client: ProjectExternalAgentIdentity(clientID: UUID().uuidString, name: "Agent"), request: "One")
        let snapshot = state.agentSnapshot()
        try FileManager.default.moveItem(at: renamed, to: fixture.directory.appendingPathComponent("Second name.lad"))
        try await fixture.waitUntil("the second name shows") { state.projectName == "Second name" && state.projectURL?.lastPathComponent == "Second name.lad" }
        XCTAssertTrue(state.projectActivity.isRunningExternal(id: id))
        let candidate = ProjectAgentCandidate(model: try XCTUnwrap(state.current), preview: try XCTUnwrap(state.mesh), colorChanges: [])
        XCTAssertNoThrow(try state.commitExternalAgent(candidate, taskID: id, artifactID: "current", expectedStateToken: snapshot.stateToken,
                                                       key: "key", snapshot: snapshot), "The agent never sees the name")
        try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges }
        XCTAssertEqual(try fixture.designs(), ["Second name.lad"])
    }

    /// The other Mac changes something else before the rename here is saved.
    func testNamingADesignBackHereCountsWhateverChangesElsewhere() async throws {
        for (changesContents, closes) in [(false, false), (true, false), (false, true)] {
            let fixture = try await Fixture(self)
            let state = fixture.state
            try state.renameProject(to: "Bracket")
            try await fixture.waitUntil("the name is saved") { !state.hasUnsavedChanges }
            let given = fixture.directory.appendingPathComponent("My bracket.lad")
            try FileManager.default.moveItem(at: fixture.directory.appendingPathComponent("Bracket.lad"), to: given)
            try await fixture.waitUntil("the file's name shows") { state.checkForNewerFile(); return state.projectName == "My bracket" }
            try fixture.changeElsewhere(at: given) {
                $0.showGrid = false
                if changesContents { $0.messages.append(ChatMessage(role: "user", content: "Asked elsewhere")) }
            }
            try state.renameProject(to: "Bracket")
            if closes { try await state.flushForReplacement() }
            try await fixture.waitUntil("both changes are saved") { !state.hasUnsavedChanges && !state.showGrid }
            XCTAssertNil(state.saveConflict)
            XCTAssertEqual(state.projectDisplayName, "Bracket")
            XCTAssertEqual(try fixture.designs(), ["Bracket.lad"])
            let file = try ProjectStore.read(from: fixture.directory.appendingPathComponent("Bracket.lad"), caching: false)
            XCTAssertEqual(file.projectName, "Bracket")
            XCTAssertEqual(file.messages.count, changesContents ? 2 : 1)
        }
    }

    func testAFileNamedAsDesignsCannotBeStillNamesTheDesign() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        // Finder shows the colon as a slash.
        try FileManager.default.moveItem(at: fixture.url, to: fixture.directory.appendingPathComponent("Front:rear.lad"))
        try await fixture.waitUntil("the name shows") { state.projectName == "Front rear" }
        state.messages.append(ChatMessage(role: "user", content: "Asked here"))
        state.showGrid.toggle()
        try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges }
        XCTAssertEqual(try fixture.designs(), ["Front rear.lad"])
        XCTAssertEqual(state.projectDisplayName, "Front rear")
    }

    func testACopyUnderTheFormerNameIsNeitherLoadedNorReplaced() async throws {
        for choice in [ProjectSaveConflictPrompt.Choice.useNewer, .overwrite, .keepBoth] {
            let fixture = try await Fixture(self)
            let state = fixture.state
            let copy = fixture.directory.appendingPathComponent("Copy.lad")
            try FileManager.default.copyItem(at: fixture.url, to: copy)
            try fixture.changeElsewhere(at: copy) { $0.messages.append(ChatMessage(role: "user", content: "In the copy")) }
            try fixture.changeBothSides()
            state.checkForNewerFile()
            try await fixture.waitUntil("the design asks") { state.saveConflict != nil }
            let aside = fixture.directory.appendingPathComponent("Aside.lad")
            try FileManager.default.moveItem(at: fixture.url, to: aside)
            try FileManager.default.moveItem(at: copy, to: fixture.url)
            let bytes = try fixture.bytes()
            try await state.resolveSaveConflict(choice)
            try await fixture.waitUntil("the choice is saved") { !state.hasUnsavedChanges && state.saveConflict == nil }
            XCTAssertEqual(try fixture.bytes(), bytes, "The copy stays as it is")
            XCTAssertEqual(state.projectURL?.lastPathComponent, "Aside.lad")
            let last = if case .overwrite = choice { "Asked here" } else { "Asked elsewhere" }
            XCTAssertEqual(state.messages.last?.content, last)
            XCTAssertEqual(try ProjectStore.read(from: aside, caching: false).messages.last?.content, last)
        }
    }

    /// Moved without telling anyone, so nothing reports where the file went.
    func testACopyPutUnderTheFormerNameAtOnceIsNotTakenForTheDesign() async throws {
        for pause in [0, 200] {
            let fixture = try await Fixture(self)
            let state = fixture.state
            let copy = fixture.directory.appendingPathComponent("Copy.lad"), aside = fixture.directory.appendingPathComponent("Aside.lad")
            try FileManager.default.copyItem(at: fixture.url, to: copy)
            try fixture.changeElsewhere(at: copy) { $0.messages.append(ChatMessage(role: "user", content: "In the copy")) }
            let bytes = try ProjectStore.readArchive(from: copy)
            try FileManager.default.moveItem(at: fixture.url, to: aside)
            try await Task.sleep(for: .milliseconds(pause))
            try FileManager.default.moveItem(at: copy, to: fixture.url)
            try await fixture.waitUntil("the window follows its file") { state.checkForNewerFile(); return state.projectURL?.lastPathComponent == "Aside.lad" }
            state.messages.append(ChatMessage(role: "user", content: "Asked here"))
            state.showGrid.toggle()
            try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges }
            XCTAssertEqual(try fixture.bytes(), bytes, "The copy stays as it is")
            XCTAssertEqual(try ProjectStore.read(from: aside, caching: false).messages.map(\.content), ["Make a bracket", "Asked here"])
        }
    }

    func testTypingAfterARenameGoesOnUnderTheNewName() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        try state.renameProject(to: "Wall bracket")
        let renamed = fixture.directory.appendingPathComponent("Wall bracket.lad")
        // Each letter supersedes the save before it.
        for step in 0..<20 {
            state.prompt += "x"
            try await Task.sleep(for: .milliseconds(100))
            guard step == 10 else { continue }
            var project = try ProjectStore.read(from: renamed, caching: false)
            project.messages.append(ChatMessage(role: "user", content: "Asked elsewhere"))
            try ProjectStore.write(project, to: renamed, thumbnail: project.thumbnailData)
        }
        try await fixture.waitUntil("the change elsewhere shows") { state.messages.last?.content == "Asked elsewhere" && !state.hasUnsavedChanges }
        XCTAssertNil(state.saveConflict)
        XCTAssertEqual(state.projectURL?.lastPathComponent, "Wall bracket.lad")
        XCTAssertEqual(try fixture.designs(), ["Wall bracket.lad"])
        XCTAssertEqual(try ProjectStore.read(from: renamed, caching: false).draftPrompt, String(repeating: "x", count: 20))
        let saves = state.startedSaves
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(state.startedSaves, saves)
    }

    func testABackupIsNotTakenForTheMovedDesign() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        let backup = fixture.directory.appendingPathComponent("Backup.lad")
        // As Save Design As does. The copy is the later file.
        try await Task.sleep(for: .milliseconds(1100))
        try await ProjectAutosaveStore(rootDirectory: fixture.directory).writeCopy(try ProjectStore.read(from: fixture.url, caching: false), to: backup)
        let contents = try ProjectStore.readArchive(from: backup)
        try fixture.moveToArchive(fixture.url)
        try await Task.sleep(for: .seconds(1))
        state.messages.append(ChatMessage(role: "user", content: "Asked here")); state.showGrid.toggle()
        try await fixture.waitUntil("the save fails") { state.saveStatus?.hasPrefix("Not saved: The design changed outside LAD.") == true }
        XCTAssertEqual(state.projectURL?.lastPathComponent, "Design.lad")
        XCTAssertEqual(try ProjectStore.readArchive(from: backup), contents)
    }

    func testTwoCopiesOpenInTwoWindowsStayApart() async throws {
        let fixture = try await Fixture(self)
        let first = fixture.state, second = fixture.newState()
        let duplicate = fixture.directory.appendingPathComponent("Design copy.lad")
        try FileManager.default.copyItem(at: fixture.url, to: duplicate)
        second.loadProject(try ProjectAutosaveStore.readProject(from: duplicate), from: duplicate)
        try await fixture.waitUntil("the copy is open") { !second.isWorking && !second.hasUnsavedChanges }
        try await Task.sleep(for: .milliseconds(1100))
        second.messages.append(ChatMessage(role: "user", content: "Only in the copy")); second.showGrid.toggle()
        try await fixture.waitUntil("the copy is saved") { !second.hasUnsavedChanges }
        try fixture.moveToArchive(fixture.url)
        try await Task.sleep(for: .seconds(1))
        first.checkForNewerFile()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(first.projectURL?.lastPathComponent, "Design.lad")
        XCTAssertEqual(first.messages.map(\.content), ["Make a bracket"])
    }

    func testACopyOpenedInTheSameWindowDoesNotLeadBackToTheOriginal() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        let duplicate = fixture.directory.appendingPathComponent("Design copy.lad")
        try FileManager.default.copyItem(at: fixture.url, to: duplicate)
        state.showGrid.toggle()
        try await fixture.waitUntil("the original is saved") { !state.hasUnsavedChanges }
        let original = try fixture.bytes()
        state.loadProject(try ProjectAutosaveStore.readProject(from: duplicate), from: duplicate)
        try fixture.moveToArchive(duplicate)
        state.messages.append(ChatMessage(role: "user", content: "Asked in the copy")); state.showGrid.toggle()
        try await fixture.waitUntil("the save fails") { state.saveStatus?.hasPrefix("Not saved: The design changed outside LAD.") == true }
        XCTAssertEqual(state.projectURL?.lastPathComponent, "Design copy.lad")
        XCTAssertEqual(try fixture.bytes(), original)
    }

    func testAnOlderCopyIsNotTakenForTheDeletedDesign() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        let copy = fixture.directory.appendingPathComponent("Design backup.lad")
        try FileManager.default.copyItem(at: fixture.url, to: copy)
        state.messages.append(ChatMessage(role: "user", content: "Asked here")); state.showGrid.toggle()
        try await fixture.waitUntil("the change is saved") { !state.hasUnsavedChanges }
        let backup = try Data(contentsOf: copy.appendingPathComponent("project.json"))
        try FileManager.default.removeItem(at: fixture.url)
        state.showGrid.toggle()
        try await fixture.waitUntil("the save fails") { state.saveStatus?.hasPrefix("Not saved: The design changed outside LAD.") == true }
        XCTAssertEqual(state.messages.last?.content, "Asked here")
        XCTAssertEqual(state.projectURL?.lastPathComponent, "Design.lad")
        XCTAssertEqual(try Data(contentsOf: copy.appendingPathComponent("project.json")), backup)
    }

    // MARK: - Choices in unusual places

    func testEachChoiceWorksAfterTheFileWasRenamedElsewhere() async throws {
        for choice in [ProjectSaveConflictPrompt.Choice.useNewer, .overwrite, .keepBoth] {
            let fixture = try await Fixture(self)
            let state = fixture.state
            try fixture.changeBothSides()
            try await fixture.waitUntil("the design asks") { state.saveConflict != nil }
            try await state.resolveSaveConflict(.cancel)
            let renamed = fixture.directory.appendingPathComponent("Wall bracket.lad")
            try FileManager.default.moveItem(at: fixture.url, to: renamed)
            try await Task.sleep(for: .milliseconds(300))
            try await state.resolveSaveConflict(choice)
            XCTAssertNil(state.saveConflict, "\(choice)")
            try await fixture.waitUntil("\(choice) is saved") { !state.hasUnsavedChanges }
            let files = try fixture.designs()
            let contents = try files.map { try ProjectStore.read(from: fixture.directory.appendingPathComponent($0), caching: false).messages.last?.content }
            switch choice {
            case .keepBoth: XCTAssertEqual(Set(contents), ["Asked here", "Asked elsewhere"], "\(files)")
            case .useNewer: XCTAssertEqual(contents, ["Asked elsewhere"], "\(files)")
            default: XCTAssertEqual(contents, ["Asked here"], "\(files)")
            }
            XCTAssertEqual(state.messages.last?.content, choice == .overwrite ? "Asked here" : "Asked elsewhere")
        }
    }

    func testOverwritingReplacesALaterVersionsFileThatWasRenamed() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        try fixture.breakFile(later: true)
        let renamed = fixture.directory.appendingPathComponent("Wall bracket.lad")
        try FileManager.default.moveItem(at: fixture.url, to: renamed)
        state.messages.append(ChatMessage(role: "user", content: "Asked here")); state.showGrid.toggle()
        // Without waiting for more of the file, which is complete.
        try await fixture.waitUntil("the design asks") { state.saveConflict != nil }
        XCTAssertEqual(state.saveConflict?.content, .laterLAD)
        try await state.resolveSaveConflict(.overwrite)
        XCTAssertNil(state.saveConflict); XCTAssertFalse(state.hasUnsavedChanges)
        let files = try fixture.designs()
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(try ProjectStore.read(from: fixture.directory.appendingPathComponent(files[0]), caching: false).messages.last?.content, "Asked here")
    }

    func testOverwritingReplacesAPackageWithoutItsManifest() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        state.newerFileArrivalLimit = .milliseconds(500)
        try FileManager.default.removeItem(at: fixture.url.appendingPathComponent("project.json"))
        state.messages.append(ChatMessage(role: "user", content: "Asked here")); state.showGrid.toggle()
        try await fixture.waitUntil("the design asks") { state.saveConflict != nil }
        try await state.resolveSaveConflict(.overwrite)
        XCTAssertNil(state.saveConflict); XCTAssertFalse(state.hasUnsavedChanges)
        XCTAssertEqual(try ProjectStore.read(from: fixture.url, caching: false).messages.last?.content, "Asked here")
    }

    func testOverwritingReplacesAnotherDesignInTheFilesPlace() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        try fixture.replaceWithAnotherDesign()
        try await fixture.waitUntil("the design asks") { state.saveConflict != nil }
        try await state.resolveSaveConflict(.overwrite)
        XCTAssertNil(state.saveConflict); XCTAssertFalse(state.hasUnsavedChanges)
        let saved = try ProjectStore.read(from: fixture.url, caching: false)
        XCTAssertEqual(saved.projectID, state.projectDocumentID)
        XCTAssertEqual(saved.messages.last?.content, "Make a bracket")
        state.messages.append(ChatMessage(role: "user", content: "Later")); state.showGrid.toggle()
        try await fixture.waitUntil("later changes are saved") { !state.hasUnsavedChanges }
        XCTAssertNil(state.saveStatus)
    }

    func testKeepBothWorksForAFileNamedAsDesignsCannotBe() async throws {
        let fixture = try await Fixture(self)
        let outside = fixture.directory.deletingLastPathComponent().appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        // Finder shows the colon as a slash.
        let url = outside.appendingPathComponent("Front:rear.lad")
        var project = try ProjectStore.read(from: fixture.url, caching: false)
        project.projectID = UUID()
        try ProjectStore.write(project, to: url)
        let state = fixture.newState()
        state.loadProject(try ProjectAutosaveStore.readProject(from: url), from: url)
        try await fixture.waitUntil("the design is open") { !state.isWorking && !state.hasUnsavedChanges }
        state.messages.append(ChatMessage(role: "user", content: "Asked here"))
        project = try ProjectStore.read(from: url, caching: false)
        project.messages.append(ChatMessage(role: "user", content: "Asked elsewhere"))
        try ProjectStore.write(project, to: url)
        try await fixture.waitUntil("the design asks") { state.saveConflict != nil }
        try await state.resolveSaveConflict(.keepBoth)
        XCTAssertEqual(state.messages.last?.content, "Asked elsewhere")
        let copy = try ProjectStore.read(from: outside.appendingPathComponent("Front:rear copy.lad"), caching: false)
        XCTAssertEqual(copy.messages.last?.content, "Asked here")
        XCTAssertEqual(copy.projectName, "Front rear copy")
    }

    func testADesignOpenedInAnotherWindowWhileClosingShowsItsNewerVersion() async throws {
        let fixture = try await Fixture(self)
        let state = fixture.state
        let version = ProjectRevision(model: try await fixture.cachedModel("second"), parts: fixture.parts)
        let coordinator = ProjectWindowCoordinator(defaults: TestPreferences().defaults, saveUnsavedProject: { _ in true })
        let id = UUID(), otherID = UUID()
        let receiver = fixture.newState(); receiver.newProject()
        coordinator.register(state, id: id, sourceURL: fixture.url)
        coordinator.register(receiver, id: otherID, sourceURL: nil)
        try fixture.changeElsewhere { $0.revisions.append(version); $0.selectedRevisionID = version.id }
        coordinator.windowClosed(id)
        coordinator.replaceProject(at: fixture.url, in: otherID)
        try await fixture.waitUntil("the newer version shows") { state.agentSnapshot().preview != nil && state.selectedRevisionID == version.id }
        XCTAssertTrue(coordinator.agentProjects.first === state)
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
        let monitor = ProjectFileMonitor(url: fixture.url) { _ in changed.fulfill() }
        try await Task.sleep(for: .milliseconds(200))
        try fixture.changeElsewhere { $0.showGrid = false }
        await fulfillment(of: [changed], timeout: 5)
        withExtendedLifetime(monitor) {}
    }

    private static let reply = #"{"status":"message","message":"Done.","model":null,"assetIDs":[]}"#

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
        let store: ProjectAutosaveStore
        let parts: [PartNode]
        private let motion: AssemblyMotion?
        private let cache: CADGeometryCache
        private let preferences: TestPreferences
        private var states: [AppState] = []
        private var window: NSWindow?
        /// Requests start only with a real runtime.
        private let python: String?

        init(_ test: XCTestCase, codex: FakeCodex? = nil, moving: Bool = false,
             didReach: (@Sendable (ProjectAutosaveStore.SaveStep, URL) -> Void)? = nil) async throws {
            parts = [PartNode(id: "body", name: "Body", solidIndices: [0])] + (moving ? [PartNode(id: "arm", name: "Arm", solidIndices: [1])] : [])
            motion = moving ? AssemblyMotion(grounded: ["body"], connectors: [
                AssemblyConnector(id: "a", part: "body", origin: [0, 0, 0]), AssemblyConnector(id: "b", part: "arm", origin: [0, 0, 0])
            ], joints: [AssemblyJoint(id: "hinge", name: "Arm angle", type: .revolute, parent: "a", child: "b", limits: [-120, 120])]) : nil
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-newer-file-\(UUID())", isDirectory: true)
            directory = root.appendingPathComponent("designs", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            cache = CADGeometryCache(directory: root.appendingPathComponent("geometry", isDirectory: true))
            let preferences = TestPreferences(codex: codex?.executable.path ?? root.appendingPathComponent("missing-codex").path)
            self.preferences = preferences
            python = codex == nil ? "/nonexistent/python" : nil
            url = directory.appendingPathComponent("Design.lad")
            store = ProjectAutosaveStore(rootDirectory: directory, didReach: didReach)
            state = AppState(autosaveStore: store, python: python,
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
                codex?.remove()
                try? FileManager.default.removeItem(at: root)
            }
        }

        func newState(savingIn folder: URL? = nil) -> AppState {
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: folder ?? directory), python: python,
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
            var preview = PreviewMesh(vertices: [[0, 0, 0], [1, 0, 0], [0, 1, 0]], triangles: parts.map { _ in [0, 1, 2] },
                                      edges: parts.map { _ in [0, 0, 0, 1, 0, 0] },
                                      bounds: [0, 0, 0, 1, 1, 0], volume: 1, area: 0.5, solids: parts.count, faces: parts.count, buildSeconds: 0, threads: 1,
                                      stepPath: artifacts.folder.appendingPathComponent("model.step").path,
                                      triangleSolids: Array(parts.indices), edgeSolids: Array(parts.indices),
                                      parts: parts, brepPath: brep.path, normals: [[0, 0, 1], [0, 0, 1], [0, 0, 1]],
                                      validatedHash: String(repeating: "a", count: 64), buildArtifacts: artifacts)
            preview.assemblyMotion = motion
            preview.assemblyPose = try motion?.solve(parts: parts)
            await cache.store(preview, for: model, python: state.python).value
            return model
        }

        /// Changes the file directly, as iCloud does, and returns its manifest.
        @discardableResult
        func changeElsewhere(at other: URL? = nil, _ change: (inout LADProject) throws -> Void) throws -> Data {
            let url = other ?? self.url
            var project = try ProjectStore.read(from: url, caching: false)
            try change(&project)
            try ProjectStore.write(project, to: url, thumbnail: project.thumbnailData)
            return try ProjectStore.readArchive(from: url)
        }

        /// Reads the file as a check does, holding the main actor meanwhile.
        func readsNewerFile() -> Bool {
            let finished = DispatchSemaphore(value: 0), isNewer = OSAllocatedUnfairLock(initialState: false)
            Task.detached { [store, url, id = state.projectDocumentID] in
                if case .newer? = try? await store.checkFile(projectID: id, origin: nil, at: url, savedSequence: 0) { isNewer.withLock { $0 = true } }
                finished.signal()
            }
            return finished.wait(timeout: .now() + 15) == .success && isNewer.withLock { $0 }
        }

        /// Renames the file as in Finder, and waits until its window shows that.
        @discardableResult
        func rename(to name: String) async throws -> URL {
            let renamed = directory.appendingPathComponent("\(name).lad")
            try FileManager.default.moveItem(at: url, to: renamed)
            try await waitUntil("the name shows") { self.state.projectName == name && self.state.projectURL?.lastPathComponent == renamed.lastPathComponent }
            return renamed
        }

        /// Puts another package in the file's place, telling its presenters as iCloud does.
        func replaceCoordinated(_ change: (inout LADProject) -> Void) async throws {
            var project = try ProjectStore.read(from: url, caching: false)
            change(&project)
            let staged = directory.appendingPathComponent(".staged.lad"), url = url
            try ProjectStore.write(project, to: staged, thumbnail: project.thumbnailData)
            try await Task.detached {
                var failure: NSError?, result = Result<Void, any Error>.success(())
                NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: .forReplacing, error: &failure) { place in
                    result = Result { _ = try FileManager.default.replaceItemAt(place, withItemAt: staged) }
                }
                if let failure { throw failure }
                try result.get()
            }.value
        }

        func moveCoordinated(to name: String) async throws {
            let target = directory.appendingPathComponent(name), url = url
            try await Task.detached {
                let coordinator = NSFileCoordinator(filePresenter: nil)
                var failure: NSError?, result = Result<Void, any Error>.success(())
                coordinator.coordinate(writingItemAt: url, options: .forMoving, writingItemAt: target, options: .forReplacing, error: &failure) { from, to in
                    coordinator.item(at: from, willMoveTo: to)
                    result = Result { try FileManager.default.moveItem(at: from, to: to) }
                    coordinator.item(at: from, didMoveTo: to)
                }
                if let failure { throw failure }
                try result.get()
            }.value
        }

        func changeBothSides() throws {
            state.messages.append(ChatMessage(role: "user", content: "Asked here"))
            try changeElsewhere { $0.messages.append(ChatMessage(role: "user", content: "Asked elsewhere")) }
        }

        func replaceWithAnotherDesign(_ identity: UUID = UUID()) throws {
            var other = try ProjectStore.read(from: url, caching: false)
            other.projectID = identity
            other.messages = [ChatMessage(role: "user", content: "Another design")]
            let elsewhere = directory.appendingPathComponent(".other")
            try ProjectStore.write(other, to: elsewhere, thumbnail: other.thumbnailData)
            _ = try FileManager.default.replaceItemAt(url, withItemAt: elsewhere)
        }

        func moveToArchive(_ url: URL) throws {
            let archive = directory.appendingPathComponent("Archive", isDirectory: true)
            try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: archive.appendingPathComponent(url.lastPathComponent))
        }

        /// Leaves a manifest from a later LAD, or half of one.
        func breakFile(later: Bool) throws {
            var data = try bytes()
            if later {
                var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                object["formatVersion"] = ProjectPackage.formatVersion + 1
                data = try JSONSerialization.data(withJSONObject: object)
            } else { data = data.prefix(data.count / 2) }
            try data.write(to: url.appendingPathComponent("project.json"), options: .atomic)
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
