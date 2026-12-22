import CryptoKit
import Foundation
import XCTest
@testable import LAD

final class SaveNewStorageTests: XCTestCase {
    func testNewFileIsIndependentAndOriginalKeepsItsHistoryAndAutosave() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProjectAutosaveStore(rootDirectory: directory)
        let original = project()
        let id = try XCTUnwrap(original.projectID)
        let source = try await store.write(project: original, projectID: id, title: "Original", sequence: 1)
        let originalBytes = try ProjectStore.readArchive(from: source)
        var new = try SaveNewProject.snapshot(from: original)
        new.projectName = "New design"
        let destination = directory.appendingPathComponent("New design.lad")

        try await store.writeCopy(new, to: destination, preserving: source, projectID: id)

        let saved = try ProjectStore.read(from: destination)
        XCTAssertNotEqual(saved.projectID, id)
        XCTAssertEqual(saved.revisions.map(\.id), [try XCTUnwrap(original.revisions.last?.id)])
        XCTAssertTrue(saved.messages.isEmpty)
        XCTAssertEqual(saved.projectName, "New design")
        XCTAssertEqual(try ProjectStore.readArchive(from: source), originalBytes)
        let autosaved = try await store.write(project: original, projectID: id, title: "Original", sequence: 2, preferredURL: source)
        XCTAssertEqual(autosaved, source)
        XCTAssertEqual(try ProjectStore.read(from: source).revisions.count, 2)
        XCTAssertEqual(try ProjectStore.read(from: source).messages.count, 4)
    }

    func testHistoricalRevisionFilePreservesTheOriginalBytesHistoryAndSelection() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProjectAutosaveStore(rootDirectory: directory)
        var original = project()
        let requested = try XCTUnwrap(original.revisions.first)
        original.selectedRevisionID = original.revisions.last?.id
        let id = try XCTUnwrap(original.projectID)
        let source = try await store.write(project: original, projectID: id, title: "Original", sequence: 1)
        let originalBytes = try ProjectStore.readArchive(from: source)
        var copy = try SaveNewProject.snapshot(from: original, revisionID: requested.id)
        copy.projectName = "First version copy"
        let target = directory.appendingPathComponent("First version copy.lad")
        try await store.writeCopy(copy, to: target, preserving: source, projectID: id)

        let saved = try ProjectStore.read(from: target)
        XCTAssertNotEqual(saved.projectID, id)
        XCTAssertEqual(saved.selectedRevisionID, requested.id)
        XCTAssertEqual(saved.revisions.map(\.id), [requested.id])
        XCTAssertEqual(saved.revisions[0].model, requested.model)
        XCTAssertTrue(saved.messages.isEmpty)
        XCTAssertNil(saved.taskAudits)
        XCTAssertEqual(try ProjectStore.readArchive(from: source), originalBytes)
        let unchanged = try ProjectStore.read(from: source)
        XCTAssertEqual(unchanged.revisions.map(\.id), original.revisions.map(\.id))
        XCTAssertEqual(unchanged.messages, original.messages)
        XCTAssertEqual(unchanged.selectedRevisionID, original.selectedRevisionID)
    }

    func testSaveNewCannotReplaceOriginalThroughPathOrIdentity() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProjectAutosaveStore(rootDirectory: directory)
        let original = project()
        let id = try XCTUnwrap(original.projectID)
        let source = try await store.write(project: original, projectID: id, title: "Original", sequence: 1)
        let bytes = try ProjectStore.readArchive(from: source)
        let new = try SaveNewProject.snapshot(from: original)
        let alias = directory.appendingPathComponent("Alias.lad")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: source)
        let sameIdentity = directory.appendingPathComponent("Original copy.lad")
        try FileManager.default.copyItem(at: source, to: sameIdentity)

        for destination in [source, alias, sameIdentity] {
            do {
                try await store.writeCopy(new, to: destination, preserving: source, projectID: id)
                XCTFail("Save New must preserve the original design")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("different filename"))
            }
            XCTAssertEqual(try ProjectStore.readArchive(from: source), bytes)
            XCTAssertEqual(try ProjectStore.readArchive(from: sameIdentity), bytes)
        }
    }

    /// iCloud hides items with a leading dot, and they stay hidden once they
    /// are renamed. `HidingFolder` stands in for it.
    func testCopiesAreVisibleInAFolderThatHidesItemsWithALeadingDot() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProjectAutosaveStore(rootDirectory: directory)
        var project = project()
        var bytes = Data(count: 20_000_000)
        bytes.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        project.library = [ProjectLibraryItem(name: "Long write.pdf", addedBy: .user, data: bytes, sha256: SHA256.hexDigest(bytes))]
        let destination = directory.appendingPathComponent("Copy.lad"), hiding = HidingFolder(directory)
        try await store.writeCopy(project, to: destination)
        XCTAssertFalse(try isHidden(destination))
        try await store.writeCopy(project, to: destination)
        XCTAssertFalse(try isHidden(destination), "A copy that replaces another")
        XCTAssertEqual(hiding.stop(), [], "Nothing unfinished shows up in the folder")

        // A volume without a place of its own to prepare the copy in.
        for expected in ["New", "Replaced"] {
            let hiding = HidingFolder(directory), url = directory.appendingPathComponent("Fallback.lad")
            project.projectName = expected
            _ = try ProjectAutosaveStore.publish(project, to: url, preparedIn: { _ in nil })
            _ = hiding.stop()
            XCTAssertFalse(try isHidden(url), expected)
            XCTAssertEqual(try ProjectStore.read(from: url, caching: false).projectName, expected)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(), ["Copy.lad", "Fallback.lad"])
    }

    func testACopyIsPreparedOnTheVolumeItIsSavedTo() throws {
        let volume = try TestVolume.mount(TestVolume.exFAT, in: self), folder = volume.appendingPathComponent("Designs", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let directory = try XCTUnwrap(ProjectAutosaveStore.replacementDirectory(for: folder))
        XCTAssertTrue(directory.resolvingSymlinksInPath().path.hasPrefix(volume.resolvingSymlinksInPath().path), directory.path)
        XCTAssertFalse(directory.path.hasPrefix(folder.path))
        try FileManager.default.removeItem(at: directory)
        let url = folder.appendingPathComponent("Copy.lad")
        var project = project()
        for expected in ["New", "Replaced"] {
            project.projectName = expected
            _ = try ProjectAutosaveStore.publish(project, to: url)
            XCTAssertEqual(try ProjectStore.read(from: url, caching: false).projectName, expected)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["Copy.lad"])
    }

    private func isHidden(_ url: URL) throws -> Bool {
        var information = stat()
        guard lstat(url.path, &information) == 0 else { throw LADError.message("\(url.lastPathComponent) is missing.") }
        return information.st_flags & UInt32(UF_HIDDEN) != 0
    }

    /// Marks every item with a leading dot in a folder hidden as soon as it appears.
    private final class HidingFolder: @unchecked Sendable {
        private let lock = NSLock(), stopped = DispatchSemaphore(value: 0)
        private var watches = true
        private var hidden = Set<String>()

        init(_ folder: URL) {
            Thread.detachNewThread { [self] in
                while lock.withLock({ watches }) {
                    for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(".") {
                        if chflags(folder.appendingPathComponent(name).path, UInt32(UF_HIDDEN)) == 0 { lock.withLock { _ = hidden.insert(name) } }
                    }
                    usleep(500)
                }
                stopped.signal()
            }
        }

        /// The names it hid.
        func stop() -> Set<String> {
            lock.withLock { watches = false }
            stopped.wait()
            return hidden
        }
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-save-new-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func project() -> LADProject {
        let firstPrompt = ChatMessage(role: "user", content: "Make a bracket")
        let first = ProjectRevision(model: .bracket)
        let firstResponse = ChatMessage(role: "assistant", content: first.model.summary, phase: "final_answer")
        let prompt = ChatMessage(role: "user", content: "Make it wider")
        var model = ModelSpec.bracket
        model.title = "Wider bracket"
        model.summary = "Widened the bracket."
        model.script = model.script.replacingOccurrences(of: "box(80, 50, 6", with: "box(100, 50, 6")
        let response = ChatMessage(role: "assistant", content: model.summary, phase: "final_answer")
        let last = ProjectRevision(model: model, userMessageID: prompt.id, responseMessageID: response.id)
        return LADProject(messages: [firstPrompt, firstResponse, prompt, response], revisions: [first, last],
                          selectedRevisionID: first.id, projectID: UUID(), projectName: "Original", showGrid: false)
    }
}
