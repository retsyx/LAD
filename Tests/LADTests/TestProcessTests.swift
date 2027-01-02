import Foundation
import Metal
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

    /// Processes that share Metal's shader cache can crash each other.
    func testATestProcessKeepsItsShadersToItself() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal is unavailable.") }
        let name = "shader_\(UUID().uuidString.replacingOccurrences(of: "-", with: "_"))"
        _ = try device.makeLibrary(source: "kernel void \(name)(device float *a [[buffer(0)]]) { a[0] = 1; }", options: nil)
        let shaders = FileManager.default.temporaryDirectory.appendingPathComponent("Shaders", isDirectory: true)
        let files = FileManager.default.enumerator(at: shaders, includingPropertiesForKeys: nil)?.compactMap { ($0 as? URL)?.lastPathComponent }
        XCTAssertTrue(files?.contains("libraries.data") == true, "\(files ?? [])")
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
