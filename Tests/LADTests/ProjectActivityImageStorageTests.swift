import CryptoKit
import Darwin
import XCTest
@testable import LAD

/// Where the images of agents' work are while a design is open, and that no
/// change to its file can cost it one of them. `assertHolds` looks for the
/// exact bytes in the package itself.
final class ProjectActivityImageStorageTests: XCTestCase {
    private var root: URL!
    private var url: URL { root.appendingPathComponent("Design.lad") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-activity-images-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        ProjectPackage.clearSessionCache()
        try FileManager.default.removeItem(at: root)
    }

    // MARK: - Opening

    func testAnOpenDesignKeepsItsImagesOutOfMemory() throws {
        let bytes = (0..<32).map { _ in png(2_000_000) }
        try ProjectStore.write(design(bytes), to: url)
        ProjectPackage.clearSessionCache()
        let before = try footprint()
        let project = try ProjectStore.read(from: url)
        XCTAssertLessThan(try footprint() - before, 16_000_000, "The design's images take 64 MB")
        for (event, bytes) in zip(project.taskAudits![0].events, bytes) {
            autoreleasepool { XCTAssertEqual(event.imageData, bytes) }
        }
        XCTAssertLessThan(try footprint() - before, 16_000_000, "Nor do they stay after they were shown")
    }

    func testOpeningChecksTheRecordOfAnImageAndNotItsContents() throws {
        let bytes = [png(5_000), png(6_000)], design = design(bytes)
        try ProjectStore.write(design, to: url)
        let file = asset(bytes[0], in: url)
        try Data(repeating: 7, count: 5_000).write(to: file)
        ProjectPackage.clearSessionCache()
        let project = try ProjectStore.read(from: url)
        XCTAssertEqual(images(of: project), [Data(repeating: 7, count: 5_000), bytes[1]])

        try bytes[0].dropLast().write(to: file)
        ProjectPackage.clearSessionCache()
        XCTAssertThrowsError(try ProjectStore.read(from: url), "Part of an image, as while iCloud delivers it")
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try ProjectStore.read(from: url))
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: asset(bytes[1], in: url))
        XCTAssertThrowsError(try ProjectStore.read(from: url))
        try FileManager.default.removeItem(at: file)
        try bytes[0].write(to: file)
        XCTAssertEqual(images(of: try ProjectStore.read(from: url)), bytes)
    }

    func testADesignOpenedSeveralTimesAtOnceHasItsImagesEachTime() throws {
        let bytes = (0..<20).map { png(1_000 + $0) }, url = url
        try ProjectStore.write(design(bytes), to: url)
        ProjectPackage.clearSessionCache()
        let failures = NSLock()
        var wrong = 0
        DispatchQueue.concurrentPerform(iterations: 8) { index in
            let project = try? ProjectStore.read(from: url, caching: index % 2 == 0)
            if index % 3 == 0 { ProjectStore.releaseCache(for: url) }
            if project.map(images) != bytes { failures.withLock { wrong += 1 } }
        }
        XCTAssertEqual(wrong, 0)
    }

    func testAnImageThatIsAlsoAttachedStaysWithEach() throws {
        let bytes = [png(5_000), png(6_000)]
        var project = design(bytes)
        project.draftAttachments = [SourceAttachment(name: "Render.png", path: "/missing/Render.png", content: "",
                                                     sha256: SHA256.hexDigest(bytes[0]), imageData: bytes[0])]
        try ProjectStore.write(project, to: url)
        ProjectPackage.clearSessionCache()
        project = try ProjectStore.read(from: url)
        XCTAssertEqual(project.draftAttachments?.first?.imageData, bytes[0])
        XCTAssertEqual(images(of: project), bytes)

        // Removed from one place, attached from the other.
        project.draftAttachments = [SourceAttachment(name: "Render.png", path: "/missing/Render.png", content: "",
                                                     sha256: SHA256.hexDigest(bytes[1]), imageData: bytes[1])]
        try ProjectStore.write(project, to: url)
        try assertHolds(url, bytes)
        XCTAssertEqual(try ProjectStore.read(from: url).draftAttachments?.first?.imageData, bytes[1])
        project.draftAttachments = nil
        try ProjectStore.write(project, to: url)
        try assertHolds(url, bytes)
    }

    func testAnImageStoredCompressedIsReadAndCopied() throws {
        // Only text is compressed now, so its file stands in for one.
        let text = String(repeating: "An image that compresses well. ", count: 400), bytes = Data(text.utf8)
        var project = design([])
        project.taskAudits![0].events = [ProjectActivityEvent(id: "text", category: "tool", title: "lad_measure", status: "completed", output: text)]
        try ProjectStore.write(project, to: url)
        let stored = asset(bytes, in: url), size = try Data(contentsOf: stored).count
        XCTAssertLessThan(size, bytes.count / 2)
        let image = try XCTUnwrap(try ProjectActivityImage.copies(of: [
            .init(sha256: SHA256.hexDigest(bytes), byteCount: bytes.count, codec: "zlib", storedByteCount: size, file: stored)
        ]).first)
        project.taskAudits![0].events = [event("image", image)]
        project.projectID = UUID()
        let copy = root.appendingPathComponent("Copy.lad")
        try ProjectStore.write(project, to: copy)
        XCTAssertEqual(try Data(contentsOf: asset(bytes, in: copy)), try Data(contentsOf: stored))
        ProjectPackage.clearSessionCache()
        XCTAssertEqual(images(of: try ProjectStore.read(from: copy)), [bytes])
    }

    // MARK: - Saving

    func testSavingADesignLeavesItsImagesAlone() throws {
        let bytes = (0..<4).map { png(5_000 + $0) }
        try ProjectStore.write(design(bytes), to: url)
        for clears in [false, true] {
            if clears { ProjectPackage.clearSessionCache() }
            var project = try ProjectStore.read(from: url)
            let before = try bytes.map { try identity(of: asset($0, in: url)) }
            project.messages.append(ChatMessage(role: "user", content: "More"))
            project.taskAudits?[0].events.append(event("new \(clears)", ProjectActivityImage(png(7_000))))
            // A save that read an image would now fail.
            try removeOpenImages()
            try ProjectStore.write(project, to: url)
            XCTAssertEqual(try bytes.map { try identity(of: asset($0, in: url)) }, before)
            try assertHolds(url, bytes)
        }
    }

    func testImagesOutliveWhateverHappensToTheFile() async throws {
        let bytes = (0..<5).map { png(5_000 + $0) }, manager = FileManager.default
        let elsewhere = root.appendingPathComponent("Elsewhere", isDirectory: true)
        let changes: [(String, (URL) throws -> Void)] = [
            ("renamed", { try manager.moveItem(at: $0, to: $0.deletingLastPathComponent().appendingPathComponent("Renamed.lad")) }),
            ("moved to another folder", { try manager.moveItem(at: $0, to: elsewhere.appendingPathComponent("\(UUID()).lad")) }),
            ("deleted", { try manager.removeItem(at: $0) }),
            ("without its images", { for image in bytes { try manager.removeItem(at: self.asset(image, in: $0)) } }),
            ("with other bytes in its images", { for image in bytes {
                let handle = try FileHandle(forWritingTo: self.asset(image, in: $0))
                try handle.write(contentsOf: Data(repeating: 1, count: 100)); try handle.close()
            } }),
            ("replaced by another design", { try manager.removeItem(at: $0); try ProjectStore.write(self.design([]), to: $0) })
        ]
        try manager.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        for (name, change) in changes {
            for clears in [false, true] {
                let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try manager.createDirectory(at: folder, withIntermediateDirectories: true)
                let url = folder.appendingPathComponent("Design.lad")
                try ProjectStore.write(design(bytes), to: url)
                ProjectPackage.clearSessionCache()
                var project = try ProjectAutosaveStore.readProject(from: url)
                try change(url)
                if clears { ProjectPackage.clearSessionCache() }
                XCTAssertEqual(images(of: project), bytes, name)

                let store = ProjectAutosaveStore(rootDirectory: folder)
                let copy = try await store.saveCopy(project, identity: UUID(), beside: url).url
                try assertHolds(copy, bytes, name)
                // Save Design As goes on in the new file, over an older one.
                project.projectID = UUID()
                try await store.writeCopy(project, to: copy)
                try assertHolds(copy, bytes, name)
                project.messages.append(ChatMessage(role: "user", content: "Later"))
                try ProjectStore.write(project, to: copy)
                try assertHolds(copy, bytes, name)
            }
        }
    }

    func testAnAutosaveAfterTheFileIsGoneOrReplacedHoldsEveryImage() async throws {
        let first = png(5_000), here = png(6_000), there = png(7_000)
        for deleted in [true, false] {
            let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("Design.lad"), original = design([first])
            try ProjectStore.write(original, to: url)
            ProjectPackage.clearSessionCache()
            let base = try ProjectAutosaveStore.readProject(from: url)
            var open = base
            open.taskAudits?.append(task([event("here", ProjectActivityImage(here))]))
            var saved = open
            // Another Mac's version, which its own process wrote.
            var file = base
            file.taskAudits?.append(task([event("there", ProjectActivityImage(there))]))
            try FileManager.default.removeItem(at: url)
            if !deleted {
                try ProjectStore.write(file, to: url)
                ProjectPackage.clearSessionCache()
                file = try ProjectAutosaveStore.readProject(from: url)
                saved = try XCTUnwrap(ProjectReconciliation.merge(file: file, open: open, base: base)).project
            }
            try ProjectStore.write(saved, to: url)
            try assertHolds(url, deleted ? [first, here] : [first, there, here])
        }
    }

    func testAVersionSetAsideByICloudIsKeptWithItsImages() async throws {
        let bytes = [png(5_000), png(6_000)], original = design([bytes[0]])
        try ProjectStore.write(original, to: url)
        let aside = root.appendingPathComponent("aside.lad")
        try ProjectStore.write(design(bytes, projectID: original.projectID!), to: aside)
        ProjectPackage.clearSessionCache()
        let version = ProjectConflictVersion(id: .init(value: "version" as NSString), url: aside, computer: nil, date: nil)
        let store = ProjectAutosaveStore(rootDirectory: root, conflictVersions: ProjectConflictVersions(
            unresolved: { _ in [version] }, resolve: { version, _ in try FileManager.default.removeItem(at: version.url) }))
        let copy = try await store.keepConflictVersion(version, of: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: aside.path))
        try assertHolds(copy, bytes)
        try assertHolds(url, [bytes[0]])
    }

    func testNewImagesAreSavedWithADesignThatHadNoFile() throws {
        let bytes = (0..<3).map { png(5_000 + $0) }, project = design(bytes)
        let files = try openImages()
        for event in project.taskAudits![0].events { event.image?.moveToFile(); event.image?.moveToFile() }
        ProjectActivityImageFolder.queue.sync {}
        XCTAssertEqual(try openImages().subtracting(files).count, 3)
        XCTAssertEqual(images(of: project), bytes)
        try ProjectStore.write(project, to: url)
        try assertHolds(url, bytes)
    }

    func testASaveThatCannotReadAnImagePublishesNothing() async throws {
        let bytes = [png(5_000), png(6_000)]
        try ProjectStore.write(design(bytes), to: url)
        ProjectPackage.clearSessionCache()
        var project = try ProjectAutosaveStore.readProject(from: url)
        try removeOpenImages()
        XCTAssertEqual(images(of: project), [nil, nil])
        let store = ProjectAutosaveStore(rootDirectory: root), new = root.appendingPathComponent("New.lad")
        let existing = root.appendingPathComponent("Existing.lad"), other = png(7_000)
        try ProjectStore.write(design([other]), to: existing)
        project.projectID = UUID()
        for destination in [new, existing] {
            do { try await store.writeCopy(project, to: destination); XCTFail("The copy would name images it doesn't hold") }
            catch { XCTAssertEqual(error.localizedDescription, "An image in Tool Activity could not be read.") }
        }
        XCTAssertThrowsError(try ProjectStore.write(project, to: new))
        XCTAssertFalse(FileManager.default.fileExists(atPath: new.path))
        try assertHolds(existing, [other])
        try assertHolds(url, bytes)
        XCTAssertEqual(images(of: try ProjectAutosaveStore.readProject(from: url)), bytes, "Opened again, it has them again")
    }

    func testASaveNeverWritesThroughALink() throws {
        var project = design([png(5_000)])
        try ProjectStore.write(project, to: url)
        project.taskAudits![0].events.append(event("second", ProjectActivityImage(png(6_000))))
        // The save has put a record in this folder before it writes the index.
        let outside = root.appendingPathComponent("Outside"), index = url.appendingPathComponent("activity/index-2.json")
        try Data("Not LAD's".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: index, withDestinationURL: outside)
        XCTAssertThrowsError(try ProjectStore.write(project, to: url)) {
            XCTAssertEqual($0.localizedDescription, "Invalid LAD design. Design package contents cannot be symbolic links.")
        }
        XCTAssertEqual(try Data(contentsOf: outside), Data("Not LAD's".utf8))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: index.path), outside.path)
    }

    // MARK: - LAD's own files

    func testAnImagesFileGoesWithTheLastDesignThatShowsIt() throws {
        try ProjectStore.write(design([png(5_000), png(6_000)]), to: url)
        ProjectPackage.clearSessionCache()
        ProjectActivityImageFolder.queue.sync {}
        let before = try openImages()
        var project: LADProject? = try ProjectStore.read(from: url)
        XCTAssertEqual(try openImages().subtracting(before).count, 2)
        var again: LADProject? = try ProjectStore.read(from: url, caching: false)
        XCTAssertEqual(again?.taskAudits, project?.taskAudits)
        XCTAssertEqual(try openImages().subtracting(before).count, 2, "The same files serve each window and the writer")
        ProjectPackage.clearSessionCache(); project = nil
        ProjectActivityImageFolder.queue.sync {}
        XCTAssertEqual(try openImages().subtracting(before).count, 2)
        again = nil
        ProjectActivityImageFolder.queue.sync {}
        XCTAssertEqual(try openImages(), before)
    }

    func testFilesLeftByAnEndedProcessAreRemoved() throws {
        let manager = FileManager.default, parent = root.appendingPathComponent("Open Images", isDirectory: true)
        let left = parent.appendingPathComponent(UUID().uuidString, isDirectory: true), notes = parent.appendingPathComponent("Notes")
        try manager.createDirectory(at: left, withIntermediateDirectories: true)
        try png(5_000).write(to: left.appendingPathComponent("image"))
        try Data("Not LAD's".utf8).write(to: notes)
        let bytes = png(6_000)
        let folder = try XCTUnwrap(ProjectActivityImageFolder(in: parent)), file = try XCTUnwrap(folder.write(bytes))
        ProjectActivityImageFolder.queue.sync {}
        XCTAssertFalse(manager.fileExists(atPath: left.path))
        let second = try XCTUnwrap(ProjectActivityImageFolder(in: parent))
        ProjectActivityImageFolder.queue.sync {}
        XCTAssertEqual(try Data(contentsOf: file), bytes, "Another LAD that is running keeps its files")
        XCTAssertEqual(Set(try manager.contentsOfDirectory(atPath: parent.path)),
                       [folder.url.lastPathComponent, second.url.lastPathComponent, "Notes"])
        XCTAssertEqual(try manager.attributesOfItem(atPath: folder.url.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertNil(ProjectActivityImageFolder(in: notes), "Without a folder, images stay in memory")
    }

    func testACopyOfALockedOrMissingFile() throws {
        let folder = try XCTUnwrap(ProjectActivityImageFolder(in: root.appendingPathComponent("Open Images", isDirectory: true)))
        let bytes = png(5_000), source = root.appendingPathComponent("Locked")
        try bytes.write(to: source)
        XCTAssertEqual(chflags(source.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(source.path, 0) }
        let copy = try XCTUnwrap(folder.copy(of: source, byteCount: bytes.count))
        XCTAssertEqual(try Data(contentsOf: copy), bytes)
        XCTAssertEqual(unlink(copy.path), 0, "LAD can remove it")
        XCTAssertNil(folder.copy(of: source, byteCount: 4_999))
        XCTAssertNil(folder.copy(of: root.appendingPathComponent("Missing"), byteCount: 1))
        ProjectActivityImageFolder.queue.sync {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.url.path), [])
    }

    // MARK: -

    private func png(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, count) }
        data.replaceSubrange(0..<8, with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        return data
    }

    private func event(_ id: String, _ image: ProjectActivityImage) -> ProjectActivityEvent {
        ProjectActivityEvent(id: id, category: "tool", title: "lad_render", status: "completed", image: image)
    }

    private func design(_ images: [Data], projectID: UUID = UUID()) -> LADProject {
        LADProject(messages: [], revisions: [], selectedRevisionID: nil, projectID: projectID, taskAudits: [
            task(images.enumerated().map { event("render-\($0)", ProjectActivityImage($1)) })
        ])
    }

    private func task(_ events: [ProjectActivityEvent]) -> ProjectTaskAudit {
        ProjectTaskAudit(status: "completed", events: events,
                         externalClient: ProjectExternalAgentIdentity(clientID: "helper", name: "Helper"), request: "Make a bracket")
    }

    private func images(of project: LADProject) -> [Data?] {
        (project.taskAudits ?? []).flatMap(\.events).filter { $0.image != nil }.map(\.imageData)
    }

    private func asset(_ image: Data, in package: URL) -> URL {
        let hash = SHA256.hexDigest(image)
        return package.appendingPathComponent("assets/sha256/\(hash.prefix(2))/\(hash)")
    }

    /// The design at a URL names the images and has each one's exact bytes.
    private func assertHolds(_ package: URL, _ images: [Data], _ message: String = "", line: UInt = #line) throws {
        for image in images { XCTAssertEqual(try Data(contentsOf: asset(image, in: package)), image, message, line: line) }
        ProjectPackage.clearSessionCache()
        let saved = Set(try ProjectStore.read(from: package).taskAudits!.flatMap(\.events).compactMap(\.image?.sha256))
        XCTAssertTrue(saved.isSuperset(of: images.map { SHA256.hexDigest($0) }), message, line: line)
    }

    private func identity(of file: URL) throws -> [Int] {
        var information = stat()
        guard lstat(file.path, &information) == 0 else { throw CocoaError(.fileNoSuchFile) }
        return [Int(information.st_ino), information.st_mtimespec.tv_sec, information.st_mtimespec.tv_nsec]
    }

    private func openImages() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: try XCTUnwrap(ProjectActivityImageFolder.shared).url.path))
    }

    private func removeOpenImages() throws {
        let folder = try XCTUnwrap(ProjectActivityImageFolder.shared).url
        for name in try openImages() { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
    }

    private func footprint() throws -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        XCTAssertEqual(result, KERN_SUCCESS)
        return Int(info.phys_footprint)
    }
}
