import Foundation
import XCTest

/// A small disk image in a format of the user's own drives, mounted out of
/// Finder's sight while a test runs.
enum TestVolume {
    static let exFAT = "ExFAT"
    static let fat32 = "MS-DOS FAT32"
    static let hfs = "HFS+"

    static func mount(_ format: String, in test: XCTestCase) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-volume-\(UUID())", isDirectory: true)
        let image = folder.appendingPathComponent("volume.dmg"), root = folder.appendingPathComponent("volume", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        test.addTeardownBlock {
            _ = try? hdiutil(["detach", root.path, "-force"])
            try? FileManager.default.removeItem(at: folder)
        }
        guard try hdiutil(["create", "-size", "64m", "-fs", format, "-volname", "LADTEST", image.path]), try attach(root) else {
            throw XCTSkip("This Mac can't make a \(format) volume here.")
        }
        return root
    }

    /// Disconnects a mounted volume without notice.
    static func disconnect(_ root: URL) throws {
        guard try hdiutil(["detach", root.path, "-force"]) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Connects it again, at the same place or for a moment at another.
    static func reconnect(_ root: URL, at place: URL? = nil, readOnly: Bool = false) throws {
        guard try attach(root, at: place ?? root, readOnly: readOnly) else { throw CocoaError(.fileReadUnknown) }
    }

    /// Another disk with the identity of a disconnected one.
    static func twin(of root: URL, in test: XCTestCase) throws -> URL {
        let folder = root.deletingLastPathComponent(), other = folder.deletingLastPathComponent().appendingPathComponent("LAD-volume-\(UUID())", isDirectory: true)
        test.addTeardownBlock {
            _ = try? hdiutil(["detach", other.appendingPathComponent(root.lastPathComponent).path, "-force"])
            try? FileManager.default.removeItem(at: other)
        }
        try FileManager.default.copyItem(at: folder, to: other)
        let place = other.appendingPathComponent(root.lastPathComponent, isDirectory: true)
        try reconnect(place)
        return place
    }

    /// Takes all the space there is, until the file returned is removed.
    static func fill(_ root: URL) throws -> URL {
        let filler = root.appendingPathComponent("filler")
        FileManager.default.createFile(atPath: filler.path, contents: nil)
        let file = try FileHandle(forWritingTo: filler)
        for size in [1_048_576, 4_096, 512] { while (try? file.write(contentsOf: Data(count: size))) != nil {} }
        try? file.close()
        return filler
    }

    private static func attach(_ root: URL, at place: URL? = nil, readOnly: Bool = false) throws -> Bool {
        let image = root.deletingLastPathComponent().appendingPathComponent("volume.dmg")
        return try hdiutil(["attach", image.path, "-nobrowse", "-noautoopen", "-mountpoint", (place ?? root).path] + (readOnly ? ["-readonly"] : []))
    }

    private static func hdiutil(_ arguments: [String]) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
