import Darwin
import Foundation
import XCTest
@testable import LAD

/// A canceled build ends its process at once, whatever that is doing, and
/// leaves nothing that delays, stops or outlives other builds.
final class EngineBuildCancellationTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for builds that are canceled.")
        }
        root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-canceled-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws { if let root { HostileFolder.remove(root) } }

    @MainActor
    func testACanceledBuildEndsItsProcessWhateverThatIsDoing() async throws {
        let pipes = Self.openPipes
        for ahead in [true, false] {
            for stage in [Stage.asking, .loading, .running] {
                for byItsCaller in [true, false] {
                    let what = "\(ahead ? "worker started ahead" : "new worker"), \(stage), canceled \(byItsCaller ? "by its caller" : "with its engine")"
                    let engine = EngineService(temporaryDirectory: root)
                    let build = try await start(engine, ahead: ahead, until: stage)
                    if byItsCaller { build.task.cancel() } else { engine.cancel() }
                    try await assertEnded(build, what)
                    if ahead, byItsCaller {
                        let next = try await engine.buildPreview(Self.box, python: EngineService.defaultPython, threads: 1)
                        XCTAssertEqual(next.volume, 24, accuracy: 1e-9, what)
                    }
                }
            }
        }
        try await waitUntil("every folder is removed") { try self.folders().isEmpty }
        try await waitUntil("every pipe is closed") { Self.openPipes <= pipes }
    }

    /// A build that gives way to another while its worker loads stays ended,
    /// and the engine still stops the one that took its place.
    @MainActor
    func testABuildThatGaveWayDoesNotTakeThePlaceOfTheNext() async throws {
        let engine = EngineService(temporaryDirectory: root)
        let first = try await start(engine, ahead: true, until: .loading)
        let second = try await start(engine, ahead: false, until: .running)
        try await assertEnded(first, "the build that gave way")
        XCTAssertTrue(Self.isAlive(second.pid))
        engine.cancel()
        try await assertEnded(second, "the build that took its place")
    }

    @MainActor
    func testCancelingABuildStopsNoOther() async throws {
        let engines = [EngineService(temporaryDirectory: root), EngineService(temporaryDirectory: root)]
        let canceled = try await start(engines[0], ahead: true, until: .loading)
        let other = try await start(engines[1], ahead: true, until: .running)
        engines[0].cancel()
        try await assertEnded(canceled, "the canceled build")
        for folder in try folders(with: "ran") { try Data().write(to: folder.appendingPathComponent("finish")) }
        let finished = try await other.task.value
        XCTAssertEqual(finished.volume, 24, accuracy: 1e-9)
    }

    // MARK: -

    private enum Stage { case asking, loading, running }

    private struct Build {
        let task: Task<PreviewMesh, Error>
        /// Its process, or 0 if it had none yet.
        let pid: pid_t
    }

    private static let box = ModelSpec(title: "Box", summary: "A box.", units: "mm", script: "result = cq.Solid.makeBox(2, 3, 4)")

    /// A build whose program goes on until its folder holds `finish`, brought
    /// to `stage` by a worker started `ahead` of it or for it. A worker that is
    /// loading is stopped, so it still loads when the build is canceled.
    @MainActor
    private func start(_ engine: EngineService, ahead: Bool, until stage: Stage) async throws -> Build {
        let program = ModelSpec(title: "Box", summary: "A box.", units: "mm", script: """
        import os, time
        folder = os.environ["LAD_MODEL_OUTPUT"]
        open(os.path.join(folder, "ran"), "w").close()
        while not os.path.exists(os.path.join(folder, "finish")): time.sleep(0.01)
        \(Self.box.script)
        """)
        let earlier = Set(EngineProcessGuardTests.children(of: getpid())), others = try folders(with: "request.json")
        var pid: pid_t = 0
        func findProcess() async throws {
            try await waitUntil("its process starts") {
                pid = Set(EngineProcessGuardTests.children(of: getpid())).subtracting(earlier).first ?? 0
                return pid != 0
            }
            if stage == .loading { Darwin.kill(pid, SIGSTOP) }
        }
        if ahead {
            engine.prepareBuildWorker(python: EngineService.defaultPython)
            try await findProcess()
            try await waitUntil("the worker is ready for its build") { engine.hasPreparedBuildWorker }
        }
        var asked = false
        let task = Task { @MainActor in
            asked = true
            return try await engine.buildPreview(program, python: EngineService.defaultPython, threads: 1)
        }
        while !asked { await Task.yield() }
        if stage != .asking {
            if !ahead { try await findProcess() }
            let file = stage == .running ? "ran" : "request.json"
            try await waitUntil("it is \(stage)") { try !self.folders(with: file).subtracting(others).isEmpty }
        }
        return Build(task: task, pid: pid)
    }

    @MainActor
    private func assertEnded(_ build: Build, _ what: String, line: UInt = #line) async throws {
        let ended = ResultHandoff<Result<PreviewMesh, Error>>()
        let waiting = Task { ended.resume(with: .success(await build.task.result)) }
        let limit = Task { try await Task.sleep(for: .seconds(15)); ended.resume(with: .failure(LADError.message("The build goes on."))) }
        defer { waiting.cancel(); limit.cancel() }
        do {
            if case .failure(let error) = try await ended.value() { XCTAssertTrue(error is CancellationError, "\(what): \(error)", line: line) }
            else { XCTFail("\(what): the build succeeded.", line: line) }
        } catch {
            XCTFail("\(what): \(error.localizedDescription)", line: line)
            build.task.cancel()
        }
        guard build.pid != 0 else { return }
        let gone = ContinuousClock.now + .seconds(15)
        while Self.isAlive(build.pid), ContinuousClock.now < gone { try await Task.sleep(for: .milliseconds(10)) }
        if Self.isAlive(build.pid) {
            XCTFail("\(what): its process still runs.", line: line)
            Darwin.kill(build.pid, SIGKILL)
        }
    }

    private static func isAlive(_ pid: pid_t) -> Bool { Darwin.kill(pid, 0) == 0 }

    /// How many ends of pipes, named ones too, this process holds open.
    private static var openPipes: Int {
        (0..<getdtablesize()).count {
            var info = stat()
            return fstat($0, &info) == 0 && info.st_mode & S_IFMT == S_IFIFO
        }
    }

    /// The build folders, or those that hold a file of this name.
    private func folders(with name: String? = nil) throws -> Set<URL> {
        try Set(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { folder in
            name.map { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) } ?? true
        })
    }

    @MainActor
    private func waitUntil(_ what: String, line: UInt = #line, _ condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while try !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Waited in vain until \(what).", line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
