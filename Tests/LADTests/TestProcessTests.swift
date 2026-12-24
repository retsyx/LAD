import Foundation
import XCTest

final class TestProcessTests: XCTestCase {
    private static let reportKey = "LAD_TEST_PROCESS_REPORT"

    /// Nothing a test process leaves in its temporary folder outlives it, not
    /// even locked files and those of a process that crashed. The test runs
    /// itself in such a process.
    func testATestProcessLeavesNothingInTheTemporaryFolder() async throws {
        if let report = ProcessInfo.processInfo.environment[Self.reportKey] { return try crashWithLockedFiles(reportingTo: report) }
        let manager = FileManager.default
        let shared = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath().path
        let own = manager.temporaryDirectory.resolvingSymlinksInPath()
        XCTAssertEqual(own.deletingLastPathComponent().path, shared)

        let report = manager.temporaryDirectory.appendingPathComponent("report")
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["-XCTest", "LADTests.TestProcessTests/testATestProcessLeavesNothingInTheTemporaryFolder", Bundle(for: Self.self).bundlePath]
        process.environment = ProcessInfo.processInfo.environment.merging([Self.reportKey: report.path]) { $1 }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
        let folder = try String(contentsOf: report, encoding: .utf8)
        XCTAssertNotEqual(folder, manager.temporaryDirectory.path)
        XCTAssertEqual(URL(fileURLWithPath: folder).deletingLastPathComponent().resolvingSymlinksInPath().path, shared)
        let deadline = ContinuousClock.now + .seconds(20)
        while manager.fileExists(atPath: folder), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(manager.fileExists(atPath: folder))
        XCTAssertTrue(manager.fileExists(atPath: own.path))
    }

    private func crashWithLockedFiles(reportingTo report: String) throws {
        let manager = FileManager.default
        let closed = manager.temporaryDirectory.appendingPathComponent("closed/inner", isDirectory: true)
        try manager.createDirectory(at: closed, withIntermediateDirectories: true)
        let locked = closed.appendingPathComponent("locked")
        try Data("locked".utf8).write(to: locked)
        try manager.setAttributes([.immutable: true], ofItemAtPath: locked.path)
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: closed.path)
        try manager.temporaryDirectory.path.write(toFile: report, atomically: true, encoding: .utf8)
        kill(getpid(), SIGKILL)
    }
}
