import CryptoKit
import XCTest
@testable import LAD

/// What a save that isn't published leaves in a design's package.
final class ProjectPackageLeftoverTests: XCTestCase {
    private struct Interrupted: Error {}

    private func temporaryPackage(in parent: URL? = nil) throws -> URL {
        let folder = (parent ?? FileManager.default.temporaryDirectory).appendingPathComponent("LAD-leftovers-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { ProjectPackage.clearSessionCache() }
        return folder.appendingPathComponent("Design.lad", isDirectory: true)
    }

    private func project() -> LADProject {
        let message = ChatMessage(role: "user", content: "Create a bracket")
        let revision = ProjectRevision(model: .bracket, parts: [PartNode(id: "body", name: "Body", solidIndices: [0])])
        return LADProject(messages: [message], revisions: [revision], selectedRevisionID: revision.id, projectID: UUID())
    }

    /// Adds to every section that has files of its own.
    private func addWork(_ number: Int, to value: inout LADProject, bytes: Int = 5_000) {
        let text = "# Work \(number)\n" + (0..<(bytes / 65)).map { SHA256.hexDigest(Data("\(number) \($0)".utf8)) }.joined(separator: "\n")
        let message = ChatMessage(role: "user", content: "Request \(number)", attachments: [
            SourceAttachment(name: "part.py", path: "/missing/part \(number).py", content: text, sha256: SHA256.hexDigest(Data(text.utf8)))
        ])
        value.messages.append(message)
        value.taskAudits = (value.taskAudits ?? []) + [ProjectTaskAudit(userMessageID: message.id, model: "test", reasoningEffort: "high", events: [
            ProjectActivityEvent(id: "event", category: "command", title: "Look", status: "completed", output: "Found \(number)")
        ])]
        var revision = ProjectRevision(model: .bracket, parts: [PartNode(id: "body", name: "Body", solidIndices: [0])])
        revision.model.script += "\n# Version \(number)\n"
        value.revisions.append(revision)
    }

    /// Every file but the index slots, which a save writes in turn.
    private func files(_ url: URL) throws -> [String: Data] {
        let root = url.resolvingSymlinksInPath()
        var result = [String: Data]()
        for case let file as URL in try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)) {
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isFolder), !isFolder.boolValue,
                  !["index-1.json", "index-2.json"].contains(file.lastPathComponent) else { continue }
            result[String(file.resolvingSymlinksInPath().path.dropFirst(root.path.count + 1))] = try Data(contentsOf: file)
        }
        return result
    }

    /// What a new package of the same design holds.
    private func neededFiles(_ value: LADProject) throws -> Set<String> {
        let url = try temporaryPackage()
        try ProjectPackage.write(value, to: url)
        return Set(try files(url).keys)
    }

    /// What LAD notes of a save while it is under way.
    private func notes(of url: URL) throws -> URL {
        let number = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)
        return ProjectPackageAdditions.folder.appendingPathComponent("\(number)")
    }

    private func assertHolds(_ value: LADProject, at url: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        ProjectPackage.clearSessionCache()
        let expected = try ProjectArchive.split(value), actual = try ProjectArchive.split(ProjectStore.read(from: url))
        XCTAssertEqual(actual.metadata, expected.metadata, file: file, line: line)
        XCTAssertEqual(actual.assets, expected.assets, file: file, line: line)
        XCTAssertEqual(Set(try files(url).keys), try neededFiles(value), file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try notes(of: url).path), file: file, line: line)
    }

    private func stopSave(of value: LADProject, at url: URL) throws {
        let before = Set(try files(url).keys)
        XCTAssertThrowsError(try ProjectPackage.write(value, to: url, beforePublication: { throw Interrupted() })) { XCTAssertTrue($0 is Interrupted) }
        XCTAssertGreaterThan(Set(try files(url).keys).subtracting(before).count, 5, "The save is stopped with its files written.")
        // As in a new process.
        ProjectPackage.clearSessionCache()
    }

    func testASaveThatFailsRemovesWhatItWrote() throws {
        let url = try temporaryPackage()
        var value = project()
        addWork(1, to: &value)
        try ProjectPackage.write(value, to: url)
        // Files of another version on its way here, one of them with the very
        // contents this save writes, and files LAD doesn't know.
        var newer = value
        addWork(2, to: &newer)
        let shared = SHA256.hexDigest(newer.messages.last!.attachments![0].data)
        let others = ["assets/sha256/\(shared.prefix(2))/\(shared)", "conversation/messages-\(shared).json", "revisions/\(UUID())/recipe-\(shared).json", "notes.txt"]
        let donor = try temporaryPackage()
        try ProjectPackage.write(newer, to: donor)
        for path in others {
            let target = url.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (path == others[0] ? Data(contentsOf: donor.appendingPathComponent(path)) : Data("Another Mac's".utf8)).write(to: target)
        }
        let before = try files(url), manifest = try ProjectStore.readArchive(from: url)
        for _ in 0..<2 {
            XCTAssertThrowsError(try ProjectPackage.write(newer, to: url, metadataLimit: 1_000))
            XCTAssertEqual(try files(url), before)
        }
        XCTAssertEqual(try ProjectStore.readArchive(from: url), manifest)
        for path in others.dropFirst() { try FileManager.default.removeItem(at: url.appendingPathComponent(path)) }
        try ProjectPackage.write(newer, to: url)
        try assertHolds(newer, at: url)
    }

    func testASaveOnAFullDiskLeavesTheSpaceItTook() throws {
        for format in ["APFS", TestVolume.exFAT, TestVolume.fat32] {
            let root = try TestVolume.mount(format, in: self), url = try temporaryPackage(in: root)
            var value = project()
            addWork(1, to: &value)
            try ProjectPackage.write(value, to: url)
            let before = try files(url), manifest = try ProjectStore.readArchive(from: url)
            // Room for the small files, but not for the attachment.
            let filler = root.appendingPathComponent("filler", isDirectory: true)
            try FileManager.default.createDirectory(at: filler, withIntermediateDirectories: false)
            func fill(_ size: Int) throws -> [URL] {
                for number in 0... {
                    let file = filler.appendingPathComponent("\(size) \(number)")
                    guard (try? Data(count: size).write(to: file)) == nil else { continue }
                    try? FileManager.default.removeItem(at: file)
                    return (0..<number).map { filler.appendingPathComponent("\(size) \($0)") }
                }
                return []
            }
            _ = try fill(1_000_000)
            for file in try fill(50_000).suffix(3) { try FileManager.default.removeItem(at: file) }
            var newer = value
            addWork(2, to: &newer, bytes: 1_000_000)
            XCTAssertThrowsError(try ProjectPackage.write(newer, to: url), format) {
                XCTAssertEqual(($0 as? CocoaError)?.code, .fileWriteOutOfSpace, "\(format): \($0)")
            }
            XCTAssertEqual(try files(url), before, format)
            XCTAssertEqual(try ProjectStore.readArchive(from: url), manifest, format)
            try FileManager.default.removeItem(at: filler)
            try ProjectPackage.write(newer, to: url)
            try assertHolds(newer, at: url)
        }
    }

    func testTheNextSaveRemovesWhatAnInterruptedOneLeft() throws {
        for format in [nil, TestVolume.exFAT] {
            let root = try format.map { try TestVolume.mount($0, in: self) }
            var url = try temporaryPackage(in: root), value = project()
            addWork(1, to: &value)
            try ProjectPackage.write(value, to: url)
            // Twice in a row, before anything was saved again.
            for number in 2...3 {
                var lost = value
                addWork(number, to: &lost)
                try stopSave(of: lost, at: url)
            }
            let renamed = url.deletingLastPathComponent().appendingPathComponent("Renamed.lad", isDirectory: true)
            try FileManager.default.moveItem(at: url, to: renamed)
            url = renamed
            value.draftPrompt = "Again"
            try ProjectPackage.write(value, to: url)
            try assertHolds(value, at: url)
        }
    }

    func testFilesOfAnInterruptedSaveAreUsedAgain() throws {
        let url = try temporaryPackage()
        var value = project()
        try ProjectPackage.write(value, to: url)
        addWork(1, to: &value)
        try stopSave(of: value, at: url)
        let kept = value.messages.last!.attachments![0].sha256
        addWork(2, to: &value)
        try ProjectPackage.write(value, to: url)
        XCTAssertNotNil(try files(url)["assets/sha256/\(kept.prefix(2))/\(kept)"])
        try assertHolds(value, at: url)
    }

    /// Another Mac may have built its version on any file it found.
    func testNothingIsRemovedOnceThePackageHasAnotherVersion() throws {
        let url = try temporaryPackage(), other = try temporaryPackage()
        var value = project()
        try ProjectPackage.write(value, to: url)
        try FileManager.default.copyItem(at: url, to: other)
        var lost = value
        addWork(1, to: &lost)
        try stopSave(of: lost, at: url)
        let left = Set(try files(url).keys)
        // The manifest arrives alone, as it has no other new files.
        value.draftPrompt = "Typed on another Mac"
        try ProjectPackage.write(value, to: other)
        try ProjectStore.readArchive(from: other).write(to: url.appendingPathComponent("project.json"), options: .atomic)
        for draft in ["One", "Two"] {
            value.draftPrompt = draft
            try ProjectPackage.write(value, to: url)
            XCTAssertEqual(Set(try files(url).keys), left)
        }
        ProjectPackage.clearSessionCache()
        XCTAssertEqual(try ProjectStore.read(from: url).draftPrompt, "Two")
    }

    /// The same in the middle of a save that then fails by itself.
    func testAFailedSaveRemovesNothingOnceThePackageHasAnotherVersion() throws {
        guard getuid() != 0 else { throw XCTSkip("Filesystem permission failures need an unprivileged test process.") }
        let url = try temporaryPackage(), other = try temporaryPackage()
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path) }
        var value = project()
        try ProjectPackage.write(value, to: url)
        try FileManager.default.copyItem(at: url, to: other)
        value.draftPrompt = "Typed on another Mac"
        try ProjectPackage.write(value, to: other)
        for arrives in [false, true] {
            let before = Set(try files(url).keys)
            var newer = value
            addWork(1, to: &newer)
            XCTAssertThrowsError(try ProjectPackage.write(newer, to: url, beforePublication: {
                if arrives { try ProjectStore.readArchive(from: other).write(to: url.appendingPathComponent("project.json"), options: .atomic) }
                try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: url.path)
            }))
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            let added = Set(try files(url).keys).subtracting(before)
            if arrives { XCTAssertGreaterThan(added.count, 5) } else { XCTAssertEqual(added, []) }
        }
        ProjectPackage.clearSessionCache()
        XCTAssertEqual(try ProjectStore.read(from: url).draftPrompt, "Typed on another Mac")
    }

    /// A sync can bring the same file from elsewhere, or a program change it.
    func testAFileThatWasReplacedOrChangedSinceIsKept() throws {
        let url = try temporaryPackage()
        var value = project()
        try ProjectPackage.write(value, to: url)
        var lost = value
        addWork(1, to: &lost)
        let before = Set(try files(url).keys)
        try stopSave(of: lost, at: url)
        let left = Set(try files(url).keys).subtracting(before).sorted()
        let replaced = url.appendingPathComponent(left[0]), changed = url.appendingPathComponent(left[1])
        try Data(contentsOf: replaced).write(to: replaced, options: .atomic)
        let handle = try FileHandle(forWritingTo: changed)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("more".utf8))
        try handle.close()
        value.draftPrompt = "Again"
        try ProjectPackage.write(value, to: url)
        XCTAssertEqual(Set(try files(url).keys).subtracting(before), Set(left.prefix(2)))
    }

    /// Another process may be writing them right now.
    func testFilesOfASaveStillUnderWayAreKept() throws {
        let url = try temporaryPackage()
        var value = project()
        try ProjectPackage.write(value, to: url)
        var other = value
        addWork(1, to: &other)
        try stopSave(of: other, at: url)
        let left = Set(try files(url).keys)
        let descriptor = open(try notes(of: url).path, O_RDONLY | O_EXLOCK | O_NONBLOCK)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { close(descriptor) }
        value.draftPrompt = "Meanwhile"
        try ProjectPackage.write(value, to: url)
        XCTAssertEqual(Set(try files(url).keys), left)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try notes(of: url).path))
    }

    func testAFileThatArrivesInTheMiddleOfASaveIsKept() throws {
        let url = try temporaryPackage(), other = url.appendingPathComponent("notes.txt")
        try ProjectPackage.write(project(), to: url)
        try Data("Another Mac's".utf8).write(to: other)
        let before = try files(url), additions = ProjectPackageAdditions(to: url, version: "1")
        XCTAssertThrowsError(try additions.add(Data("LAD's".utf8), as: "notes.txt")) { XCTAssertEqual(($0 as? POSIXError)?.code, .EEXIST) }
        additions.finish(using: [])
        XCTAssertEqual(try files(url), before)
    }
}
