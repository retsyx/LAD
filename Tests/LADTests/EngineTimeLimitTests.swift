import Darwin
import Foundation
import XCTest
@testable import LAD

/// Time limits count only the time the Mac is awake, as nothing is computed
/// while it sleeps.
final class EngineTimeLimitTests: XCTestCase {
    /// A clock that goes on by `step` each time it is read.
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock(), step: Duration
        private var time = Duration.zero

        init(step: Duration) { self.step = step }

        @Sendable func now() -> Duration { lock.withLock { time += step; return time } }
    }

    /// `mach_absolute_time` does not count the time the Mac sleeps.
    func testTheClockOfTheLimitsStopsWhileTheMacSleeps() {
        var base = mach_timebase_info_data_t()
        XCTAssertEqual(mach_timebase_info(&base), KERN_SUCCESS)
        func awake() -> Duration { .nanoseconds(mach_absolute_time() * UInt64(base.numer) / UInt64(base.denom)) }
        let before = awake(), now = AwakeTime.now(), after = awake()
        XCTAssertGreaterThanOrEqual(now, before - .microseconds(1))
        XCTAssertLessThanOrEqual(now, after + .microseconds(1))
    }

    /// Limits of a second, on work that takes longer: loading CAD alone does.
    @MainActor
    func testBuildsAndRequestsAreLimitedByThatClockAlone() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for time limits of the CAD engine.")
        }
        let engine = EngineService(), python = EngineService.defaultPython
        engine.resourceLimits.processTime = .seconds(1)
        engine.resourceLimits.nativeRequestTime = .seconds(1)
        let box = ModelSpec(title: "Box", summary: "A box.", units: "mm", script: """
        import time
        time.sleep(1.5)
        result = cq.Solid.makeBox(2, 3, 4)
        """)

        engine.awakeTime = Clock(step: .zero).now
        let start = ContinuousClock.now
        let preview = try await engine.buildPreview(box, python: python, threads: 1)
        XCTAssertEqual(preview.volume, 24, accuracy: 1e-9)
        XCTAssertGreaterThan(ContinuousClock.now - start, .seconds(1.5))
        _ = try await engine.runtimeInfo(python: python, threads: 1)

        engine.awakeTime = Clock(step: .seconds(1)).now
        await engine.native.stop()
        for (what, work) in [("a build", { _ = try await engine.buildPreview(box, python: python, threads: 1) }),
                             ("a request", { _ = try await engine.runtimeInfo(python: python, threads: 1) })] as [(String, @MainActor () async throws -> Void)] {
            do { try await work(); XCTFail("The time of \(what) is over.") }
            catch let failure as EngineBuildFailure { XCTAssertEqual(failure.kind, .timeout, what) }
        }
    }
}
