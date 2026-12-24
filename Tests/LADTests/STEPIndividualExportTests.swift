import Darwin
import Foundation
import XCTest
@testable import LAD

final class STEPIndividualExportTests: XCTestCase {
    func testPhysicalOwnershipAndSelectionUseCurrentNamesWithoutDuplicatingFolders() {
        let tree = [PartNode(id: "case", name: "Case", solidIndices: [], children: [
            PartNode(id: "base", name: "Renamed base", solidIndices: [0]),
            PartNode(id: "lid", name: "Lid", solidIndices: [2]),
            PartNode(id: "group-with-body", name: "Carrier", solidIndices: [1, 4], children: [
                PartNode(id: "duplicate", name: "Overlapping owner", solidIndices: [4]),
                PartNode(id: "invalid", name: "Unavailable", solidIndices: [99])
            ])
        ])]
        let all = STEPIndividualExport.parts(in: tree, solidCount: 6)
        XCTAssertEqual(all.map(\.name), ["Renamed base", "Lid", "Carrier", "Part 4", "Part 6"])
        XCTAssertEqual(all.map(\.solidIndices), [[0], [2], [1, 4], [3], [5]])
        XCTAssertEqual(all.map(\.fileName), ["Renamed base.step", "Lid.step", "Carrier.step", "Part 4.step", "Part 6.step"])

        let subset = STEPIndividualExport.parts(in: tree, selected: [2, 3, 4, 90], solidCount: 6)
        XCTAssertEqual(subset.map(\.name), ["Lid", "Carrier", "Part 4"])
        XCTAssertEqual(subset.map(\.solidIndices), [[2], [4], [3]])
        XCTAssertTrue(STEPIndividualExport.parts(in: tree, selected: [], solidCount: 6).isEmpty)
    }

    func testNamesPreserveUnicodeAndPunctuationWhileResolvingFilesystemCollisions() {
        let names = ["Base", "base", "Base (2)", "Báse", "Ba\u{301}se", "Bräckét Ø20 + grip"]
        let nodes = names.enumerated().map { PartNode(id: "\($0.offset)", name: $0.element, solidIndices: [$0.offset]) }
        let parts = STEPIndividualExport.parts(in: nodes, solidCount: names.count)
        XCTAssertEqual(parts.map(\.name), names)
        XCTAssertEqual(parts.map(\.fileName), ["Base.step", "base (3).step", "Base (2).step", "Báse.step", "Báse (2).step", "Bräckét Ø20 + grip.step"])
        XCTAssertEqual(SuggestedFilename.stem(" Tentacle PCB Case.LAD "), "Tentacle PCB Case")
        XCTAssertEqual(SuggestedFilename.stem("Design.v2"), "Design.v2")
        XCTAssertEqual(SuggestedFilename.stem(".lad"), "Design")
    }

    func testUnsafeAndLongNamesStayInsideTheExportFolder() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let names = ["../../Base/left:right\n", ".", "..", String(repeating: "🧩", count: 150)]
        let parts = STEPIndividualExport.parts(in: names.enumerated().map {
            PartNode(id: "\($0.offset)", name: $0.element, solidIndices: [$0.offset])
        }, solidCount: names.count)
        let folder = root.appendingPathComponent(SuggestedFilename.stem("Case.lad"))
        let bytes = parts.indices.map { Data("part-\($0)".utf8) }
        try STEPIndividualExport.write(bytes, parts: parts, to: folder)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)), Set(parts.map(\.fileName)))
        for (part, expected) in zip(parts, bytes) {
            XCTAssertLessThanOrEqual(part.fileName.utf8.count, 255)
            XCTAssertFalse(part.fileName.contains("/"))
            XCTAssertFalse(part.fileName.contains(":"))
            XCTAssertFalse(part.fileName.hasPrefix("."))
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(part.fileName)), expected)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Case"])
    }

    /// File providers such as iCloud Desktop hide dot-prefixed items and their
    /// contents, so staging must never use a hidden sibling of the destination.
    func testPublishedExportIsAnOrdinaryVisibleFolder() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = FileManager.default
        let reference = root.appendingPathComponent("Reference")
        try manager.createDirectory(at: reference, withIntermediateDirectories: false)
        let destination = root.appendingPathComponent("Case")
        let parts = [STEPIndividualExport.Part(name: "Base", solidIndices: [0]),
                     STEPIndividualExport.Part(name: "Lid", solidIndices: [1])]
        try STEPIndividualExport.write([Data("base".utf8), Data("lid".utf8)], parts: parts, to: destination)
        XCTAssertEqual(Set(try manager.contentsOfDirectory(atPath: root.path)), ["Case", "Reference"])
        XCTAssertEqual(try mode(of: destination), try mode(of: reference))
        for url in [destination] + parts.map({ destination.appendingPathComponent($0.fileName) }) {
            var information = stat()
            XCTAssertEqual(lstat(url.path, &information), 0)
            XCTAssertEqual(information.st_flags & UInt32(UF_HIDDEN), 0, url.lastPathComponent)
            XCTAssertFalse(try url.resourceValues(forKeys: [.isHiddenKey]).isHidden ?? true, url.lastPathComponent)
        }
    }

    func testExistingFolderFileAndSymlinkRemainUntouched() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let parts = [STEPIndividualExport.Part(name: "Base", solidIndices: [0])]
        let manager = FileManager.default
        let existingFolder = root.appendingPathComponent("Case")
        try manager.createDirectory(at: existingFolder, withIntermediateDirectories: false)
        let sentinel = existingFolder.appendingPathComponent("keep.txt")
        let original = Data("existing output".utf8)
        try original.write(to: sentinel)
        XCTAssertThrowsError(try STEPIndividualExport.write([Data("new output".utf8)], parts: parts, to: existingFolder))
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: existingFolder.path), ["keep.txt"])
        XCTAssertEqual(try Data(contentsOf: sentinel), original)

        let existingFile = root.appendingPathComponent("File")
        try original.write(to: existingFile)
        XCTAssertThrowsError(try STEPIndividualExport.write([Data()], parts: parts, to: existingFile))
        XCTAssertEqual(try Data(contentsOf: existingFile), original)

        let link = root.appendingPathComponent("Link")
        let target = root.appendingPathComponent("missing-target")
        try manager.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertThrowsError(try STEPIndividualExport.write([Data()], parts: parts, to: link))
        XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: link.path), target.path)
        XCTAssertFalse(manager.fileExists(atPath: target.path))
        XCTAssertEqual(Set(try manager.contentsOfDirectory(atPath: root.path)), ["Case", "File", "Link"])
    }

    func testApprovedReplacementPublishesCompleteFolderAndRemovesOldContents() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = FileManager.default
        let destination = root.appendingPathComponent("MagSafe Charger Stand")
        try manager.createDirectory(at: destination.appendingPathComponent("Old folder"), withIntermediateDirectories: true)
        try Data("old base".utf8).write(to: destination.appendingPathComponent("Base.step"))
        try Data("obsolete part".utf8).write(to: destination.appendingPathComponent("Obsolete.step"))
        try Data("old nested output".utf8).write(to: destination.appendingPathComponent("Old folder/old.step"))
        let parts = [STEPIndividualExport.Part(name: "Base", solidIndices: [0]),
                     STEPIndividualExport.Part(name: "Lid", solidIndices: [1])]
        let bytes = [Data("new base".utf8), Data("new lid".utf8)]
        try STEPIndividualExport.write(bytes, parts: parts, to: destination, replaceExisting: true)
        XCTAssertEqual(Set(try manager.contentsOfDirectory(atPath: destination.path)), ["Base.step", "Lid.step"])
        for (part, expected) in zip(parts, bytes) {
            XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(part.fileName)), expected)
        }
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: root.path), ["MagSafe Charger Stand"])
    }

    /// The save panel asks about replacing "a file or folder", and a design is a folder too.
    func testAnApprovedReplacementNeverTakesADesignOrOtherFiles() throws {
        let root = try temporaryDirectory(), manager = FileManager.default
        defer { try? manager.removeItem(at: root); ProjectPackage.clearSessionCache() }
        let parts = [STEPIndividualExport.Part(name: "Base", solidIndices: [0])], bytes = [Data("new base".utf8)]
        func contents(_ folder: URL) throws -> [String: Data] {
            try manager.subpathsOfDirectory(atPath: folder.path).reduce(into: [:]) { result, path in
                let url = folder.appendingPathComponent(path)
                result[path] = try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true ? Data(contentsOf: url) : Data()
            }
        }
        func assertKept(_ folder: URL, _ message: String, line: UInt = #line) throws {
            let before = try contents(folder)
            XCTAssertThrowsError(try STEPIndividualExport.write(bytes, parts: parts, to: folder, replaceExisting: true), line: line) {
                XCTAssertEqual($0.localizedDescription, "“\(folder.lastPathComponent)” \(message) Choose another name for the export.", line: line)
            }
            XCTAssertEqual(try contents(folder), before, folder.lastPathComponent, line: line)
        }
        var project = LADProject(messages: [], revisions: [ProjectRevision(model: .bracket)], projectID: UUID())
        project.selectedRevisionID = project.revisions[0].id
        for name in ["Case.lad", "Caps.LAD"] {
            let design = root.appendingPathComponent(name, isDirectory: true)
            _ = try ProjectStore.write(project, to: design)
            try assertKept(design, "is the name of a design.")
            XCTAssertEqual(try ProjectStore.read(from: design, caching: false).revisions.count, 1)
        }
        let renamed = root.appendingPathComponent("Without its extension", isDirectory: true)
        try manager.moveItem(at: root.appendingPathComponent("Caps.LAD"), to: renamed)
        try assertKept(renamed, "contains other files.")

        for path in ["notes.txt", "Photos/lid.jpg", ".hidden", "Old/.git/config", "part.stl"] {
            let folder = root.appendingPathComponent("Folder of \(path.replacingOccurrences(of: "/", with: "-"))", isDirectory: true)
            let file = folder.appendingPathComponent(path)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("mine".utf8).write(to: file)
            try Data("old base".utf8).write(to: folder.appendingPathComponent("Base.step"))
            try assertKept(folder, "contains other files.")
        }

        // An earlier export is replaced, also after Finder showed it. So is an empty folder.
        let earlier = root.appendingPathComponent("Earlier", isDirectory: true), empty = root.appendingPathComponent("Empty", isDirectory: true)
        try STEPIndividualExport.write([Data("old".utf8)], parts: [.init(name: "Obsolete", solidIndices: [0])], to: earlier)
        try Data().write(to: earlier.appendingPathComponent(".DS_Store"))
        try manager.createDirectory(at: empty, withIntermediateDirectories: false)
        for folder in [earlier, empty] {
            try STEPIndividualExport.write(bytes, parts: parts, to: folder, replaceExisting: true)
            XCTAssertEqual(try contents(folder), ["Base.step": bytes[0]])
        }

        // A new folder with that name would look like a design that can't be opened.
        let new = root.appendingPathComponent("New.lad")
        XCTAssertThrowsError(try STEPIndividualExport.write(bytes, parts: parts, to: new))
        XCTAssertFalse(manager.fileExists(atPath: new.path))
    }

    func testExportsAndReplacesOnADriveWithoutExclusiveRename() throws {
        let root = try TestVolume.mount(TestVolume.exFAT, in: self), manager = FileManager.default
        func contents(_ folder: URL) throws -> Set<String> {
            Set(try manager.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") })
        }
        let destination = root.appendingPathComponent("Case"), parts = [STEPIndividualExport.Part(name: "Base", solidIndices: [0])]
        try STEPIndividualExport.write([Data("base".utf8)], parts: parts, to: destination)
        XCTAssertEqual(try contents(destination), ["Base.step"])
        XCTAssertThrowsError(try STEPIndividualExport.write([Data("other".utf8)], parts: parts, to: destination))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("Base.step")), Data("base".utf8))

        try manager.createDirectory(at: destination.appendingPathComponent("Old folder"), withIntermediateDirectories: false)
        try Data("old".utf8).write(to: destination.appendingPathComponent("Old folder/old.step"))
        try STEPIndividualExport.write([Data("new base".utf8)], parts: parts, to: destination, replaceExisting: true)
        XCTAssertEqual(try contents(destination), ["Base.step"])
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("Base.step")), Data("new base".utf8))

        let file = root.appendingPathComponent("Existing file")
        try Data("old file".utf8).write(to: file)
        try STEPIndividualExport.write([Data("lid".utf8)], parts: parts, to: file, replaceExisting: true)
        XCTAssertEqual(try contents(file), ["Base.step"])
        XCTAssertEqual(try contents(root), ["Case", "Existing file"])
    }

    func testApprovedReplacementHandlesFilesAndSymlinksWithoutChangingLinkTargets() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = FileManager.default
        let part = STEPIndividualExport.Part(name: "Base", solidIndices: [0])
        let bytes = Data("new base".utf8)
        let file = root.appendingPathComponent("Existing file")
        try Data("old file".utf8).write(to: file)
        try STEPIndividualExport.write([bytes], parts: [part], to: file, replaceExisting: true)
        XCTAssertEqual(try Data(contentsOf: file.appendingPathComponent("Base.step")), bytes)

        let target = root.appendingPathComponent("Original target")
        try manager.createDirectory(at: target, withIntermediateDirectories: false)
        let original = Data("original target remains".utf8)
        try original.write(to: target.appendingPathComponent("keep.txt"))
        for (name, linkTarget) in [("Existing link", target), ("Dangling link", root.appendingPathComponent("Missing target"))] {
            let link = root.appendingPathComponent(name)
            try manager.createSymbolicLink(at: link, withDestinationURL: linkTarget)
            try STEPIndividualExport.write([bytes], parts: [part], to: link, replaceExisting: true)
            XCTAssertFalse(try link.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink ?? true)
            XCTAssertEqual(try Data(contentsOf: link.appendingPathComponent("Base.step")), bytes)
        }
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: target.path), ["keep.txt"])
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("keep.txt")), original)
        XCTAssertFalse(manager.fileExists(atPath: root.appendingPathComponent("Missing target").path))
        XCTAssertEqual(Set(try manager.contentsOfDirectory(atPath: root.path)),
                       ["Existing file", "Original target", "Existing link", "Dangling link"])
    }

    func testApprovedReplacementPreservesOldOutputWhenPublishingFails() throws {
        guard getuid() != 0 else { throw XCTSkip("Filesystem permission failures need an unprivileged test process.") }
        let root = try temporaryDirectory()
        let manager = FileManager.default
        defer {
            try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? manager.removeItem(at: root)
        }
        let destination = root.appendingPathComponent("Case")
        try manager.createDirectory(at: destination, withIntermediateDirectories: false)
        let original = Data("existing output".utf8)
        try original.write(to: destination.appendingPathComponent("Old.step"))
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        XCTAssertThrowsError(try STEPIndividualExport.write([Data("replacement".utf8)],
            parts: [.init(name: "Base", solidIndices: [0])], to: destination, replaceExisting: true))
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: destination.path), ["Old.step"])
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("Old.step")), original)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: root.path), ["Case"])
    }

    func testCancelledApprovedReplacementPreservesExistingOutput() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("Case")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let original = Data("existing output".utf8)
        try original.write(to: destination.appendingPathComponent("Old.step"))
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            try STEPIndividualExport.write([Data("new base".utf8)],
                parts: [.init(name: "Base", solidIndices: [0])], to: destination, replaceExisting: true)
        }
        do {
            try await task.value
            XCTFail("A cancelled replacement must retain the old export.")
        } catch is CancellationError {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["Old.step"])
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("Old.step")), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Case"])
    }

    func testInvalidFileCountsNeverPublishPartialOutput() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("Case")
        let parts = [STEPIndividualExport.Part(name: "Base", solidIndices: [0]),
                     STEPIndividualExport.Part(name: "Lid", solidIndices: [1])]
        XCTAssertThrowsError(try STEPIndividualExport.write([Data("base".utf8)], parts: parts, to: destination))
        XCTAssertThrowsError(try STEPIndividualExport.write([], parts: [], to: destination))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testCancellationDoesNotCreateAnExportFolder() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("Case")
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            try STEPIndividualExport.write([Data("base".utf8)],
                                           parts: [.init(name: "Base", solidIndices: [0])], to: destination)
        }
        do {
            try await task.value
            XCTFail("A cancelled export must not publish a folder.")
        } catch is CancellationError {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    private func mode(of url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-individual-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }
}
