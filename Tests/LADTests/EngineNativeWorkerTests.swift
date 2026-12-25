import Foundation
import XCTest
@testable import LAD

/// Native-geometry requests share one long-lived worker per engine.
final class EngineNativeWorkerTests: XCTestCase {
    private func requireRuntime() throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for the long-lived native worker tests.")
        }
    }

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-native-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    @MainActor
    func testMeasurementsAndExportsShareOneWorkerUntilItStops() async throws {
        try requireRuntime()
        let engine = EngineService()
        let spec = ModelSpec(title: "Two boxes", summary: "Separate solids for an exact distance.", units: "mm", script: """
        result = cq.Compound.makeCompound([cq.Solid.makeBox(1, 1, 1), cq.Solid.makeBox(1, 1, 1, pnt=cq.Vector(3, 0, 0))])
        """)
        let python = EngineService.defaultPython
        let preview = try await engine.buildPreview(spec, python: python, threads: 2)
        XCTAssertEqual(preview.solids, 2)
        for _ in 0..<2 {
            let report = try await engine.measure(preview, features: [], solids: [0, 1], python: python, threads: 2)
            let points = try XCTUnwrap(report.closestPoints)
            XCTAssertEqual(points[1][0] - points[0][0], 2, accuracy: 1e-7)
        }
        let step = try await engine.exportSTEP(preview, solidIndices: [1], python: python, threads: 2)
        XCTAssertTrue(String(decoding: step.prefix(64), as: UTF8.self).contains("ISO-10303-21"))
        var launches = await engine.native.launches
        XCTAssertEqual(launches, 1, "Measurements and exports reuse the same worker process.")

        await engine.native.stop()
        _ = try await engine.measure(preview, features: [], solids: [0, 1], python: python, threads: 2)
        launches = await engine.native.launches
        XCTAssertEqual(launches, 2, "A stopped worker restarts for the next request.")
    }

    func testIdleWorkerExitsAndCanceledCallersReturnPromptly() async throws {
        try requireRuntime()
        let python = try await CADRuntimeManager.resolvePython(EngineService.defaultPython)
        let worker = CADNativeWorker(temporaryDirectory: try folder(), idleTimeout: .milliseconds(300))
        func runtimeRequest() async throws -> EngineBuildArtifacts {
            let request = try await worker.requestFolder()
            try Data(#"{"operation":"runtime"}"#.utf8).write(to: request.folder.appendingPathComponent("request.json"))
            return request
        }
        let first = try await runtimeRequest()
        let reply = try await worker.perform(folder: first.folder, threads: 1, python: python)
        XCTAssertEqual(reply.status, "complete")
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.folder.appendingPathComponent("result.json").path))
        var running = await worker.isRunning
        XCTAssertTrue(running)

        let abandoned = try await runtimeRequest()
        let canceled = Task { try await worker.perform(folder: abandoned.folder, threads: 1, python: python) }
        canceled.cancel()
        do { _ = try await canceled.value; XCTFail("A canceled request must not report a result.") }
        catch { XCTAssertTrue(error is CancellationError) }
        let second = try await runtimeRequest()
        let next = try await worker.perform(folder: second.folder, threads: 1, python: python)
        XCTAssertEqual(next.status, "complete", "A canceled request releases the worker for the next one.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.folder.appendingPathComponent("result.json").path))
        withExtendedLifetime(abandoned) {}

        try await Task.sleep(for: .seconds(1.5))
        running = await worker.isRunning
        XCTAssertFalse(running, "An idle worker exits.")
        let launches = await worker.launches
        XCTAssertEqual(launches, 1)
    }

    /// The idle timers a worker starts. One ends when the worker cancels it,
    /// or when the test lets its time run out.
    private final class IdleTimers: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [Int: CheckedContinuation<Void, Error>] = [:]
        private var running = Set<Int>()
        private var held = false
        private var started = 0

        func wait() async throws {
            let id = lock.withLock { started += 1; running.insert(started); return started }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    lock.lock()
                    guard running.contains(id) else { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
                    waiting[id] = continuation
                    lock.unlock()
                }
            } onCancel: {
                lock.lock()
                guard !held else { lock.unlock(); return }
                running.remove(id)
                let continuation = waiting.removeValue(forKey: id)
                lock.unlock()
                continuation?.resume(throwing: CancellationError())
            }
        }

        /// From now on the running timer has run out, but the worker has not
        /// heard of it: canceling it comes too late.
        func hold() { lock.withLock { held = true } }

        /// Let the time of the oldest running timer run out.
        func runOut() {
            lock.lock()
            held = false
            let id = running.min() ?? 0
            running.remove(id)
            let continuation = waiting.removeValue(forKey: id)
            lock.unlock()
            continuation?.resume()
        }

        /// Of `started` timers, `count` still run once the canceled ones ended.
        func assertRunning(_ count: Int, of started: Int, _ message: String = "", line: UInt = #line) async throws {
            func state() -> [Int] { lock.withLock { [running.count, waiting.count, self.started] } }
            let deadline = ContinuousClock.now + .seconds(5)
            while state() != [count, count, started], ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(state(), [count, count, started], message, line: line)
        }
    }

    /// The worker has one idle timer while it waits for its next request, and
    /// none during a request or once it ended.
    func testOnlyAnIdleWorkerHasATimerAndOnlyOne() async throws {
        try requireRuntime()
        let python = try await CADRuntimeManager.resolvePython(EngineService.defaultPython)
        let timers = IdleTimers()
        let worker = CADNativeWorker(temporaryDirectory: try folder(), cancellationGrace: .milliseconds(50),
                                     idleWait: { _ in try await timers.wait() })
        func request(_ operation: String = "runtime") async throws -> EngineBuildArtifacts {
            let request = try await worker.requestFolder()
            try Data(#"{"operation":"\#(operation)"}"#.utf8).write(to: request.folder.appendingPathComponent("request.json"))
            return request
        }
        @discardableResult
        func perform(_ request: EngineBuildArtifacts) async throws -> String {
            try await worker.perform(folder: request.folder, threads: 1, python: python).status
        }
        /// A request that never ends, as nobody writes the pipe it reads.
        func stuck() async throws -> (request: EngineBuildArtifacts, task: Task<String, Error>, pid: pid_t) {
            let others = Set(EngineProcessGuardTests.children(of: getpid()))
            let request = try await worker.requestFolder()
            XCTAssertEqual(mkfifo(request.folder.appendingPathComponent("request.json").path, 0o600), 0)
            let task = Task { try await perform(request) }
            while await !worker.isRunning { try await Task.sleep(for: .milliseconds(5)) }
            return (request, task, Set(EngineProcessGuardTests.children(of: getpid())).subtracting(others).first ?? 0)
        }
        func performCanceled() async throws {
            let request = try await request()
            let canceled = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await perform(request)
            }
            do { _ = try await canceled.value; XCTFail("A canceled request must not report a result.") }
            catch { XCTAssertTrue(error is CancellationError) }
        }

        try await perform(request())
        try await timers.assertRunning(1, of: 1)
        try await performCanceled()
        try await timers.assertRunning(1, of: 2, "A request canceled before it starts leaves no earlier timer.")

        let together = try await [request(), request("unknown"), request()]
        let statuses = try await withThrowingTaskGroup(of: String.self) { group in
            for request in together { group.addTask { try await perform(request) } }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        XCTAssertEqual(statuses.sorted(), ["complete", "complete", "error"])
        try await timers.assertRunning(1, of: 3, "Requests that follow each other at once leave one timer after the last.")
        var launches = await worker.launches
        XCTAssertEqual(launches, 1)

        // Canceled as it runs, with another request waiting behind it.
        let abandoned = try await stuck()
        try await timers.assertRunning(0, of: 3, "A worker at work has no timer.")
        let waiting = try await request()
        let behind = Task { try await perform(waiting) }
        try await performCanceled()
        abandoned.task.cancel()
        _ = await abandoned.task.result
        let status = try await behind.value
        XCTAssertEqual(status, "complete")
        try await timers.assertRunning(1, of: 4)
        launches = await worker.launches
        XCTAssertEqual(launches, 2)

        await worker.stop()
        try await timers.assertRunning(0, of: 4, "A stopped worker has no timer.")
        let dying = try await stuck()
        XCTAssertGreaterThan(dying.pid, 0)
        Darwin.kill(dying.pid, SIGKILL)
        _ = await dying.task.result
        try await timers.assertRunning(0, of: 4, "A worker that ended during a request has no timer.")

        let others = Set(EngineProcessGuardTests.children(of: getpid()))
        try await perform(request())
        for pid in Set(EngineProcessGuardTests.children(of: getpid())).subtracting(others) { Darwin.kill(pid, SIGKILL) }
        while await worker.isRunning { try await Task.sleep(for: .milliseconds(5)) }
        try await performCanceled()
        try await timers.assertRunning(0, of: 5, "A request canceled before it starts leaves no timer for a worker that ended.")

        try await perform(request())
        try await timers.assertRunning(1, of: 6)
        timers.runOut()
        while await worker.isRunning { try await Task.sleep(for: .milliseconds(5)) }
        launches = await worker.launches
        XCTAssertEqual(launches, 5)
    }

    /// The time of the timer runs out just as another request begins, and the
    /// worker hears of it only after that request.
    func testATimerThatRanOutAsARequestBeganDoesNotStopTheWorkerAfterIt() async throws {
        try requireRuntime()
        let python = try await CADRuntimeManager.resolvePython(EngineService.defaultPython)
        let timers = IdleTimers()
        let worker = CADNativeWorker(temporaryDirectory: try folder(), idleWait: { _ in try await timers.wait() })
        for number in 1...2 {
            let request = try await worker.requestFolder()
            try Data(#"{"operation":"runtime"}"#.utf8).write(to: request.folder.appendingPathComponent("request.json"))
            _ = try await worker.perform(folder: request.folder, threads: 1, python: python)
            if number == 1 {
                try await timers.assertRunning(1, of: 1)
                timers.hold()
            }
        }
        timers.runOut()
        for _ in 0..<50 {
            guard await worker.isRunning else { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let running = await worker.isRunning
        XCTAssertTrue(running, "The worker is idle for only a moment.")
        await worker.stop()
    }

    /// A request over its time or memory limit fails clearly without stopping
    /// the requests after it.
    @MainActor
    func testARequestOverItsLimitsFailsAndTheNextStartsAFreshWorker() async throws {
        try requireRuntime()
        let engine = EngineService(), python = EngineService.defaultPython
        func assertStopped(_ kind: EngineBuildFailure.Kind, _ message: String, line: UInt = #line) async {
            do { _ = try await engine.runtimeInfo(python: python, threads: 1); XCTFail("The request must be stopped.", line: line) }
            catch let failure as EngineBuildFailure {
                XCTAssertEqual(failure.kind, kind, line: line)
                XCTAssertEqual(failure.message, message, line: line)
                XCTAssertFalse(failure.isRepairable, line: line)
            } catch { XCTFail("Unexpected error: \(error)", line: line) }
        }
        // Loading the CAD runtime alone exceeds both limits.
        let limits = engine.resourceLimits
        engine.resourceLimits.nativeRequestTime = .milliseconds(100)
        await assertStopped(.timeout, "The CAD engine could not inspect the CAD runtime within 0 seconds. Simplify the design and try again.")
        engine.resourceLimits = limits
        engine.resourceLimits.memoryBytes = 32 << 20
        await assertStopped(.resources, "The CAD engine could not inspect the CAD runtime without using more than 32 MB of memory. Simplify the design and try again.")
        engine.resourceLimits = limits
        _ = try await engine.runtimeInfo(python: python, threads: 1)
        let launches = await engine.native.launches
        XCTAssertEqual(launches, 3)
        XCTAssertEqual(limits.nativeRequestTime, .seconds(3_600), "Agents wait up to an hour for a motion check.")
    }

    /// A worker that crashes in a design's exact checks fails the design, but
    /// not for good: another worker can check it again. When another program
    /// ends the worker, the design is not to blame.
    @MainActor
    func testACrashInADesignsChecksIsItsRepairableFailure() async throws {
        try requireRuntime()
        let engine = EngineService(), python = EngineService.defaultPython
        let preview = try await engine.buildPreview(ModelSpec(title: "Box", summary: "A box.", units: "mm",
                                                              script: "result = cq.Solid.makeBox(1, 2, 3)"),
                                                    python: python, threads: 1, verifyLater: true)
        while !engine.hasPreparedBuildWorker { try await Task.sleep(for: .milliseconds(10)) }
        /// The error of the design's checks once `signal` ends the new worker running them.
        func error(endingWith signal: Int32) async throws -> Error {
            let others = Set(EngineProcessGuardTests.children(of: getpid()))
            let serving = Task { try await engine.verified(preview, python: python, threads: 1) }
            while await !engine.verifier.isRunning { try await Task.sleep(for: .milliseconds(10)) }
            let started = Set(EngineProcessGuardTests.children(of: getpid())).subtracting(others)
            XCTAssertEqual(started.count, 1)
            for pid in started { Darwin.kill(pid, signal) }
            let result = await serving.result
            guard case .failure(let error) = result else { throw LADError.message("The ended worker's request succeeded.") }
            return error
        }

        let crashed = try await error(endingWith: SIGSEGV)
        XCTAssertEqual((crashed as? EngineBuildFailure)?.isRepairable, true)
        XCTAssertEqual(crashed.localizedDescription, "The CAD engine could not verify this design.\n\n"
                       + "The CAD kernel crashed on the geometry the design returned (segmentation fault).")
        let killed = try await error(endingWith: SIGKILL)
        XCTAssertEqual((killed as? EngineBuildFailure)?.kind, .engine)
        XCTAssertEqual(killed.localizedDescription, "The CAD engine could not verify this design.\n\n"
                       + "macOS or another program stopped the CAD engine before it finished.")
        let validated = try await engine.verified(preview, python: python, threads: 1)
        XCTAssertEqual(validated.validatedHash, preview.pendingValidationHash)
    }

    /// Exact checks run one at a time. Those of a design nobody holds anymore
    /// are skipped, and those nobody waits for give way to a design waiting to
    /// be accepted.
    @MainActor
    func testVerificationsOfReleasedAndEarlierDesignsGiveWay() async throws {
        try requireRuntime()
        let engine = EngineService(), python = EngineService.defaultPython
        func candidate(_ size: Int) async throws -> PreviewMesh {
            try await engine.buildPreview(ModelSpec(title: "Box", summary: "A box.", units: "mm",
                                                    script: "result = cq.Solid.makeBox(\(size), 1, 1)"),
                                          python: python, threads: 1, verifyLater: true)
        }
        let first = try await candidate(1), second = try await candidate(2)
        var released: PreviewMesh? = try await candidate(3)

        // Reading its request from a pipe nobody writes keeps the verifier busy.
        let stuck = try await engine.verifier.requestFolder()
        XCTAssertEqual(mkfifo(stuck.folder.appendingPathComponent("request.json").path, 0o600), 0)
        let resolved = try await CADRuntimeManager.resolvePython(python)
        let blocking = Task { try await engine.verifier.perform(folder: stuck.folder, threads: 1, python: resolved) }
        while await !engine.verifier.isRunning { try await Task.sleep(for: .milliseconds(10)) }

        let ended = expectation(description: "The released design's checks ended while the verifier was busy.")
        let abandoned = try XCTUnwrap(engine.startVerification(try XCTUnwrap(released), python: python, threads: 1))
        Task {
            if case .failure(let error) = await abandoned.result, error is CancellationError { ended.fulfill() }
        }
        released = nil
        await fulfillment(of: [ended], timeout: 20)

        let earlier = try XCTUnwrap(engine.startVerification(first, python: python, threads: 1))
        let accepting = Task { try await engine.verified(second, python: python, threads: 1) }
        try await Task.sleep(for: .milliseconds(200))
        blocking.cancel()
        let accepted = try await accepting.value
        XCTAssertEqual(accepted.validatedHash, second.pendingValidationHash)
        if case .success = await earlier.result { XCTFail("Checks nobody waits for must not delay the accepted design.") }
        // They start again once the earlier design is wanted after all.
        let restored = try await engine.verified(first, python: python, threads: 1)
        XCTAssertEqual(restored.validatedHash, first.pendingValidationHash)
        withExtendedLifetime(stuck) {}
    }

    /// Design programs write the solids this worker reads, so it runs in their
    /// sandbox: a request outside its own scratch root cannot be read, and
    /// nothing is written there.
    func testWorkerCanReachOnlyItsOwnScratchRoot() async throws {
        try requireRuntime()
        let python = try await CADRuntimeManager.resolvePython(EngineService.defaultPython)
        let worker = CADNativeWorker(temporaryDirectory: try folder())
        let request = Data(#"{"operation":"runtime"}"#.utf8)
        let inside = try await worker.requestFolder()
        try request.write(to: inside.folder.appendingPathComponent("request.json"))
        let reply = try await worker.perform(folder: inside.folder, threads: 1, python: python)
        XCTAssertEqual(reply.status, "complete", reply.message ?? "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: inside.folder.appendingPathComponent("result.json").path))

        let outside = try EngineArtifact.canonicalDirectory(try folder())
        try request.write(to: outside.appendingPathComponent("request.json"))
        let denied = try await worker.perform(folder: outside, threads: 1, python: python)
        XCTAssertEqual(denied.status, "error")
        XCTAssertTrue(denied.message?.contains("Operation not permitted") == true, denied.message ?? "")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), ["request.json"])
        await worker.stop()
    }
}
