import AppKit
import XCTest
@testable import LAD

/// What the user reads when a design can't be written: the reason, and never
/// a file inside the design.
final class ProjectSaveFailureTests: XCTestCase {
    private static let full = "The disk is full.", readOnly = "The disk is read-only."
    private static let noFilePermission = "You don’t have permission to change the design’s file."
    private static let noFolderPermission = "You don’t have permission to save in this folder."

    func testAFullDisk() async throws {
        let volume = try TestVolume.mount(TestVolume.hfs, in: self), place = try Place(in: volume)
        _ = try TestVolume.fill(volume)
        await place.assertFailures(inPlace: Self.full, copy: Self.full, replacement: Self.full, new: Self.full)
    }

    func testAReadOnlyDisk() async throws {
        let volume = try TestVolume.mount(TestVolume.hfs, in: self), place = try Place(in: volume)
        try TestVolume.disconnect(volume)
        try TestVolume.reconnect(volume, readOnly: true)
        await place.assertFailures(inPlace: Self.readOnly, copy: Self.readOnly, replacement: Self.readOnly, new: Self.readOnly)
    }

    func testAFileOrFolderThatMayNotChange() async throws {
        guard getuid() != 0 else { throw XCTSkip("Filesystem permission failures need an unprivileged test process.") }
        var place = try Place(self)
        try place.setPermissions(0o555, of: place.design)
        await place.assertFailures(inPlace: Self.noFilePermission, replacement: Self.noFilePermission)
        try place.setPermissions(0o755, of: place.design)

        place = try Place(self)
        for folder in try FileManager.default.subpathsOfDirectory(atPath: place.design.path).map(place.design.appendingPathComponent) where folder.pathExtension.isEmpty {
            try place.setPermissions(0o555, of: folder)
        }
        await place.assertFailures(inPlace: Self.noFilePermission)

        place = try Place(self)
        try place.setPermissions(0o555, of: place.folder)
        await place.assertFailures(copy: Self.noFolderPermission, replacement: Self.noFolderPermission, new: Self.noFolderPermission)

        // Finder's Locked option.
        place = try Place(self)
        XCTAssertEqual(chflags(place.design.path, UInt32(UF_IMMUTABLE)), 0)
        await place.assertFailures(inPlace: "The design’s file is locked.", replacement: "The design’s file is locked.")
        XCTAssertEqual(chflags(place.folder.path, UInt32(UF_IMMUTABLE)), 0)
        await place.assertFailures(copy: "The folder is locked.", new: "The folder is locked.")
        place = try Place(self)
        XCTAssertEqual(chflags(place.folder.path, UInt32(UF_IMMUTABLE)), 0)
        await place.assertFailures(replacement: "The folder is locked.")
    }

    func testAFolderThatIsGone() async throws {
        let place = try Place(self)
        try FileManager.default.removeItem(at: place.folder)
        let missing = "The folder “\(ProjectSaveLocation.displayName(for: place.folder))” is not available. Put it back, or choose another folder."
        await place.assertFailures(copy: missing)
        try Data("A file".utf8).write(to: place.folder)
        await place.assertFailures(copy: missing)
    }

    func testANameTheDiskRefuses() async throws {
        let place = try Place(self), long = place.folder.appendingPathComponent(String(repeating: "n", count: 260) + ".lad")
        await Place.assertFailure("The design name is too long.") { try await place.store.writeCopy(place.changed, to: long) }
    }

    func testAFileThatCouldNotBeRenamed() async throws {
        guard getuid() != 0 else { throw XCTSkip("Filesystem permission failures need an unprivileged test process.") }
        let place = try Place(self)
        try place.setPermissions(0o555, of: place.folder)
        await Place.assertFailure("The design’s file could not be renamed. \(Self.noFolderPermission)") {
            var project = place.changed
            project.projectName = "Renamed"
            _ = try await place.store.write(project: project, projectID: project.projectID!, title: "Design", sequence: 1,
                                            preferredURL: place.design, preferExactName: true)
        }
    }

    /// What no test can bring about, as macOS reports it.
    func testOtherReasons() throws {
        let place = try Place(self)
        func posix(_ code: Int32) -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: "/x/project.json"]) }
        func cocoa(_ code: CocoaError.Code, _ underlying: NSError? = nil) -> NSError {
            var information: [String: Any] = [NSFilePathErrorKey: "/x/project.json", NSLocalizedDescriptionKey: "The file “project.json” couldn’t be saved."]
            information[NSUnderlyingErrorKey] = underlying
            return NSError(domain: NSCocoaErrorDomain, code: code.rawValue, userInfo: information)
        }
        let reasons: [(any Error, String)] = [
            (posix(EDQUOT), "The storage quota on the disk is used up."),
            (posix(ETIMEDOUT), "The disk is not responding."),
            (cocoa(.fileWriteUnknown, posix(ENOTCONN)), "The disk is not responding."),
            (cocoa(.fileWriteUnknown, posix(EIO)), "The disk reported an error."),
            (cocoa(.fileWriteUnknown, cocoa(.fileWriteUnknown, posix(ENOSPC))), Self.full),
            (cocoa(.fileWriteOutOfSpace), Self.full),
            (cocoa(.fileWriteVolumeReadOnly), Self.readOnly),
            (cocoa(.fileWriteInvalidFileName), "The disk does not allow the design’s name."),
            (cocoa(.fileWriteFileExists), "Another file already has this name."),
            (cocoa(.ubiquitousFileUbiquityServerNotAvailable), "iCloud Drive is not available."),
            (cocoa(.ubiquitousFileNotUploadedDueToQuota), "Your iCloud storage is full."),
            (cocoa(.fileWriteUnknown), "The design’s file could not be written."),
            (cocoa(.fileWriteUnknown, posix(EBUSY)), "The design’s file could not be written: Resource busy."),
            (EncodingError.invalidValue(Double.nan, .init(codingPath: [], debugDescription: "volume")), "The design’s file could not be written.")
        ]
        for (error, reason) in reasons {
            XCTAssertEqual(ProjectSaveFailure.describing(error, writing: place.design).localizedDescription, reason, "\(error)")
        }
        XCTAssertEqual(ProjectSaveFailure.describing(cocoa(.fileReadCorruptFile), reading: place.design).localizedDescription, "The design’s file could not be read.")
        XCTAssertEqual(ProjectSaveFailure.describing(posix(EACCES), reading: place.design).localizedDescription, "You don’t have permission to open the design’s file.")

        let conflict = ProjectSaveConflict(file: ProjectFileOrigin(url: place.design, data: Data()))
        XCTAssertEqual(ProjectSaveFailure.describing(conflict, writing: place.design) as? ProjectSaveConflict, conflict)
        XCTAssertTrue(ProjectSaveFailure.describing(ProjectFileMissing(), writing: place.design) is ProjectFileMissing)
        let own = LADError.message("The design is too large to save.")
        XCTAssertEqual(ProjectSaveFailure.describing(own, writing: place.design).localizedDescription, "The design is too large to save.")
        XCTAssertTrue(ProjectSaveFailure.describing(own, writing: place.design) is LADError)
    }

    /// Everywhere the user or an agent hears that a design was not saved.
    @MainActor
    func testEveryPlaceGivesTheReason() async throws {
        // Save panels have no instance to configure in some window-server states.
        guard NSSavePanel.perform(NSSelectorFromString("savePanel"))?.takeUnretainedValue() is NSSavePanel else {
            throw XCTSkip("macOS made no save panel.")
        }
        let volume = try TestVolume.mount(TestVolume.hfs, in: self), place = try Place(in: volume)
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: volume), python: "/nonexistent/python",
                             geometryCache: nil, defaults: TestPreferences(codex: "/nonexistent/codex").defaults)
        addTeardownBlock { @MainActor in state.cancel(); state.newProject() }
        state.saveRetryDelays = .seconds(3_600)...(.seconds(3_600))
        state.loadProject(try ProjectAutosaveStore.readProject(from: place.design), from: place.design)
        state.addInitialRevision()
        state.saveProject()
        try await waitUntil("the design is saved", state) { !state.hasUnsavedChanges }
        let filler = try TestVolume.fill(volume)

        state.messages.append(Place.message)
        state.saveProject()
        try await waitUntil("the save fails", state) { state.retriesSave }
        XCTAssertEqual(state.saveStatus, "Not saved: The disk is full.")
        XCTAssertEqual(state.agentPersistenceStatus["error"] as? String, "Not saved: The disk is full.")

        state.runSaveAsPanel = { _ in volume.appendingPathComponent("Copy.lad") }
        state.saveProject(as: true)
        try await waitUntil("the copy fails", state) { state.error != nil }
        XCTAssertEqual(state.error, "Could not save “Copy”. The disk is full.")

        state.error = nil
        state.runSaveNewPanel = { _ in volume.appendingPathComponent("New.lad") }
        state.saveNewProject()
        try await waitUntil("the new design fails", state) { state.error != nil }
        XCTAssertEqual(state.error, "Could not save the new design. The disk is full.")

        var failures: [String] = [], places = [volume.appendingPathComponent("Rescued.lad")]
        await state.prepareToQuit()
        let quits = await ProjectQuitSave.save(state, chooseAction: { _ in .save }, chooseURL: { _ in places.popLast() },
                                               onFailure: { failures.append($0.localizedDescription) })
        XCTAssertFalse(quits)
        XCTAssertEqual(failures, ["The disk is full."])
        XCTAssertEqual(state.saveStatus, "Not saved: The disk is full.")
        state.continueShowing()

        // Both sides hold a request the other lacks, and there is no room to keep both.
        try FileManager.default.removeItem(at: filler)
        var project = try ProjectStore.read(from: place.design, caching: false)
        project.messages.append(ChatMessage(role: "user", content: "Asked elsewhere"))
        try ProjectStore.write(project, to: place.design)
        state.retrySave()
        try await waitUntil("the design asks", state) { state.saveConflict != nil }
        _ = try TestVolume.fill(volume)
        do {
            try await state.resolveSaveConflict(.keepBoth)
            XCTFail("There is no room for the copy")
        } catch { XCTAssertEqual(error.localizedDescription, "The disk is full.") }
        XCTAssertEqual(state.saveStatus, "Not saved: The disk is full.")
        XCTAssertNotNil(state.saveConflict)
    }

    @MainActor
    private func waitUntil(_ what: String, _ state: AppState, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                throw LADError.message("Timed out waiting until \(what). Status: \(state.saveStatus ?? "none"), error: \(state.error ?? "none")")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// A folder with a design, and a change of it to save.
    private struct Place: Sendable {
        let folder: URL
        let design: URL
        let changed: LADProject
        let store: ProjectAutosaveStore

        /// Long, and too random to compress.
        static let message = ChatMessage(role: "user", content: String((0..<300_000).map { _ in "abcdefghijklmnopqrstuvwxyz".randomElement()! }))

        init(_ test: XCTestCase) throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-save-failure-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            test.addTeardownBlock {
                _ = chflags(folder.path, 0)
                let contents = (try? FileManager.default.subpathsOfDirectory(atPath: folder.path)) ?? []
                for path in [folder.path] + contents.map({ folder.appendingPathComponent($0).path }) {
                    _ = chflags(path, 0); _ = chmod(path, 0o755)
                }
                try? FileManager.default.removeItem(at: folder)
            }
            try self.init(in: folder)
        }

        init(in folder: URL) throws {
            self.folder = folder
            design = folder.appendingPathComponent("Design.lad")
            store = ProjectAutosaveStore(rootDirectory: folder)
            let project = LADProject(messages: [ChatMessage(role: "user", content: "Make a bracket")], revisions: [],
                                     selectedRevisionID: nil, projectID: UUID(), projectName: "Design")
            try ProjectStore.write(project, to: design)
            var changed = try ProjectAutosaveStore.readProject(from: design)
            changed.messages.append(Self.message)
            self.changed = changed
        }

        func setPermissions(_ permissions: Int, of url: URL) throws {
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
        }

        func save() async throws {
            _ = try await store.write(project: changed, projectID: changed.projectID!, title: "Design", sequence: 1, preferredURL: design)
        }

        /// The message of each way to save that fails here.
        func assertFailures(inPlace: String? = nil, copy: String? = nil, replacement: String? = nil, new: String? = nil,
                            file: StaticString = #filePath, line: UInt = #line) async {
            var another = changed
            another.projectID = UUID(); another.projectName = "Another"; another.fileOrigin = nil
            if let inPlace {
                await Self.assertFailure(inPlace, file: file, line: line) {
                    var changed = changed
                    changed.showGrid = false
                    _ = try await store.write(project: changed, projectID: changed.projectID!, title: "Design", sequence: 2, preferredURL: design)
                }
            }
            if let copy { await Self.assertFailure(copy, file: file, line: line) { [another] in try await store.writeCopy(another, to: folder.appendingPathComponent("Copy.lad")) } }
            if let replacement { await Self.assertFailure(replacement, file: file, line: line) { [another] in try await store.writeCopy(another, to: design) } }
            if let new {
                await Self.assertFailure(new, file: file, line: line) { [another] in
                    _ = try await store.write(project: another, projectID: another.projectID!, title: "Design", sequence: 1)
                }
            }
        }

        static func assertFailure(_ message: String, file: StaticString = #filePath, line: UInt = #line, _ save: () async throws -> Void) async {
            do {
                try await save()
                XCTFail("Nothing can be saved here", file: file, line: line)
            } catch { XCTAssertEqual(error.localizedDescription, message, file: file, line: line) }
        }
    }
}
