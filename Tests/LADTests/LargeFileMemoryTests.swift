import Foundation
import XCTest
@testable import LAD

final class LargeFileMemoryTests: XCTestCase {
    /// A test runs in one autorelease pool, as a task does. What a reader
    /// leaves there stays in memory until the end.
    func testReadingALargeFileLeavesNoneOfItInMemory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-large-file-test-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try EngineArtifact.canonicalDirectory(root), size = 30 * 1_048_576
        func file(_ name: String) throws -> URL {
            let url = folder.appendingPathComponent(name)
            XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            // The bytes need no space on the disk.
            try handle.truncate(atOffset: UInt64(size))
            return url
        }

        let payload = CADRuntimePayload(formatVersion: 1, identifier: "test-runtime", architecture: CADRuntimePayload.hostArchitecture,
                                        pythonVersion: "3.11.18", archive: "payload.tar.gz", sha256: String(repeating: "0", count: 64))
        try JSONEncoder().encode(payload).write(to: folder.appendingPathComponent("manifest.json"))
        _ = try file(payload.archive)
        try assertNothingStays("the runtime archive") {
            XCTAssertThrowsError(try CADRuntimeInstaller.install(payloadDirectory: folder, installationRoot: folder.appendingPathComponent("Runtimes"))) {
                XCTAssertTrue($0.localizedDescription.contains("integrity check"))
            }
        }
        let geometry = try file("model.brep")
        try assertNothingStays("a result of the engine") {
            XCTAssertEqual(try EngineArtifact.read(geometry, in: folder, maximumBytes: size).count, size)
        }
        let workspace = try CADAgentWorkspace(directory: folder)
        try assertNothingStays("a file of the agent") {
            XCTAssertEqual(try workspace.read("model.brep", maximumBytes: size).count, size)
        }
        let image = try file("scan.bmp")
        try assertNothingStays("an attached image") { XCTAssertThrowsError(try SourceImport.load(urls: [image])) }
        _ = try file("project.json")
        try assertNothingStays("a design") { XCTAssertEqual(try ProjectPackage.rootData(from: folder).count, size) }
    }

    private func assertNothingStays(_ name: String, _ read: () throws -> Void) rethrows {
        func used() -> Int {
            var statistics = malloc_statistics_t()
            malloc_zone_statistics(nil, &statistics)
            return Int(statistics.size_in_use)
        }
        let before = used()
        try read()
        XCTAssertLessThan((used() - before) / 1_048_576, 8, "Reading \(name) left megabytes in memory")
    }
}
