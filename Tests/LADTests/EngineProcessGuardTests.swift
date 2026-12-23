import Darwin
import Foundation
import XCTest
@testable import LAD

/// No engine process outlives LAD, however LAD ends and whatever a design's
/// program does. A second test process stands in for LAD.
final class EngineProcessGuardTests: XCTestCase {
    private static let hostFolder = "LAD_ENGINE_HOST_FOLDER"

    func testForceQuittingEndsEveryEngineProcess() async throws {
        try await assertNothingOutlivesAHost { host, _ in Darwin.kill(host, SIGKILL) }
    }

    func testQuittingEndsEveryEngineProcess() async throws {
        try await assertNothingOutlivesAHost { _, root in
            try Data().write(to: root.appendingPathComponent("quit"))
        }
    }

    /// The host's side: every kind of engine process, each unable or unwilling
    /// to end by itself, until the test ends this process or tells it to quit.
    @MainActor
    func testHost() async throws {
        guard let path = ProcessInfo.processInfo.environment[Self.hostFolder] else {
            throw XCTSkip("Runs in the process the other tests end.")
        }
        let root = URL(fileURLWithPath: path), python = EngineService.defaultPython
        let programs = [
            // Tries to end or stop the processes that watch it, then stays.
            """
            open("running", "w").close()
            while not os.path.exists("watchers"): time.sleep(0.01)
            for watcher in map(int, open("watchers").read().split()):
                for number in signal.SIGKILL, signal.SIGSTOP:
                    try: os.kill(watcher, number)
                    except OSError: pass
                ctypes.CDLL(None).pid_suspend(watcher)
            open("tried", "w").close()
            while True: time.sleep(0.01)
            """,
            // Becomes another program.
            """
            open("running", "w").close()
            os.execv(sys.executable, [sys.executable, "-c", "import time\\nwhile True: time.sleep(0.01)"])
            """,
            // Stays in one native call that lets no other Python thread run.
            """
            open("running", "w").close()
            ctypes.PyDLL(None).sleep(100000)
            """
        ].map { """
            import ctypes, os, signal, sys, time
            os.chdir(os.environ["LAD_MODEL_OUTPUT"])
            for number in range(1, 32):
                try: signal.signal(number, signal.SIG_IGN)
                except (OSError, ValueError): pass
            \($0)
            """ }
        let engines = programs.map { _ in EngineService(temporaryDirectory: root) } + [EngineService(temporaryDirectory: root)]
        // The last program runs in a worker started ahead of it, and the last
        // engine keeps such a worker waiting.
        for engine in engines.suffix(2) { engine.prepareBuildWorker(python: python) }
        while !engines.suffix(2).allSatisfy(\.hasPreparedBuildWorker) { try await Task.sleep(for: .milliseconds(20)) }
        for (engine, program) in zip(engines, programs) {
            let spec = ModelSpec(title: "Endless", summary: "Never ends.", units: "mm", script: program)
            Task { _ = try? await engine.buildPreview(spec, python: python, threads: 1) }
        }
        // A native request that never ends: nobody writes the pipe it reads.
        let verifier = engines[0].verifier
        let stuck = try await verifier.requestFolder()
        XCTAssertEqual(mkfifo(stuck.folder.appendingPathComponent("request.json").path, 0o600), 0)
        let resolved = try await CADRuntimeManager.resolvePython(python)
        Task { _ = try? await verifier.perform(folder: stuck.folder, threads: 1, python: resolved) }
        while await !verifier.isRunning { try await Task.sleep(for: .milliseconds(20)) }
        try Data().write(to: root.appendingPathComponent("ready"))

        while !FileManager.default.fileExists(atPath: root.appendingPathComponent("quit").path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        withExtendedLifetime((engines, stuck)) { exit(0) }
    }

    /// A process that ends first takes its watcher with it, and one that is
    /// still running when LAD lets go is killed. Not async: Foundation reports
    /// a process's end to the thread that launched it.
    func testAProcessAndItsWatcherEndTogether() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-guard-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        for endsItself in [true, false] {
            let process = Process(), log = folder.appendingPathComponent("stderr-\(endsItself).log")
            let processGuard = EngineProcessGuard(process, executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "echo \"$0\" >&2; read -r line; exit 3", "it's a \"log\""], log: log)
            let input = Pipe()
            process.standardInput = input
            try process.run()
            let launched = ContinuousClock.now + .seconds(20)
            while Self.children(of: process.processIdentifier).isEmpty || ((try? Data(contentsOf: log))?.isEmpty ?? true),
                  ContinuousClock.now < launched { Thread.sleep(forTimeInterval: 0.01) }
            let watchers = Self.children(of: process.processIdentifier)
            XCTAssertEqual(watchers.count, 1)
            if endsItself { try input.fileHandleForWriting.close() } else { processGuard.end() }
            process.waitUntilExit()
            processGuard.end()
            XCTAssertEqual(process.terminationReason, endsItself ? .exit : .uncaughtSignal)
            XCTAssertEqual(process.terminationStatus, endsItself ? 3 : SIGKILL)
            XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), "it's a \"log\"\n")
            let ended = ContinuousClock.now + .seconds(20)
            while watchers.contains(where: Self.isAlive), ContinuousClock.now < ended { Thread.sleep(forTimeInterval: 0.01) }
            XCTAssertEqual(watchers.filter(Self.isAlive), [])
        }
    }

    private func assertNothingOutlivesAHost(ending end: (pid_t, URL) throws -> Void) async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to end processes that host CAD engines.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-engine-host-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { HostileFolder.remove(root) }
        let host = Process()
        host.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        host.arguments = ["-XCTest", "LADTests.EngineProcessGuardTests/testHost", Bundle(for: Self.self).bundlePath]
        host.environment = ProcessInfo.processInfo.environment.merging([Self.hostFolder: root.path]) { $1 }
        host.standardOutput = FileHandle.nullDevice
        host.standardError = FileHandle.nullDevice
        try host.run()
        var engines: [pid_t] = [], watchers: [pid_t] = []
        defer { for pid in [host.processIdentifier] + engines + watchers where Self.isAlive(pid) { Darwin.kill(pid, SIGKILL) } }

        /// Build folders whose program wrote `name`.
        func programs(that name: String) throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent(name).path) }
        }
        let started = ContinuousClock.now + .seconds(180)
        while ContinuousClock.now < started, host.isRunning {
            engines = Self.children(of: host.processIdentifier)
            if engines.count == 5, FileManager.default.fileExists(atPath: root.appendingPathComponent("ready").path),
               try programs(that: "running").count == 3 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(engines.count, 5, "Three programs, a waiting build worker and a native worker run.")
        watchers = engines.flatMap(Self.children)
        let running = try programs(that: "running")
        XCTAssertEqual(running.count, 3)
        for folder in running {
            try Data(watchers.map(String.init).joined(separator: " ").utf8)
                .write(to: folder.appendingPathComponent("watchers"), options: .atomic)
        }
        while ContinuousClock.now < started, try programs(that: "tried").isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(try programs(that: "tried").count, 1)
        XCTAssertEqual((engines + watchers).filter(Self.isAlive), engines + watchers)

        try end(host.processIdentifier, root)
        let ended = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < ended, host.isRunning || (engines + watchers).contains(where: Self.isAlive) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(engines.filter(Self.isAlive), [], "An engine process outlived its host.")
        XCTAssertEqual(watchers.filter(Self.isAlive), [])
        XCTAssertFalse(host.isRunning)
        // The next launch then finds and removes what they left.
        _ = EngineBuildArtifacts.removeAbandoned(in: root)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("LAD-build-") }, [])
    }

    private static func isAlive(_ pid: pid_t) -> Bool { Darwin.kill(pid, 0) == 0 }

    private static func children(of pid: pid_t) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 64)
        let count = proc_listchildpids(pid, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return pids.prefix(Int(max(count, 0))).sorted()
    }
}
