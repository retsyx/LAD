import Foundation
import os
import XCTest
@testable import LAD

final class ProjectAutosaveStoreTests: XCTestCase {
    private func folder() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-autosave-tests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func makeProject() -> LADProject {
        let revision = ProjectRevision(model: .bracket)
        return LADProject(messages: [ChatMessage(role: "user", content: "Design a bracket")], revisions: [revision], selectedRevisionID: revision.id)
    }

    func testTitleChangesRenameOneProjectWithoutLosingHistory() async throws {
        let root = try folder().appendingPathComponent("LAD", isDirectory: true)
        let store = ProjectAutosaveStore(rootDirectory: root)
        let id = UUID()
        var project = makeProject()
        let first = try await store.write(project: project, projectID: id, title: "Bracket / with: slots", sequence: 1)
        XCTAssertEqual(first.lastPathComponent, "Bracket with slots.lad")
        XCTAssertEqual(try first.resourceValues(forKeys: [.isDirectoryKey]).isDirectory, true)
        XCTAssertEqual(try ProjectStore.read(from: first).projectID, id)

        project.messages.append(ChatMessage(role: "assistant", content: "I’ll add the slots and check their spacing.", phase: "commentary"))
        project.messages.append(ChatMessage(role: "assistant", content: "Model ready. Added slots.", phase: "final_answer"))
        let parts = [PartNode(id: "bracket", name: "Bracket", solidIndices: [], children: [
            PartNode(id: "body", name: "Body", solidIndices: [0])])]
        var layout = PartLayout(nodes: parts)
        try layout.setExpanded(false, for: "bracket")
        let revision = ProjectRevision(model: .bracket, partLayout: layout, hiddenSolids: [0], parts: parts)
        project.revisions.append(revision)
        project.selectedRevisionID = revision.id
        let renamed = try await store.write(project: project, projectID: id, title: "Slotted bracket", sequence: 2, preferredURL: first)
        XCTAssertEqual(renamed.lastPathComponent, "Slotted bracket.lad")
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertEqual(try renamed.resourceValues(forKeys: [.isDirectoryKey]).isDirectory, true)
        let restored = try ProjectStore.read(from: renamed)
        XCTAssertEqual(restored.messages, project.messages)
        XCTAssertEqual(restored.revisions.map(\.id), project.revisions.map(\.id))
        XCTAssertEqual(restored.selectedRevisionID, revision.id)
        XCTAssertEqual(restored.revisions.last?.partLayout, layout)
        XCTAssertEqual(restored.revisions.last?.hiddenSolids, [0])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Slotted bracket.lad"])
    }

    func testAFirstSaveThatFailsLeavesItsNameFree() async throws {
        let root = try folder().appendingPathComponent("LAD", isDirectory: true)
        let store = ProjectAutosaveStore(rootDirectory: root), id = UUID()
        var unsaved = makeProject()
        unsaved.selectedRevisionID = UUID() // Refused as a full disk refuses any.
        for attempt in 1...3 {
            do {
                _ = try await store.write(project: unsaved, projectID: id, title: "Pump", sequence: attempt)
                XCTFail("The design is not valid")
            } catch {}
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        }
        let url = try await store.write(project: makeProject(), projectID: id, title: "Pump", sequence: 4)
        XCTAssertEqual(url.lastPathComponent, "Pump.lad")

        // Also when some of its files were written.
        struct Interrupted: Error {}
        let other = root.appendingPathComponent("Other.lad", isDirectory: true)
        XCTAssertThrowsError(try ProjectPackage.write(makeProject(), to: other, beforePublication: { throw Interrupted() }))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Pump.lad"])
    }

    func testSameTitlesAndForeignPreferredFilesNeverOverwriteAnotherProject() async throws {
        let root = try folder().appendingPathComponent("LAD", isDirectory: true)
        let store = ProjectAutosaveStore(rootDirectory: root)
        let firstID = UUID(), secondID = UUID()
        let first = try await store.write(project: makeProject(), projectID: firstID, title: "Case", sequence: 1)
        let firstBytes = try ProjectStore.readArchive(from: first)
        let second = try await store.write(project: makeProject(), projectID: secondID, title: "Case", sequence: 2, preferredURL: first)
        XCTAssertEqual(second.lastPathComponent, "Case (2).lad")
        XCTAssertEqual(try ProjectStore.readArchive(from: first), firstBytes)
        XCTAssertEqual(try ProjectStore.read(from: second).projectID, secondID)
        let freshStore = ProjectAutosaveStore(rootDirectory: root)
        let updated = try await freshStore.write(project: try ProjectStore.read(from: second), projectID: secondID, title: "Case", sequence: 3, preferredURL: second)
        XCTAssertEqual(updated, second)
        XCTAssertEqual(try ProjectStore.readArchive(from: first), firstBytes)
    }

    func testUnknownFilesAndOutsidePreferredLocationsArePreserved() async throws {
        let parent = try folder()
        let root = parent.appendingPathComponent("LAD", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let foreign = root.appendingPathComponent("Case.lad")
        let outside = parent.appendingPathComponent("Existing.lad")
        let sentinel = Data("not a LAD project; do not overwrite".utf8)
        try sentinel.write(to: foreign)
        try sentinel.write(to: outside)
        let store = ProjectAutosaveStore(rootDirectory: root)
        let result = try await store.write(project: makeProject(), projectID: UUID(), title: "Case", sequence: 1, preferredURL: outside)
        XCTAssertEqual(result.lastPathComponent, "Case (2).lad")
        XCTAssertEqual(try Data(contentsOf: foreign), sentinel)
        XCTAssertEqual(try Data(contentsOf: outside), sentinel)
    }

    /// What takes a design's name need not be a design.
    func testAnItemThatCannotBeReadKeepsItsName() async throws {
        let manager = FileManager.default
        let items: [(String, (URL) throws -> Void)] = [
            ("locked", { url in
                try ProjectStore.write(self.makeProject(), to: url)
                chmod(url.appendingPathComponent("project.json").path, 0)
            }),
            ("too large", { url in
                try ProjectStore.write(self.makeProject(), to: url)
                XCTAssertEqual(truncate(url.appendingPathComponent("project.json").path, off_t(ProjectPackage.maximumRootBytes) + 1), 0)
            }),
            ("closed", { url in try ProjectStore.write(self.makeProject(), to: url); chmod(url.path, 0) }),
            ("empty", { url in try manager.createDirectory(at: url, withIntermediateDirectories: false) }),
            ("link", { url in try manager.createSymbolicLink(atPath: url.path, withDestinationPath: "/nonexistent/Case.lad") })
        ]
        func state(_ url: URL) -> [String] {
            [url, url.appendingPathComponent("project.json")].map { item in
                var information = stat()
                guard lstat(item.path, &information) == 0 else { return "none" }
                return "\(information.st_ino) \(information.st_mode) \(information.st_size) \(information.st_mtimespec.tv_sec)"
            }
        }
        for (name, make) in items {
            let root = try folder(), store = ProjectAutosaveStore(rootDirectory: root), taken = root.appendingPathComponent("Case.lad")
            try make(taken)
            addTeardownBlock { chmod(taken.path, 0o755) }
            let before = state(taken)
            do {
                let first = try await store.write(project: makeProject(), projectID: UUID(), title: "Case", sequence: 1)
                XCTAssertEqual(first.lastPathComponent, "Case (2).lad", name)
                var project = makeProject(), id = UUID()
                project.projectName = "Case"
                let named = try await store.write(project: project, projectID: id, title: "Case", sequence: 2, preferExactName: true)
                XCTAssertEqual(named.lastPathComponent, "Case (3).lad", name)
                id = UUID(); project.projectName = "Lid"
                let lid = try await store.write(project: project, projectID: id, title: "Lid", sequence: 3)
                project.projectName = "Case"
                let renamed = try await store.write(project: project, projectID: id, title: "Case", sequence: 4, preferredURL: lid, preferExactName: true)
                XCTAssertEqual(renamed.lastPathComponent, "Case (4).lad", name)
                XCTAssertEqual(try ProjectStore.projectID(at: renamed), id, name)
            } catch { XCTFail("\(name): \(error.localizedDescription)") }
            XCTAssertEqual(state(taken), before, name)
        }
    }

    func testADesignsOwnFileThatCannotBeReadIsNotTakenForAnother() async throws {
        let root = try folder(), store = ProjectAutosaveStore(rootDirectory: root), id = UUID()
        var project = makeProject()
        let url = try await store.write(project: project, projectID: id, title: "Case", sequence: 1)
        let manifest = url.appendingPathComponent("project.json"), saved = try Data(contentsOf: manifest)
        project.draftPrompt = "Typed here"
        for (sequence, writer) in [store, ProjectAutosaveStore(rootDirectory: root)].enumerated() {
            var opened = project
            opened.fileOrigin = ProjectFileOrigin(url: url, data: saved)
            XCTAssertEqual(truncate(manifest.path, off_t(ProjectPackage.maximumRootBytes) + 1), 0)
            do {
                _ = try await writer.write(project: opened, projectID: id, title: "Case", sequence: sequence + 2, preferredURL: url)
                XCTFail("The file can't be read")
            } catch { XCTAssertTrue(error is ProjectFileMissing, "\(error)") }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Case.lad"])
            try saved.write(to: manifest)
            let again = try await writer.write(project: opened, projectID: id, title: "Case", sequence: sequence + 4, preferredURL: url)
            XCTAssertEqual(again, url)
            XCTAssertEqual(try ProjectStore.read(from: url, caching: false).draftPrompt, "Typed here")
            try saved.write(to: manifest)
        }
    }

    func testStaleAutosaveCannotRenameOrReplaceNewerProject() async throws {
        let root = try folder().appendingPathComponent("LAD", isDirectory: true)
        let store = ProjectAutosaveStore(rootDirectory: root)
        let id = UUID()
        let older = makeProject()
        var newer = older
        newer.messages.append(ChatMessage(role: "user", content: "Make it wider"))
        let saved = try await store.write(project: newer, projectID: id, title: "Wide bracket", sequence: 10)
        let bytes = try ProjectStore.readArchive(from: saved)
        let stale = try await store.write(project: older, projectID: id, title: "Old title", sequence: 9)
        XCTAssertEqual(stale, saved)
        XCTAssertEqual(try ProjectStore.readArchive(from: saved), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Old title.lad").path))
    }

    /// "2.5 mm" is not "2 5 mm".
    func testFilenamesKeepThePunctuationOfTheirTitles() async throws {
        let root = try folder(), store = ProjectAutosaveStore(rootDirectory: root)
        for (title, expected) in [
            ("Bracket 2.5mm", "Bracket 2.5mm"), ("Bracket v2.1 [USB-C], “rev #3” + 50% & more!", "Bracket v2.1 [USB-C], “rev #3” + 50% & more!"),
            ("Ø8 × 1.25 “knob” – 45° / left", "Ø8 × 1.25 “knob” – 45° left"), ("What? \"A|B\" <C> * D\\E", "What? \"A|B\" <C> * D\\E"),
            (" 1/2\"  plate:\n\tslotted ", "1 2\" plate slotted"), (".5 mm shim", "0.5 mm shim"), ("..hidden", "hidden"), ("Rev 2.", "Rev 2."),
            ("Bracket.lad", "Bracket"), ("Lid.step", "Lid.step"), ("Gehäuse", "Gehäuse"), ("Geha\u{308}use 2", "Gehäuse 2"),
            ("نمی\u{200C}خواهم", "نمی\u{200C}خواهم"), ("👩‍🔧 jig", "👩‍🔧 jig"), ("", "Untitled design"), (" / ", "Untitled design"), ("...", "Untitled design"),
            (String(repeating: "x", count: 99) + ". The rest", String(repeating: "x", count: 99) + "."),
            (String(repeating: "x", count: 99) + " and the rest", String(repeating: "x", count: 99)),
        ] {
            let file = try await store.write(project: makeProject(), projectID: UUID(), title: title, sequence: 1)
            // File URLs spell accented characters as two.
            let name = file.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping
            XCTAssertEqual(Array(name.utf8), Array(expected.utf8), "\(title): \(name)")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["\(name).lad"])
            XCTAssertTrue(ProjectAutosaveStore.isNamed(file, after: ProjectAutosaveStore.filenameStem(title)), title)
            XCTAssertEqual(try ProjectNaming.userName(name), name)
            try FileManager.default.removeItem(at: file)
        }
    }

    func testUnicodeTitlesFitActualFilesystemFilenameByteLimit() async throws {
        let root = try folder().appendingPathComponent("LAD", isDirectory: true)
        let store = ProjectAutosaveStore(rootDirectory: root)
        let title = String(repeating: "机械设计", count: 40)
        let first = try await store.write(project: makeProject(), projectID: UUID(), title: title, sequence: 1)
        let second = try await store.write(project: makeProject(), projectID: UUID(), title: title, sequence: 1)
        XCTAssertLessThanOrEqual(first.lastPathComponent.utf8.count, 255)
        XCTAssertLessThanOrEqual(second.lastPathComponent.utf8.count, 255)
        XCTAssertTrue(title.hasPrefix(first.deletingPathExtension().lastPathComponent))
        XCTAssertTrue(second.deletingPathExtension().lastPathComponent.hasSuffix(" (2)"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }

    func testMissingCloudParentAndInvalidDirectoryFailWithoutCreatingFakeCloudDrive() async throws {
        let parent = try folder()
        let missing = parent.appendingPathComponent("Missing CloudDocs/LAD", isDirectory: true)
        let store = ProjectAutosaveStore(rootDirectory: missing)
        do {
            _ = try await store.write(project: makeProject(), projectID: UUID(), title: "Case", sequence: 1)
            XCTFail("A missing cloud parent must not be created as an ordinary local directory")
        } catch { XCTAssertTrue(error is ProjectUnavailable) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.deletingLastPathComponent().path))
        let invalidRoot = parent.appendingPathComponent("LAD")
        let original = Data("existing user file".utf8)
        try original.write(to: invalidRoot)
        let invalidStore = ProjectAutosaveStore(rootDirectory: invalidRoot)
        do {
            _ = try await invalidStore.write(project: makeProject(), projectID: UUID(), title: "Case", sequence: 1)
            XCTFail("A regular file must not become the project directory")
        } catch { XCTAssertTrue(error.localizedDescription.contains("directory")) }
        XCTAssertEqual(try Data(contentsOf: invalidRoot), original)
    }

    func testWithNoDesignRecordedTheNewestThatCanBeReadOpens() async throws {
        let root = try folder(), manager = FileManager.default
        func save(_ name: String, age: TimeInterval, _ change: (URL) throws -> Void = { _ in }) throws {
            let url = root.appendingPathComponent(name)
            var project = makeProject()
            project.projectID = UUID()
            try ProjectStore.write(project, to: url)
            try change(url)
            try manager.setAttributes([.modificationDate: Date.now - age], ofItemAtPath: url.path)
        }
        try save("Older.lad", age: 600)
        try save("Newest.lad", age: 500)
        try save("Damaged.lad", age: 400) { try Data("{".utf8).write(to: $0.appendingPathComponent("project.json")) }
        try save("Locked.lad", age: 300) { chmod($0.appendingPathComponent("project.json").path, 0) }
        try save("Incomplete.lad", age: 200) { url in
            let file = try XCTUnwrap(manager.contentsOfDirectory(at: url.appendingPathComponent("conversation"), includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix("messages-") })
            try manager.removeItem(at: file)
        }
        try save("Closed.lad", age: 100) { chmod($0.path, 0) }
        addTeardownBlock { chmod(root.appendingPathComponent("Closed.lad").path, 0o755) }

        var restored = try await ProjectAutosaveStore(rootDirectory: root).restoreRecent(preferredURL: nil, projectID: nil)
        XCTAssertEqual(restored?.url.lastPathComponent, "Newest.lad")
        for name in ["Newest.lad", "Older.lad"] { try manager.removeItem(at: root.appendingPathComponent(name)) }
        restored = try await ProjectAutosaveStore(rootDirectory: root).restoreRecent(preferredURL: nil, projectID: nil)
        XCTAssertNil(restored, "A new design starts")
        restored = try await ProjectAutosaveStore(rootDirectory: root.appendingPathComponent("Missing/LAD")).restoreRecent(preferredURL: nil, projectID: nil)
        XCTAssertNil(restored)
        // A recorded design is never exchanged for another one.
        do { _ = try await ProjectAutosaveStore(rootDirectory: root).restoreRecent(preferredURL: nil, projectID: UUID()); XCTFail("It isn't there") }
        catch { XCTAssertTrue(error is ProjectUnavailable) }
    }

    /// As a design that iCloud is still delivering, whose reader waits.
    func testADesignThatDoesNotArriveIsNotWaitedForForever() async throws {
        let root = try folder(), store = ProjectAutosaveStore(rootDirectory: root, readingLimit: 0.3)
        let readable = root.appendingPathComponent("Readable.lad"), arriving = root.appendingPathComponent("Arriving.lad")
        try ProjectStore.write(makeProject(), to: readable)
        try ProjectStore.write(makeProject(), to: arriving)
        try FileManager.default.setAttributes([.modificationDate: Date.now - 600], ofItemAtPath: readable.path)
        let isHeld = expectation(description: "The file is held"), arrives = DispatchSemaphore(value: 0)
        let isFree = expectation(description: "The file is free")
        DispatchQueue.global().async {
            NSFileCoordinator().coordinate(writingItemAt: arriving, options: .forReplacing, error: nil) { _ in isHeld.fulfill(); arrives.wait() }
            isFree.fulfill()
        }
        await fulfillment(of: [isHeld], timeout: 10)
        let restored = Task { try await store.restoreRecent(preferredURL: nil, projectID: nil)?.url.lastPathComponent }
        let limit = Task { try await Task.sleep(for: .seconds(20)); arrives.signal() }
        let name = try await restored.value
        limit.cancel(); arrives.signal()
        await fulfillment(of: [isFree], timeout: 10)
        XCTAssertEqual(name, "Readable.lad")
    }

    func testExternalChangesToSameProjectAreNotSilentlyOverwritten() async throws {
        let root = try folder().appendingPathComponent("LAD", isDirectory: true)
        let store = ProjectAutosaveStore(rootDirectory: root)
        let id = UUID()
        let initial = makeProject()
        let url = try await store.write(project: initial, projectID: id, title: "Case", sequence: 1)
        var remote = try ProjectStore.read(from: url)
        remote.messages.append(ChatMessage(role: "user", content: "A change from another Mac"))
        try ProjectStore.write(remote, to: url)
        let remoteBytes = try ProjectStore.readArchive(from: url)
        do {
            _ = try await store.write(project: initial, projectID: id, title: "Case", sequence: 2)
            XCTFail("An unmerged remote edit must not be overwritten")
        } catch { XCTAssertTrue(error is ProjectSaveConflict) }
        XCTAssertEqual(try ProjectStore.readArchive(from: url), remoteBytes)
    }

    /// Not every program waits for its turn to write a file. One that writes
    /// in the middle of a save here must not go unnoticed.
    func testAChangeMadeInTheMiddleOfASaveIsFoundAndNeverOverwritten() async throws {
        for step in [ProjectAutosaveStore.SaveStep.checked, .published] {
            let root = try folder().appendingPathComponent("LAD", isDirectory: true), id = UUID()
            let change = OSAllocatedUnfairLock<LADProject?>(initialState: nil)
            let store = ProjectAutosaveStore(rootDirectory: root, didReach: { reached, url in
                guard reached == step, let changed = change.withLock({ project in defer { project = nil }; return project }) else { return }
                do { try ProjectStore.write(changed, to: url) } catch { XCTFail("\(error)") }
            })
            var project = makeProject()
            let url = try await store.write(project: project, projectID: id, title: "Case", sequence: 1)
            var remote = try ProjectStore.read(from: url)
            remote.messages.append(ChatMessage(role: "user", content: "Asked elsewhere"))
            change.withLock { [remote] in $0 = remote }
            project.draftPrompt = "Typed here"

            do {
                _ = try await store.write(project: project, projectID: id, title: "Case", sequence: 2)
                XCTAssertEqual(step, .published, "The change came before this save")
            } catch { XCTAssertTrue(error is ProjectSaveConflict && step == .checked, "\(step): \(error)") }
            XCTAssertEqual(try ProjectStore.read(from: url).messages.last?.content, "Asked elsewhere", "\(step)")

            XCTAssertTrue(store.hasUncheckedFile(projectID: id), "\(step)")
            do {
                _ = try await store.write(project: project, projectID: id, title: "Case", sequence: 3)
                XCTFail("\(step): The change must not be overwritten")
            } catch { XCTAssertTrue(error is ProjectSaveConflict, "\(step): \(error)") }
            guard case .newer(let newer) = try await store.checkFile(projectID: id, origin: nil, at: url, savedSequence: 2) else {
                XCTFail("\(step): The change was not found"); continue
            }
            XCTAssertEqual(newer.project.messages.last?.content, "Asked elsewhere")
        }
    }

    func testRestoreFindsRenamedProjectByIdentityAndDoesNotSelectAnotherProject() async throws {
        let root = try folder().appendingPathComponent("LAD", isDirectory: true)
        let store = ProjectAutosaveStore(rootDirectory: root)
        let id = UUID()
        let original = try await store.write(project: makeProject(), projectID: id, title: "Case", sequence: 1)
        let moved = root.appendingPathComponent("Renamed elsewhere.lad")
        try FileManager.default.moveItem(at: original, to: moved)
        _ = try await store.write(project: makeProject(), projectID: UUID(), title: "Other design", sequence: 2)
        let reopened = ProjectAutosaveStore(rootDirectory: root)
        let restored = try await reopened.restoreRecent(preferredURL: original, projectID: id)
        XCTAssertEqual(restored.map { ProjectFileOrigin.canonicalURL($0.url) }, ProjectFileOrigin.canonicalURL(moved))
        XCTAssertEqual(restored?.project.projectID, id)
        do {
            _ = try await reopened.restoreRecent(preferredURL: nil, projectID: UUID())
            XCTFail("A missing identity must not silently restore another project")
        } catch { XCTAssertTrue(error.localizedDescription.contains("could not be found")) }
    }

    func testNewestCloudProjectCanBeRestoredWithoutLocalMetadata() async throws {
        let root = try folder().appendingPathComponent("LAD", isDirectory: true)
        let store = ProjectAutosaveStore(rootDirectory: root)
        let older = try await store.write(project: makeProject(), projectID: UUID(), title: "Older", sequence: 1)
        let latestID = UUID()
        let latest = try await store.write(project: makeProject(), projectID: latestID, title: "Latest", sequence: 1)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: older.path)
        let fresh = ProjectAutosaveStore(rootDirectory: root)
        let restored = try await fresh.restoreRecent(preferredURL: nil, projectID: nil)
        XCTAssertEqual(restored.map { ProjectFileOrigin.canonicalURL($0.url) }, ProjectFileOrigin.canonicalURL(latest))
        XCTAssertEqual(restored?.project.projectID, latestID)
        XCTAssertEqual(try ProjectAutosaveStore.readProject(from: latest).projectID, latestID)
    }

    func testExplicitCopyUsesSameWriterAndLeavesAutosaveAbleToContinue() async throws {
        let parent = try folder()
        let store = ProjectAutosaveStore(rootDirectory: parent.appendingPathComponent("LAD", isDirectory: true))
        let id = UUID()
        let url = try await store.write(project: makeProject(), projectID: id, title: "Case", sequence: 1)
        var project = try ProjectStore.read(from: url)
        project.messages.append(ChatMessage(role: "user", content: "Add a cable opening"))
        try await store.writeCopy(project, to: url)
        let saved = try await store.write(project: project, projectID: id, title: "Case", sequence: 2, preferredURL: url)
        XCTAssertEqual(saved, url)
        let copy = parent.appendingPathComponent("Portable copy.lad")
        try await store.writeCopy(project, to: copy)
        XCTAssertEqual(copy.pathExtension, "lad")
        XCTAssertEqual(try copy.resourceValues(forKeys: [.isDirectoryKey]).isDirectory, true)
        XCTAssertEqual(try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory, true)
        XCTAssertEqual(try ProjectStore.read(from: copy).messages, project.messages)
        XCTAssertEqual(try ProjectStore.read(from: url).messages, project.messages)
    }

    func testUserRenamePreservesExactFilenameAndCompleteProjectAcrossLaterGeneratedTitles() async throws {
        let root = try folder().appendingPathComponent("LAD", isDirectory: true)
        let store = ProjectAutosaveStore(rootDirectory: root)
        let id = UUID()
        var project = makeProject()
        project.codexSettings = CodexProjectSettings(model: "design-model", reasoningEffort: "ultra", reasoningByModel: ["design-model": "ultra"])
        let parts = [PartNode(id: "case", name: "Case", solidIndices: [], children: [PartNode(id: "shell", name: "Shell", solidIndices: [0])])]
        project.revisions[0].parts = parts
        project.revisions[0].partLayout = PartLayout(nodes: parts, collapsedNodeIDs: ["case"])
        project.revisions[0].hiddenSolids = [0]
        let original = try await store.write(project: project, projectID: id, title: "Generated title", sequence: 1)
        project.projectName = try ProjectNaming.userName("PCB case — v2.1 [USB-C].lad")
        let renamed = try await store.write(project: project, projectID: id, title: "Generated title", sequence: 2, preferredURL: original)
        XCTAssertEqual(renamed.lastPathComponent, "PCB case — v2.1 [USB-C].lad")
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        let reopened = try ProjectStore.read(from: renamed)
        XCTAssertEqual(reopened.projectID, id)
        XCTAssertEqual(reopened.projectName, project.projectName)
        XCTAssertEqual(reopened.messages, project.messages)
        XCTAssertEqual(reopened.revisions.map(\.id), project.revisions.map(\.id))
        XCTAssertEqual(reopened.revisions.map(\.model), project.revisions.map(\.model))
        XCTAssertEqual(reopened.revisions.map(\.partLayout), project.revisions.map(\.partLayout))
        XCTAssertEqual(reopened.revisions.map(\.hiddenSolids), project.revisions.map(\.hiddenSolids))
        XCTAssertEqual(reopened.codexSettings, project.codexSettings)
        XCTAssertEqual(try renamed.resourceValues(forKeys: [.isDirectoryKey]).isDirectory, true)

        let freshStore = ProjectAutosaveStore(rootDirectory: root)
        let restored = try await freshStore.restoreRecent(preferredURL: original, projectID: id)
        XCTAssertEqual(restored.map { ProjectFileOrigin.canonicalURL($0.url) }, ProjectFileOrigin.canonicalURL(renamed))
        var refined = try XCTUnwrap(restored?.project)
        var newModel = ModelSpec.bracket
        newModel.title = "A later Codex design title"
        let newRevision = ProjectRevision(model: newModel)
        refined.revisions.append(newRevision)
        refined.selectedRevisionID = newRevision.id
        let next = try await freshStore.write(project: refined, projectID: id, title: newModel.title, sequence: 3, preferredURL: renamed)
        XCTAssertEqual(ProjectFileOrigin.canonicalURL(next), ProjectFileOrigin.canonicalURL(renamed), "A later generated title must not undo a manual project name")
        XCTAssertEqual(try ProjectStore.read(from: next).revisions.count, 2)
    }

    func testUserRenameCollisionKeepsOtherProjectAndStableSuffix() async throws {
        let root = try folder().appendingPathComponent("LAD", isDirectory: true)
        let store = ProjectAutosaveStore(rootDirectory: root)
        var first = makeProject()
        first.projectName = "Case v2.1"
        let firstURL = try await store.write(project: first, projectID: UUID(), title: "ignored", sequence: 1)
        let firstBytes = try ProjectStore.readArchive(from: firstURL)
        let id = UUID()
        var second = makeProject()
        let old = try await store.write(project: second, projectID: id, title: "Other project", sequence: 1)
        second.projectName = first.projectName
        let renamed = try await store.write(project: second, projectID: id, title: "ignored", sequence: 2, preferredURL: old)
        XCTAssertEqual(renamed.lastPathComponent, "Case v2.1 (2).lad")
        XCTAssertEqual(try ProjectStore.readArchive(from: firstURL), firstBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        try FileManager.default.removeItem(at: firstURL)
        let next = try await store.write(project: second, projectID: id, title: "ignored", sequence: 3, preferredURL: renamed)
        XCTAssertEqual(next, renamed, "Removing another project must not change this file's collision suffix")
    }

    func testUserCanChangeOnlyFilenameCaseWithoutCreatingDuplicateProject() async throws {
        let root = try folder().appendingPathComponent("LAD", isDirectory: true)
        let store = ProjectAutosaveStore(rootDirectory: root)
        let id = UUID()
        var project = makeProject()
        project.projectName = "Enclosure"
        let original = try await store.write(project: project, projectID: id, title: "ignored", sequence: 1)
        project.projectName = "ENCLOSURE"
        let renamed = try await store.write(project: project, projectID: id, title: "ignored", sequence: 2, preferredURL: original)
        XCTAssertEqual(renamed.lastPathComponent, "ENCLOSURE.lad")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["ENCLOSURE.lad"])
        XCTAssertEqual(try ProjectStore.read(from: renamed).projectName, "ENCLOSURE")
        XCTAssertEqual(try ProjectStore.read(from: renamed).projectID, id)
        XCTAssertEqual(try ProjectStore.read(from: renamed).messages, project.messages)
    }

    func testCaseOnlyRenameRetainsAnExistingCollisionSuffix() async throws {
        let root = try folder().appendingPathComponent("LAD", isDirectory: true)
        let store = ProjectAutosaveStore(rootDirectory: root)
        let first = try await store.write(project: makeProject(), projectID: UUID(), title: "Case", sequence: 1)
        let id = UUID()
        var project = makeProject()
        let original = try await store.write(project: project, projectID: id, title: "Case", sequence: 1)
        XCTAssertEqual(original.lastPathComponent, "Case (2).lad")
        try FileManager.default.removeItem(at: first)
        project.projectName = "case"
        let renamed = try await store.write(project: project, projectID: id, title: "ignored", sequence: 2, preferredURL: original)
        XCTAssertEqual(renamed.lastPathComponent, "case (2).lad")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["case (2).lad"])
    }

    func testStaleAutosaveDoesNotUndoExplicitRenameOrRestoreOldFilename() async throws {
        let root = try folder().appendingPathComponent("LAD", isDirectory: true)
        let store = ProjectAutosaveStore(rootDirectory: root)
        let id = UUID()
        let older = makeProject()
        let original = try await store.write(project: older, projectID: id, title: "Automatic name", sequence: 1)
        var renamedProject = older
        renamedProject.projectName = "Chosen name"
        let renamed = try await store.write(project: renamedProject, projectID: id, title: "ignored", sequence: 3, preferredURL: original)
        let renamedBytes = try ProjectStore.readArchive(from: renamed)
        let stale = try await store.write(project: older, projectID: id, title: "Automatic name", sequence: 2, preferredURL: original)
        XCTAssertEqual(stale, renamed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertEqual(try ProjectStore.readArchive(from: renamed), renamedBytes)
    }

    func testExplicitRenameCanReclaimFreeBaseWhileOrdinaryAutosaveRetainsSuffix() async throws {
        let root = try folder().appendingPathComponent("LAD", isDirectory: true)
        let store = ProjectAutosaveStore(rootDirectory: root)
        let occupied = try await store.write(project: makeProject(), projectID: UUID(), title: "Case", sequence: 1)
        let occupiedBytes = try ProjectStore.readArchive(from: occupied)
        let id = UUID()
        var project = makeProject()
        project.projectName = "Case"
        let suffixed = try await store.write(project: project, projectID: id, title: "ignored", sequence: 1)
        XCTAssertEqual(suffixed.lastPathComponent, "Case (2).lad")
        let blocked = try await store.write(project: project, projectID: id, title: "ignored", sequence: 2,
                                            preferredURL: suffixed, preferExactName: true)
        XCTAssertEqual(blocked, suffixed)
        XCTAssertEqual(try ProjectStore.readArchive(from: occupied), occupiedBytes, "Explicit rename must not overwrite an occupied exact name")

        try FileManager.default.removeItem(at: occupied)
        let autosaved = try await store.write(project: project, projectID: id, title: "ignored", sequence: 3, preferredURL: suffixed)
        XCTAssertEqual(autosaved, suffixed)
        let renamed = try await store.write(project: project, projectID: id, title: "ignored", sequence: 4,
                                            preferredURL: suffixed, preferExactName: true)
        XCTAssertEqual(renamed.lastPathComponent, "Case.lad")
        XCTAssertFalse(FileManager.default.fileExists(atPath: suffixed.path))
        XCTAssertEqual(try ProjectStore.read(from: renamed).projectID, id)
        XCTAssertEqual(try ProjectStore.read(from: renamed).projectName, "Case")
        XCTAssertEqual(try ProjectStore.read(from: renamed).messages, project.messages)
    }

    func testUnpublishedPackageFilesDoNotChangeTheAutosaveBaseline() async throws {
        let root = try folder().appendingPathComponent("LAD", isDirectory: true)
        let store = ProjectAutosaveStore(rootDirectory: root)
        let id = UUID()
        var project = makeProject()
        let url = try await store.write(project: project, projectID: id, title: "Case", sequence: 1)
        let manifest = try ProjectStore.readArchive(from: url)
        // A failed preparation can leave files without publishing a new root.
        // That must not masquerade as another writer's committed design.
        try Data("uncommitted".utf8).write(to: url.appendingPathComponent("unpublished.tmp"))
        XCTAssertEqual(try ProjectStore.readArchive(from: url), manifest)
        project.draftPrompt = "A local edit after an unpublished file appeared"

        let saved = try await store.write(project: project, projectID: id, title: "Case", sequence: 2)
        XCTAssertEqual(saved, url)
        XCTAssertEqual(try ProjectStore.read(from: url).draftPrompt, project.draftPrompt)
    }

    func testExplicitCopyReplacesADifferentPackageAsOneCompleteDesign() async throws {
        let root = try folder()
        let store = ProjectAutosaveStore(rootDirectory: root)
        var first = makeProject()
        first.projectID = UUID()
        first.draftPrompt = "Old destination state"
        let destination = root.appendingPathComponent("Copy.lad")
        try ProjectStore.write(first, to: destination)
        var replacement = makeProject()
        replacement.projectID = UUID()
        replacement.messages.append(ChatMessage(role: "user", content: "Replacement history"))

        let origin = try await store.writeCopy(replacement, to: destination)
        let restored = try ProjectStore.read(from: destination)
        XCTAssertEqual(restored.projectID, replacement.projectID)
        XCTAssertEqual(restored.messages, replacement.messages)
        XCTAssertNil(restored.draftPrompt)
        XCTAssertEqual(origin.sha256, ProjectFileOrigin(url: destination, data: try ProjectStore.readArchive(from: destination)).sha256)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Copy.lad"])
    }

    func testDeletedManifestCannotBeSilentlyRecreatedByAnExistingWriter() async throws {
        let root = try folder()
        let store = ProjectAutosaveStore(rootDirectory: root)
        let project = makeProject(), id = UUID()
        let url = try await store.write(project: project, projectID: id, title: "Case", sequence: 1)
        try FileManager.default.removeItem(at: url.appendingPathComponent("project.json"))

        do {
            _ = try await store.write(project: project, projectID: id, title: "Case", sequence: 2)
            XCTFail("A missing authoritative manifest must require reopening or an explicit copy")
        } catch { XCTAssertTrue(error.localizedDescription.contains("changed outside LAD")) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathComponent("project.json").path))
    }

    func testPackageDirectoryURLsKeepOneStableDocumentIdentity() async throws {
        let root = try folder()
        let id = UUID()
        let store = ProjectAutosaveStore(rootDirectory: root)
        let url = try await store.write(project: makeProject(), projectID: id, title: "Case", sequence: 1)
        XCTAssertFalse(url.hasDirectoryPath)
        let directoryForm = URL(fileURLWithPath: url.path, isDirectory: true)
        XCTAssertTrue(directoryForm.hasDirectoryPath)
        var loaded = try ProjectAutosaveStore.readProject(from: directoryForm)
        XCTAssertFalse(try XCTUnwrap(loaded.fileOrigin).url.hasDirectoryPath)
        XCTAssertTrue(try XCTUnwrap(loaded.fileOrigin).matches(url))
        XCTAssertTrue(try XCTUnwrap(loaded.fileOrigin).matches(directoryForm))
        loaded.draftPrompt = "Opened through a directory URL"

        let saved = try await store.write(project: loaded, projectID: id, title: "Case", sequence: 2,
                                          preferredURL: directoryForm)
        XCTAssertEqual(saved, url)
        XCTAssertFalse(saved.hasDirectoryPath)
        let reopened = ProjectAutosaveStore(rootDirectory: root)
        let restored = try await reopened.restoreRecent(preferredURL: directoryForm, projectID: id)
        XCTAssertEqual(restored?.url, url)
        let discovered = try await ProjectAutosaveStore(rootDirectory: root).restoreRecent(preferredURL: nil, projectID: id)
        XCTAssertEqual(discovered?.url, url)
    }

    func testEstablishedProjectDoesNotConsultChangedDefaultDirectory() async throws {
        let parent = try folder()
        let originalDirectory = parent.appendingPathComponent("First", isDirectory: true)
        let nextDirectory = parent.appendingPathComponent("Next", isDirectory: true)
        let provider = DirectoryProvider(originalDirectory)
        let store = ProjectAutosaveStore(defaultDirectoryProvider: { provider.directory() })
        let id = UUID()
        var project = makeProject()
        let original = try await store.write(project: project, projectID: id, title: "Case", sequence: 1)
        XCTAssertEqual(provider.reads, 1)
        provider.setDirectory(nextDirectory)

        project.draftPrompt = "Keep this file in its original folder"
        let updated = try await store.write(project: project, projectID: id, title: "Case", sequence: 2, preferredURL: original)
        XCTAssertEqual(updated, original)
        XCTAssertEqual(provider.reads, 1, "An established autosave must not resolve the new-design default")
        let renamed = try await store.write(project: project, projectID: id, title: "Later generated title", sequence: 3, preferredURL: original)
        XCTAssertEqual(renamed.deletingLastPathComponent().path, originalDirectory.path)
        XCTAssertEqual(renamed.lastPathComponent, "Later generated title.lad")
        XCTAssertEqual(provider.reads, 1, "Managed filename policy belongs to this existing design")

        let newProject = try await store.write(project: makeProject(), projectID: UUID(), title: "New design", sequence: 1)
        XCTAssertEqual(newProject.deletingLastPathComponent().path, nextDirectory.path)
        XCTAssertEqual(provider.reads, 2, "A new design must use the current default")
    }

    func testEstablishedExternalProjectKeepsFilenameAndChecksCurrentConflictsWithoutResolvingDefault() async throws {
        let parent = try folder()
        let source = parent.appendingPathComponent("External.lad")
        let id = UUID()
        var original = makeProject()
        original.projectID = id
        try ProjectStore.write(original, to: source)
        var opened = try ProjectAutosaveStore.readProject(from: source)
        let provider = DirectoryProvider(parent.appendingPathComponent("Unused default", isDirectory: true))
        let store = ProjectAutosaveStore(defaultDirectoryProvider: { provider.directory() })
        let adopted = try await store.write(project: opened, projectID: id, title: "Different generated title", sequence: 1, preferredURL: source)
        XCTAssertEqual(adopted.path, source.path)
        let adoptionReads = provider.reads
        provider.setDirectory(parent.appendingPathComponent("A changed default", isDirectory: true))
        opened.draftPrompt = "A small edit"
        _ = try await store.write(project: opened, projectID: id, title: "Another generated title", sequence: 2, preferredURL: source)
        XCTAssertEqual(provider.reads, adoptionReads)

        var remote = try ProjectStore.read(from: source)
        remote.messages.append(ChatMessage(role: "user", content: "Remote changes must survive"))
        try ProjectStore.write(remote, to: source)
        let remoteRoot = try ProjectStore.readArchive(from: source)
        do {
            _ = try await store.write(project: opened, projectID: id, title: "Another generated title", sequence: 3, preferredURL: source)
            XCTFail("Same-path saves must still check for a committed external change")
        } catch is ProjectSaveConflict {
            // The authoritative check is retained inside coordinated writing.
        }
        XCTAssertEqual(try ProjectStore.readArchive(from: source), remoteRoot)
        XCTAssertEqual(provider.reads, adoptionReads)
    }

    func testEstablishedProjectRejectsReplacementSaveFolderSymlink() async throws {
        let parent = try folder()
        let root = parent.appendingPathComponent("LAD", isDirectory: true)
        let retained = parent.appendingPathComponent("Retained", isDirectory: true)
        let unrelated = parent.appendingPathComponent("Unrelated", isDirectory: true)
        let store = ProjectAutosaveStore(rootDirectory: root)
        let project = makeProject(), id = UUID()
        let source = try await store.write(project: project, projectID: id, title: "Case", sequence: 1)
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: false)
        var other = makeProject()
        other.projectID = UUID()
        let otherURL = unrelated.appendingPathComponent("Case.lad")
        try ProjectStore.write(other, to: otherURL)
        let otherRoot = try ProjectStore.readArchive(from: otherURL)
        try FileManager.default.moveItem(at: root, to: retained)
        try FileManager.default.createSymbolicLink(at: root, withDestinationURL: unrelated)

        do {
            _ = try await store.write(project: project, projectID: id, title: "Case", sequence: 2, preferredURL: source)
            XCTFail("Location validation must be fresh even after an earlier successful save")
        } catch { XCTAssertTrue(error.localizedDescription.contains("directory")) }
        XCTAssertEqual(try ProjectStore.readArchive(from: otherURL), otherRoot)
        XCTAssertEqual(try ProjectStore.read(from: retained.appendingPathComponent("Case.lad")).projectID, id)
    }

    func testDesignsAreRenamedOnDrivesWithoutExclusiveRename() async throws {
        for format in [TestVolume.exFAT, TestVolume.fat32] {
            let root = try TestVolume.mount(format, in: self).appendingPathComponent("LAD", isDirectory: true)
            let store = ProjectAutosaveStore(rootDirectory: root), id = UUID()
            var project = makeProject()
            let first = try await store.write(project: project, projectID: id, title: "Untitled design", sequence: 1)
            project.messages.append(ChatMessage(role: "assistant", content: "The design has a title now."))
            let titled = try await store.write(project: project, projectID: id, title: "Bracket", sequence: 2, preferredURL: first)
            XCTAssertEqual(titled.lastPathComponent, "Bracket.lad", format)
            XCTAssertEqual(try designs(in: root), ["Bracket.lad"], format)
            XCTAssertEqual(try ProjectStore.read(from: titled, caching: false).messages, project.messages, format)

            // A new spelling of the same name is this very file.
            project.projectName = "BRACKET"
            let spelled = try await store.write(project: project, projectID: id, title: "BRACKET", sequence: 3,
                                                preferredURL: titled, preferExactName: true)
            XCTAssertEqual(try designs(in: root), ["BRACKET.lad"], format)

            // Another design keeps its file, whose name this one can't have.
            let other = root.appendingPathComponent("Housing.lad")
            try ProjectStore.write(makeProject(), to: other)
            let bytes = try ProjectStore.readArchive(from: other)
            project.projectName = "Housing"
            let numbered = try await store.write(project: project, projectID: id, title: "Housing", sequence: 4,
                                                 preferredURL: spelled, preferExactName: true)
            XCTAssertEqual(numbered.lastPathComponent, "Housing (2).lad", format)
            XCTAssertEqual(try ProjectStore.readArchive(from: other), bytes, format)
            XCTAssertThrowsError(try ProjectStore.rename(numbered, to: other), format) { XCTAssertEqual(($0 as NSError).code, Int(EEXIST)) }

            project.draftPrompt = "Saved in place after the renames"
            let saved = try await store.write(project: project, projectID: id, title: "Housing", sequence: 5, preferredURL: numbered)
            XCTAssertEqual(saved, numbered, format)
            XCTAssertEqual(try ProjectStore.read(from: saved, caching: false).draftPrompt, project.draftPrompt, format)
            XCTAssertEqual(try designs(in: root), ["Housing (2).lad", "Housing.lad"], format)
        }
    }

    func testAFileThatCouldNotBeRenamedIsStillTheDesignsOwn() async throws {
        guard getuid() != 0 else { throw XCTSkip("Filesystem permission failures need an unprivileged test process.") }
        let root = try folder(), store = ProjectAutosaveStore(rootDirectory: root), id = UUID()
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
        var project = makeProject()
        let first = try await store.write(project: project, projectID: id, title: "Untitled design", sequence: 1)
        // Files inside the design can change, but not the names in its folder.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        for sequence in 2...3 {
            project.draftPrompt = "Saved under the former name, \(sequence)"
            do {
                _ = try await store.write(project: project, projectID: id, title: "Bracket", sequence: sequence, preferredURL: first)
                XCTFail("The folder can't change")
            } catch let failure as ProjectRenameFailure {
                XCTAssertEqual(((failure.reason as? ProjectSaveFailure)?.cause as? NSError)?.code, Int(EACCES))
            }
            XCTAssertEqual(try ProjectStore.read(from: first, caching: false).draftPrompt, project.draftPrompt)
        }
        let state = try await store.checkFile(projectID: id, origin: nil, at: first, savedSequence: 1)
        guard case .unchanged = state else { return XCTFail("The file holds what was saved here: \(state)") }

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let renamed = try await store.write(project: project, projectID: id, title: "Bracket", sequence: 4, preferredURL: first)
        XCTAssertEqual(renamed.lastPathComponent, "Bracket.lad")
        XCTAssertEqual(try designs(in: root), ["Bracket.lad"])
    }

    private func designs(in folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") }.sorted()
    }

    private final class DirectoryProvider: @unchecked Sendable {
        private let lock = NSLock()
        private var value: URL
        private var count = 0
        init(_ value: URL) { self.value = value }
        var reads: Int { lock.lock(); defer { lock.unlock() }; return count }
        func directory() -> URL { lock.lock(); defer { lock.unlock() }; count += 1; return value }
        func setDirectory(_ url: URL) { lock.lock(); defer { lock.unlock() }; value = url }
    }
}
