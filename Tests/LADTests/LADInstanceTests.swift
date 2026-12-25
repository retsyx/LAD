import XCTest
@testable import LAD

/// Every test has a lock and a port of its own, never those of the user's LAD.
@MainActor
final class LADInstanceTests: XCTestCase {
    private let lock = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).lock")
    private let port = "studio.lad.tests.\(UUID().uuidString)"

    func testAnotherLADFindsTheRunningOneAndHandsOverItsDesigns() throws {
        let running = LADInstance(lock: lock, port: port), another = LADInstance(lock: lock, port: port)
        var received: [[URL]] = []
        XCTAssertTrue(running.claim())
        running.receiveProjects { received.append($0) }
        defer { running.stopReceivingProjects(); close(running.lockDescriptor) }

        XCTAssertFalse(another.claim())
        let projects = ["/tmp/A design.lad", "/tmp/Größe “2”\n.lad", "/tmp/A design.lad/nested.lad"].map { URL(fileURLWithPath: $0) }
        XCTAssertTrue(another.sendProjects(projects))
        XCTAssertTrue(another.sendProjects([]))
        XCTAssertEqual(received, [projects, []])
        XCTAssertEqual(try String(contentsOf: lock, encoding: .utf8), String(getpid()), "It says which application to put in front.")
    }

    func testWaitsForAQuittingLADAndThenRuns() {
        let quitting = open(lock.path, O_RDWR | O_CREAT | O_EXLOCK, 0o600)
        XCTAssertGreaterThanOrEqual(quitting, 0)
        let ended = expectation(description: "The other LAD ended")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { ended.fulfill(); close(quitting) }

        let started = LADInstance(lock: lock, port: port)
        XCTAssertTrue(started.claim())
        defer { close(started.lockDescriptor) }
        wait(for: [ended], timeout: 0)
    }

    func testFindsALADThatDoesNotQuitAfterAll() {
        let quitting = open(lock.path, O_RDWR | O_CREAT | O_EXLOCK, 0o600)
        XCTAssertGreaterThanOrEqual(quitting, 0)
        let stays = expectation(description: "The other LAD takes designs again")
        let name = port
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) {
            stays.fulfill()
            _ = CFMessagePortCreateLocal(nil, name as CFString, { _, _, _, _ in nil }, nil, nil).map(Unmanaged.passRetained)
        }
        // Ends the wait if the port isn't noticed.
        DispatchQueue.global().asyncAfter(deadline: .now() + 20) { close(quitting) }

        XCTAssertFalse(LADInstance(lock: lock, port: port).claim())
        wait(for: [stays], timeout: 0)
    }

    func testOnlyALADThatCanOpenDesignsTakesThem() {
        let running = LADInstance(lock: lock, port: port), another = LADInstance(lock: lock, port: port)
        var received: [[URL]] = []
        let projects = [URL(fileURLWithPath: "/tmp/A design.lad")]
        XCTAssertFalse(another.sendProjects(projects), "It has not launched yet.")
        running.receiveProjects { received.append($0) }
        XCTAssertTrue(another.sendProjects(projects))
        running.stopReceivingProjects()
        XCTAssertFalse(another.sendProjects(projects), "It is quitting.")
        running.receiveProjects { received.append($0) }
        defer { running.stopReceivingProjects() }
        XCTAssertTrue(another.sendProjects(projects), "The user canceled quitting.")
        XCTAssertEqual(received, [projects, projects])
    }

    func testABusyLADHasTheDesignsBeforeItOpensThem() throws {
        // Without a run loop source, nothing takes its messages.
        let busy = try XCTUnwrap(CFMessagePortCreateLocal(nil, port as CFString, { _, _, _, _ in nil }, nil, nil))
        defer { CFMessagePortInvalidate(busy) }
        XCTAssertTrue(LADInstance(lock: lock, port: port).sendProjects([URL(fileURLWithPath: "/tmp/A design.lad")], timeout: 0.1))
    }

    func testRunsWhereItCannotHaveALockButNotBesideAnother() {
        let missing = lock.appendingPathComponent("missing/lock")
        let running = LADInstance(lock: missing, port: port)
        XCTAssertTrue(running.claim())
        running.receiveProjects { _ in }
        defer { running.stopReceivingProjects() }
        XCTAssertFalse(LADInstance(lock: missing, port: port).claim())
    }

    /// The engine or an agent can outlive LAD.
    func testAProcessThatLADStartedDoesNotKeepItsLock() {
        let running = LADInstance(lock: lock, port: port)
        XCTAssertTrue(running.claim())
        var child: pid_t = 0
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("sleep"), strdup("60"), nil]
        defer { arguments.forEach { free($0) } }
        XCTAssertEqual(posix_spawn(&child, "/bin/sleep", nil, nil, &arguments, nil), 0)
        defer { kill(child, SIGKILL); waitpid(child, nil, 0) }
        close(running.lockDescriptor)

        let next = open(lock.path, O_RDWR | O_EXLOCK | O_NONBLOCK)
        XCTAssertGreaterThanOrEqual(next, 0, "The lock is still held.")
        close(next)
    }
}
