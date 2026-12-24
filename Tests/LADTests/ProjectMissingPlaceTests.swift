import XCTest
@testable import LAD

/// A design whose disk or folder isn't there when it is saved.
@MainActor
final class ProjectMissingPlaceTests: XCTestCase {
    func testANewDesignNamesTheDiskOrFolderThatIsMissing() async throws {
        let root = try folder(), disk = "LAD test \(UUID())", choice = "or choose another folder for new designs in Settings."
        let project = LADProject(messages: [ChatMessage(role: "user", content: "Make a bracket")], revisions: [])
        let missing = root.appendingPathComponent("Work/Designs", isDirectory: true)
        let places = [
            (URL(fileURLWithPath: "/Volumes/\(disk)", isDirectory: true), "The disk “\(disk)” is not connected. Connect it, \(choice)"),
            (URL(fileURLWithPath: "/Volumes/\(disk)/Work/Designs", isDirectory: true), "The disk “\(disk)” is not connected. Connect it, \(choice)"),
            (missing, "The folder “\(ProjectSaveLocation.displayName(for: missing))” is not available. Put it back, \(choice)")
        ]
        for (place, message) in places {
            for store in [ProjectAutosaveStore(defaultDirectoryProvider: { place }), ProjectAutosaveStore(rootDirectory: place)] {
                do { _ = try await store.write(project: project, projectID: UUID(), title: "Bracket", sequence: 1); XCTFail("\(place.path) isn't there") }
                catch { XCTAssertEqual(error.localizedDescription, message) }
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/Volumes/\(disk)"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        // The folder itself is LAD's to make.
        try FileManager.default.createDirectory(at: missing.deletingLastPathComponent(), withIntermediateDirectories: false)
        let url = try await ProjectAutosaveStore(defaultDirectoryProvider: { missing }).write(project: project, projectID: UUID(), title: "Bracket", sequence: 1)
        XCTAssertEqual(url.deletingLastPathComponent().path, missing.path)
    }

    func testAnOpenDesignNamesItsMissingFolder() async throws {
        let fixture = try await Fixture(self, in: try folder()), state = fixture.state, folder = fixture.url.deletingLastPathComponent()
        let aside = folder.deletingLastPathComponent().appendingPathComponent("Aside", isDirectory: true)
        try FileManager.default.moveItem(at: folder, to: aside)
        fixture.type("Typed here")
        try await fixture.waitUntil("the save fails") { state.retriesSave }
        XCTAssertEqual(state.saveStatus, "Not saved: The folder “\(folder.path)” is not available. Put it back, or save a separate copy.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        try FileManager.default.moveItem(at: aside, to: folder)
        try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges }
        try fixture.assertSaved(at: fixture.url, prompt: "Typed here")
    }

    func testSavingWaitsForADisconnectedDisk() async throws {
        for (format, isDefault) in [(TestVolume.exFAT, true), ("APFS", false)] {
            let disk = try TestVolume.mount(format, in: self)
            let fixture = try await Fixture(self, in: disk, isDefault: isDefault), state = fixture.state
            try TestVolume.disconnect(disk)
            fixture.type("Typed without the disk")
            try await fixture.waitUntil("the save fails") { state.retriesSave }
            XCTAssertEqual(state.saveStatus, "Not saved: \(Self.message)")
            // Closing the window or quitting says the same.
            await state.prepareToQuit()
            XCTAssertTrue(state.hasUnsavedChanges)
            XCTAssertEqual(state.saveStatus, "Not saved: \(Self.message)")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: disk.path), [], "Nothing is saved in the disk's place")

            state.continueShowing()
            try TestVolume.reconnect(disk)
            try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges }
            XCTAssertNil(state.saveConflict); XCTAssertNil(state.error); XCTAssertNil(state.saveStatus)
            try fixture.assertSaved(at: fixture.url, prompt: "Typed without the disk")
        }
    }

    func testAFileChangedOnItsDiskMeanwhileIsBroughtIn() async throws {
        let disk = try TestVolume.mount(TestVolume.exFAT, in: self)
        let fixture = try await Fixture(self, in: disk), state = fixture.state
        try TestVolume.disconnect(disk)
        fixture.holdSaves()
        fixture.type("Typed here")
        try await fixture.waitUntil("the save fails") { state.retriesSave }
        let elsewhere = try folder()
        try TestVolume.reconnect(disk, at: elsewhere)
        try fixture.change(elsewhere.appendingPathComponent("Designs/Bracket.lad"), request: "Asked elsewhere")
        try TestVolume.disconnect(elsewhere)
        try TestVolume.reconnect(disk)
        fixture.retrySaves()
        try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges }
        XCTAssertNil(state.saveConflict); XCTAssertNil(state.error)
        XCTAssertEqual(state.messages.last?.content, "Asked elsewhere")
        try fixture.assertSaved(at: fixture.url, prompt: "Typed here", request: "Asked elsewhere")
    }

    func testTheDesignIsFollowedToWhereItsDiskComesBack() async throws {
        for (format, name) in [(TestVolume.exFAT, "Bracket.lad"), ("APFS", "Shelf holder.lad")] {
            let disk = try TestVolume.mount(format, in: self), place = try folder()
            let fixture = try await Fixture(self, in: disk, isDefault: true), state = fixture.state
            try TestVolume.disconnect(disk)
            fixture.holdSaves()
            fixture.type("Typed without the disk")
            try await fixture.waitUntil("the save fails") { state.retriesSave }
            try TestVolume.reconnect(disk, at: place)
            addTeardownBlock { try? TestVolume.disconnect(place) }
            let url = place.appendingPathComponent("Designs/\(name)")
            if name != "Bracket.lad" { try FileManager.default.moveItem(at: place.appendingPathComponent("Designs/Bracket.lad"), to: url) }
            fixture.retrySaves()
            try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges }
            XCTAssertNil(state.saveConflict); XCTAssertNil(state.error)
            XCTAssertEqual(state.projectURL.map(ProjectFileOrigin.canonicalURL), ProjectFileOrigin.canonicalURL(url))
            try fixture.assertSaved(at: url, prompt: "Typed without the disk")
            fixture.type("Typed later")
            try await fixture.waitUntil("later changes are saved") { !state.hasUnsavedChanges }
            try fixture.assertSaved(at: url, prompt: "Typed later")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: disk.path), [])
        }
    }

    /// Such as a backup of the whole disk.
    func testAnotherDiskInItsPlaceIsLeftAlone() async throws {
        let disk = try TestVolume.mount("APFS", in: self), other = try TestVolume.mount("APFS", in: self), place = try folder()
        let fixture = try await Fixture(self, in: disk), state = fixture.state
        try FileManager.default.createDirectory(at: other.appendingPathComponent("Designs"), withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: fixture.url, to: other.appendingPathComponent("Designs/Bracket.lad"))
        let backup = try ProjectStore.readArchive(from: fixture.url)
        try TestVolume.disconnect(disk); try TestVolume.disconnect(other)
        try TestVolume.reconnect(other, at: disk)
        addTeardownBlock { try? TestVolume.disconnect(place) }
        fixture.type("Typed here")
        try await fixture.waitUntil("the save fails") { state.retriesSave }
        state.checkForNewerFile()
        try await fixture.waitUntil("another attempt fails") { state.saveRetryDelay > state.saveRetryDelays.lowerBound }
        XCTAssertEqual(state.saveStatus, "Not saved: \(Self.message)")
        XCTAssertEqual(try ProjectStore.readArchive(from: fixture.url), backup)
        try TestVolume.reconnect(disk, at: place)
        try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges }
        try fixture.assertSaved(at: place.appendingPathComponent("Designs/Bracket.lad"), prompt: "Typed here")
        XCTAssertEqual(try ProjectStore.readArchive(from: fixture.url), backup)
    }

    /// Disks that were formatted alike can't be told apart, but by what they hold.
    func testADiskOfTheSameIdentityWithoutTheDesignIsLeftAlone() async throws {
        let disk = try TestVolume.mount(TestVolume.exFAT, in: self), place = try folder()
        let fixture = try await Fixture(self, in: disk), state = fixture.state
        try TestVolume.disconnect(disk)
        fixture.holdSaves()
        let url = try TestVolume.twin(of: disk, in: self).appendingPathComponent("Designs/Bracket.lad")
        try FileManager.default.removeItem(at: url)
        try ProjectStore.write(LADProject(messages: [ChatMessage(role: "user", content: "Make a wheel")], revisions: [], projectID: UUID()), to: url)
        let other = try ProjectStore.readArchive(from: url)
        fixture.type("Typed here")
        try await fixture.waitUntil("the save fails") { state.retriesSave }
        XCTAssertEqual(state.saveStatus, "Not saved: \(Self.message)")
        addTeardownBlock { try? TestVolume.disconnect(place) }
        try TestVolume.reconnect(disk, at: place)
        fixture.retrySaves()
        try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges }
        try fixture.assertSaved(at: place.appendingPathComponent("Designs/Bracket.lad"), prompt: "Typed here")
        XCTAssertEqual(try ProjectStore.readArchive(from: url), other)
    }

    /// The disk still has everything, but a folder that is gone may not.
    func testAnUnchangedDesignIsReportedOnlyWithoutItsFolder() async throws {
        let disk = try TestVolume.mount(TestVolume.exFAT, in: self)
        for place in [disk, try folder()] {
            let fixture = try await Fixture(self, in: place), state = fixture.state
            var project = try ProjectAutosaveStore.readProject(from: fixture.url)
            project.codexSettings = nil // LAD chooses these again.
            if place == disk { try TestVolume.disconnect(disk) }
            else { try FileManager.default.removeItem(at: fixture.url.deletingLastPathComponent()) }
            let saves = state.startedSaves
            state.loadProject(project, from: fixture.url)
            try await fixture.waitUntil("a save was tried") { state.startedSaves > saves && !state.isWorking }
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(state.hasUnsavedChanges, place != disk, state.saveStatus ?? "none")
            XCTAssertEqual(state.saveStatus?.hasPrefix("Not saved: The folder “") ?? false, place != disk, state.saveStatus ?? "none")
        }
    }

    func testAnswersToAConflictSayThatTheDiskIsMissing() async throws {
        let disk = try TestVolume.mount(TestVolume.exFAT, in: self)
        let fixture = try await Fixture(self, in: disk), state = fixture.state
        state.messages.append(ChatMessage(role: "user", content: "Asked here"))
        try fixture.change(fixture.url, request: "Asked elsewhere")
        state.showGrid.toggle()
        try await fixture.waitUntil("the design asks") { state.saveConflict != nil }
        try TestVolume.disconnect(disk)
        for choice in [ProjectSaveConflictPrompt.Choice.overwrite, .keepBoth] {
            do { try await state.resolveSaveConflict(choice); XCTFail("The disk isn't connected") }
            catch { XCTAssertEqual(error.localizedDescription, Self.message) }
        }
        XCTAssertEqual(state.messages.last?.content, "Asked here"); XCTAssertNotNil(state.saveConflict)
        try TestVolume.reconnect(disk)
        try await state.resolveSaveConflict(.overwrite)
        try fixture.assertSaved(at: fixture.url, prompt: "", request: "Asked here")
    }

    private static let message = "The disk “LADTEST” is not connected. Connect it, or save a separate copy."

    private func folder() throws -> URL {
        let url = ProjectFileOrigin.canonicalURL(FileManager.default.temporaryDirectory).appendingPathComponent("LAD-missing-place-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// A design that is open and saved in a folder of its own.
    @MainActor
    private final class Fixture {
        let url: URL
        let state: AppState
        private static let delays = Duration.milliseconds(200)...Duration.milliseconds(400)

        init(_ test: XCTestCase, in place: URL, isDefault: Bool = false) async throws {
            let designs = place.appendingPathComponent("Designs", isDirectory: true)
            try FileManager.default.createDirectory(at: designs, withIntermediateDirectories: false)
            url = designs.appendingPathComponent("Bracket.lad")
            let store = ProjectAutosaveStore(rootDirectory: isDefault ? designs : FileManager.default.temporaryDirectory)
            state = AppState(autosaveStore: store, python: "/nonexistent/python", geometryCache: nil,
                             defaults: TestPreferences(codex: "/nonexistent/codex").defaults)
            state.saveRetryDelays = Self.delays
            try ProjectStore.write(LADProject(messages: [ChatMessage(role: "user", content: "Make a bracket")], revisions: [],
                                              projectID: UUID(), projectName: "Bracket"), to: url)
            state.loadProject(try ProjectAutosaveStore.readProject(from: url), from: url)
            test.addTeardownBlock { @MainActor [state] in state.cancel(); state.newProject() }
            try await waitUntil("the design is open and saved") { !self.state.isWorking && !self.state.hasUnsavedChanges }
        }

        /// Leaves a design that can't be saved alone while its disk is prepared.
        func holdSaves() { state.saveRetryDelays = .seconds(3_600)...(.seconds(3_600)) }
        func retrySaves() { state.saveRetryDelays = Self.delays; state.retrySave(automatically: true) }

        func type(_ text: String) { state.prompt = text; state.showGrid.toggle() }

        func change(_ url: URL, request: String) throws {
            var project = try ProjectStore.read(from: url, caching: false)
            project.messages.append(ChatMessage(role: "user", content: request))
            try ProjectStore.write(project, to: url)
        }

        func assertSaved(at url: URL, prompt: String, request: String = "Make a bracket", line: UInt = #line) throws {
            let saved = try ProjectStore.read(from: url, caching: false)
            XCTAssertEqual(saved.draftPrompt ?? "", prompt, line: line)
            XCTAssertEqual(saved.messages.last?.content, request, line: line)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path).filter { !$0.hasPrefix("._") },
                           [url.lastPathComponent], line: line)
        }

        func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(20)
            while !condition() {
                guard ContinuousClock.now < deadline else {
                    throw LADError.message("Timed out waiting until \(what). Status: \(state.saveStatus ?? "none")")
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }
}
