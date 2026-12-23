import Foundation
import XCTest

/// A small disk image in a format of the user's own drives, mounted out of
/// Finder's sight while a test runs.
enum TestVolume {
    static let exFAT = "ExFAT"
    static let fat32 = "MS-DOS FAT32"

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
    static func reconnect(_ root: URL, at place: URL? = nil) throws {
        guard try attach(root, at: place ?? root) else { throw CocoaError(.fileReadUnknown) }
    }

    private static func attach(_ root: URL, at place: URL? = nil) throws -> Bool {
        let image = root.deletingLastPathComponent().appendingPathComponent("volume.dmg")
        return try hdiutil(["attach", image.path, "-nobrowse", "-noautoopen", "-mountpoint", (place ?? root).path])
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
