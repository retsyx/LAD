import Foundation
import XCTest
@testable import LAD

/// Agent and catalog loops wait on events, so the shared pipe helper must
/// return for each wake source and otherwise sleep until the deadline.
final class AgentProcessPipesTests: XCTestCase {
    private func idleProcess(_ script: String) throws -> (Process, AgentProcessPipes) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        let pipes = AgentProcessPipes(process)
        try process.run()
        pipes.configure()
        addTeardownBlock { pipes.shutdown { if process.isRunning { process.terminate() } } }
        return (process, pipes)
    }

    func testIdleWaitSleepsUntilItsDeadline() throws {
        let (_, pipes) = try idleProcess("exec sleep 30")
        let deadline = SuspendingClock.now + .milliseconds(300)
        var steps = 0
        while SuspendingClock.now < deadline {
            pipes.step(until: deadline) { _ in }
            steps += 1
        }
        XCTAssertLessThanOrEqual(steps, 3, "An idle wait must not return repeatedly before its deadline.")
    }

    func testWakeEndsAnIndefiniteWait() throws {
        let (_, pipes) = try idleProcess("exec sleep 30")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { pipes.wake() }
        let started = Date()
        pipes.step(until: nil) { _ in }
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    func testExitEndsAnIndefiniteWaitWhileAnotherProcessHoldsTheStreams() throws {
        // The background sleep keeps stdout and stderr open after the shell exits.
        let (_, pipes) = try idleProcess("sleep 5 & exit 0")
        let started = Date()
        while !pipes.hasExited, Date().timeIntervalSince(started) < 10 {
            pipes.step(until: nil) { _ in }
        }
        XCTAssertTrue(pipes.hasExited)
        XCTAssertFalse(pipes.outputClosed)
    }

    func testAProcessThatClosedItsInputIsReadToItsEnd() throws {
        let (_, pipes) = try idleProcess("exec 0<&-; sleep 0.2; echo printed; echo why >&2; exit 3")
        var queued = [Data(count: 200_000), Data("next".utf8)]
        var output = Data()
        let deadline = SuspendingClock.now + .seconds(10)
        while !pipes.isOver, .now < deadline {
            pipes.step(until: [deadline, pipes.overDeadline].compactMap { $0 }.min(),
                       next: { queued.isEmpty ? nil : queued.removeFirst() }) { output.append($0) }
        }
        XCTAssertTrue(pipes.inputClosed)
        XCTAssertEqual(String(decoding: output, as: UTF8.self), "printed\n")
        XCTAssertEqual(String(decoding: pipes.stderrTail, as: UTF8.self), "why\n")
        XCTAssertEqual(pipes.process.terminationStatus, 3)
        XCTAssertEqual(queued, [Data("next".utf8)], "Nothing more is written to a closed input.")
    }

    func testClosedStreamsDoNotEndLaterWaits() throws {
        let (_, pipes) = try idleProcess("exec 1>&- 2>&-; exec sleep 30")
        let deadline = SuspendingClock.now + .seconds(10)
        while !pipes.outputClosed, SuspendingClock.now < deadline {
            pipes.step(until: deadline) { _ in }
        }
        XCTAssertTrue(pipes.outputClosed)
        pipes.step(until: .now + .milliseconds(50)) { _ in }
        let waited = SuspendingClock.now
        pipes.step(until: waited + .milliseconds(200)) { _ in }
        XCTAssertGreaterThanOrEqual(waited.duration(to: .now), .milliseconds(150), "A closed stream must leave the wait set.")
    }
}
