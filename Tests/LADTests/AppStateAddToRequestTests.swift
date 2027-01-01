import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import LAD

/// Adding a queued request to the running one, with both agents.
final class AppStateAddToRequestTests: XCTestCase {
    private static let source = "# DIMENSIONS_SENTINEL\nwidth = 23\n"

    @MainActor
    func testARequestIsAddedOnlyOnceTheFilesItNamesAreRead() async throws {
        for vendor in AgentVendor.allCases {
            let fixture = try AddToRequestFixture(vendor)
            defer { fixture.remove() }
            let state = try await fixture.start()
            let file = fixture.directory.appendingPathComponent("dimensions.py")
            let id = try await fixture.queue("Use \"\(file.path)\".", in: state)
            let warning = try XCTUnwrap(state.queuedRequestErrors[id], "\(vendor)")

            state.sendQueuedRequestNow(id: id)
            try await fixture.wait("The file is looked for again.") { state.isSendingQueuedRequestID == nil }
            XCTAssertEqual(state.queuedRequests.map(\.id), [id], "\(vendor)")
            XCTAssertEqual(state.queuedRequestErrors[id], warning, "\(vendor)")
            XCTAssertEqual(state.error, warning, "\(vendor)")
            XCTAssertTrue(state.queuePaused, "\(vendor)")
            XCTAssertEqual(try fixture.added(), [], "\(vendor)")
            XCTAssertEqual(fixture.requests(in: state), [AddToRequestFixture.request], "\(vendor)")

            try Data(Self.source.utf8).write(to: file)
            state.sendQueuedRequestNow(id: id)
            state.sendQueuedRequestNow(id: id)
            try await fixture.wait("The request is added.") { state.queuedRequests.isEmpty }
            XCTAssertEqual(state.messages.last?.attachments?.map(\.content), [Self.source], "\(vendor)")
            XCTAssertEqual(state.queuedRequestErrors, [:], "\(vendor)")
            XCTAssertNil(state.queuePauseReason, "\(vendor)")
            XCTAssertNil(state.error, "\(vendor)")
            try fixture.finishTask()
            try await fixture.wait("The request ends.") { !state.isWorking }
            let added = try fixture.added()
            XCTAssertEqual(added.count, 1, "\(vendor)")
            XCTAssertTrue(added.first?.contains("ATTACHED SOURCE FILE REFERENCES (JSON):") == true, "\(vendor): \(added)")
            XCTAssertFalse(added.first?.contains("DIMENSIONS_SENTINEL") == true, "\(vendor)")
            await state.prepareToQuit()
        }
    }

    /// The task ends while LAD still reads the file: the request keeps its
    /// place, and its turn comes as if it had not been added.
    @MainActor
    func testARequestThatMissesTheRunningOneIsTheNextInTheQueue() async throws {
        for vendor in AgentVendor.allCases {
            let fixture = try AddToRequestFixture(vendor)
            defer { fixture.remove() }
            let state = try await fixture.start()
            let file = fixture.directory.appendingPathComponent("dimensions.py")
            let text = "Use \"\(file.path)\"."
            let id = try await fixture.queue(text, in: state)
            try Data(Self.source.utf8).write(to: file)
            state.error = nil
            state.resumeQueue()

            state.sendQueuedRequestNow(id: id)
            try fixture.finishTask()
            try fixture.blockUntilTheTaskEnded()
            var alerts: [String] = []
            try await fixture.wait("The request runs by itself.") {
                if let error = state.error, alerts.last != error { alerts.append(error) }
                return !state.isWorking && state.isSendingQueuedRequestID == nil && state.queuedRequests.isEmpty
            }
            XCTAssertEqual(alerts, [], "\(vendor)")
            XCTAssertEqual(state.queuedRequestErrors, [:], "\(vendor)")
            XCTAssertEqual(try fixture.added(), [], "\(vendor)")
            XCTAssertEqual(fixture.requests(in: state), [AddToRequestFixture.request, text], "\(vendor)")
            XCTAssertEqual(state.messages.last { $0.role == "user" }?.attachments?.map(\.content), [Self.source], "\(vendor)")
            XCTAssertEqual(state.taskAudits.map(\.status), ["completed", "completed"], "\(vendor)")
            await state.prepareToQuit()
        }
    }

    @MainActor
    func testClosingTheDesignWhileFilesAreReadKeepsTheRequestInTheQueue() async throws {
        let fixture = try AddToRequestFixture(.codex)
        defer { fixture.remove() }
        let state = try await fixture.start()
        let file = fixture.directory.appendingPathComponent("dimensions.py")
        let id = try await fixture.queue("Use \"\(file.path)\".", in: state)
        try Data(Self.source.utf8).write(to: file)
        state.sendQueuedRequestNow(id: id)
        state.cancelForClosing()
        XCTAssertNil(state.isSendingQueuedRequestID)
        await state.prepareToQuit()

        XCTAssertEqual(try fixture.added(), [])
        let saved = try ProjectStore.read(from: XCTUnwrap(state.projectURL))
        XCTAssertEqual(saved.queuedRequests?.map(\.id), [id])
        XCTAssertEqual(saved.queuedRequests?.first?.attachments?.map(\.content), [Self.source])
        XCTAssertEqual(saved.messages.filter { $0.role == "user" }.map(\.content), [AddToRequestFixture.request])
    }

    /// While the files are read, the button waits and one indicator says why.
    @MainActor
    func testTheQueueShowsThatFilesAreRead() async throws {
        let fixture = try AddToRequestFixture(.codex)
        defer { fixture.remove() }
        let state = try await fixture.start()
        let file = fixture.directory.appendingPathComponent("dimensions.py")
        let id = try await fixture.queue("Use \"\(file.path)\".", in: state)
        func indicators() throws -> Int {
            let host = NSHostingView(rootView: ProjectRequestQueueView(state: state).frame(width: 400))
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            func count(_ view: NSView) -> Int { (view is NSProgressIndicator ? 1 : 0) + view.subviews.map(count).reduce(0, +) }
            return count(host)
        }
        XCTAssertEqual(try indicators(), 0)
        state.sendQueuedRequestNow(id: id)
        XCTAssertTrue(state.preparingQueuedRequestIDs.contains(id))
        XCTAssertEqual(state.isSendingQueuedRequestID, id)
        XCTAssertEqual(try indicators(), 1)
        state.cancel()
        await state.prepareToQuit()
    }

    @MainActor
    func testARequestThatWasNotAddedSaysWhatHappened() async throws {
        let request = "Make it wider."
        let cases = [
            ("reject", request, "The running task did not accept this request. It remains queued.\n\nThe installed app"),
            ("acknowledge-another-turn", request, "Delivery to the running task could not be confirmed. The request remains queued; review the result before resuming.\n\nThe expected"),
            // LAD's own words take it past the most an agent accepts.
            ("ack", String(repeating: "x", count: 999_990), "This request was not sent to the running task. It remains queued.\n\nThe follow-up is too long"),
        ]
        for (steering, text, expected) in cases {
            let fixture = try AddToRequestFixture(.codex, steering: steering)
            defer { fixture.remove() }
            let state = try await fixture.start()
            let id = try await fixture.queue(text, in: state)
            state.sendQueuedRequestNow(id: id)
            try await fixture.wait("The attempt ends.") { state.isSendingQueuedRequestID == nil }

            let shown = try XCTUnwrap(state.error, steering)
            XCTAssertTrue(shown.hasPrefix(expected), shown)
            XCTAssertFalse(shown.contains("CancellationError"), shown)
            XCTAssertEqual(shown.components(separatedBy: "queued").count, 2, "Said once: \(shown)")
            XCTAssertEqual(state.queuedRequestErrors[id], shown)
            XCTAssertEqual(state.queuePauseReason, shown)
            XCTAssertTrue(state.queuePaused)
            XCTAssertEqual(state.queuedRequests.map(\.id), [id])
            state.cancel()
            await state.prepareToQuit()
        }
    }

    /// The task ends while LAD stages the information for it.
    @MainActor
    func testInformationForATaskThatEndedIsNotReportedAsACancellation() async throws {
        let fixture = try AddToRequestFixture(.codex)
        defer { fixture.remove() }
        let staging = AsyncStream<Void>.makeStream(), ended = AsyncStream<Void>.makeStream()
        let service = CodexService(sessions: nil, beforeStagingAddition: {
            staging.continuation.yield()
            for await _ in ended.stream {}
        })
        let task = Task {
            try await service.generate(prompt: "Explain", current: nil, history: [], executable: XCTUnwrap(fixture.codex).executable.path,
                                       model: "", onProgress: { _ in })
        }
        try await fixture.wait("The task takes information.") { service.canSteer }
        let sending = Task {
            defer { staging.continuation.finish() }
            return try await service.steer(prompt: "Wider.")
        }
        var stagings = staging.stream.makeAsyncIterator()
        let began: Void? = await stagings.next()
        XCTAssertNotNil(began, "The information was never staged.")
        service.cancel()
        ended.continuation.finish()
        do { _ = try await sending.value; XCTFail("The task has ended.") }
        catch { XCTAssertTrue(error is CodexSteeringError, "\(error)") }
        _ = await task.result
        XCTAssertEqual(try fixture.added(), [])
    }
}

/// A design with a running request that ends when told to, and makes a design.
/// The one after it only answers.
private struct AddToRequestFixture {
    static let request = "Make a box."
    let vendor: AgentVendor
    let directory: URL
    let codex: FakeCodex?
    let claude: FakeClaude?
    let preferences: TestPreferences

    init(_ vendor: AgentVendor, steering: String = "ack") throws {
        self.vendor = vendor
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-AddToRequest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        switch vendor {
        case .codex:
            claude = nil
            try Data((AgentScenario.tools + """
            folder=pathlib.Path('\(directory.path)')
            def respond(value): pathlib.Path(os.environ['output']).write_text(json.dumps(value))
            if (folder/'finish').exists(): respond({'status':'message','message':'Done.','model':None})
            else:
                design=build(['base'])
                (folder/'agent').write_text(os.environ['AGENT'])
                while not (folder/'finish').exists(): time.sleep(0.02)
                respond({'status':'ready','message':'','model':{'artifactID':design,'title':'Box','summary':'A box.','reorganizePartIDs':[]}})

            """).utf8).write(to: directory.appendingPathComponent("task.py"))
            codex = try FakeCodex(body: "AGENT=$PPID python3 '\(directory.path)/task.py'", steeringMode: steering, resumable: true)
            preferences = TestPreferences(codex: codex?.executable.path)
        case .claude:
            codex = nil
            claude = try FakeClaude(scenario: """
            folder = pathlib.Path('\(directory.path)')
            def take():
                while True: note(take_added())
            threading.Thread(target=take, daemon=True).start()
            if LAUNCH > 1: finish()
            else:
                pathlib.Path('box.py').write_text('result = cq.Workplane().box(3, 4, 5)')
                built = call_tool('lad_build', {'programPath': 'box.py'})['artifactID']
                (folder / 'agent').write_text(str(os.getpid()))
                while not (folder / 'finish').exists(): time.sleep(0.02)
                output = {'status': 'ready', 'message': '', 'model': {'artifactID': built, 'title': 'Box', 'summary': 'A box.', 'reorganizePartIDs': []}}
                send({'type': 'result', 'subtype': 'success', 'is_error': False, 'result': json.dumps(output), 'structured_output': output, 'num_turns': 2})
            """)
            preferences = TestPreferences()
            preferences.defaults.set(claude?.executable.path, forKey: ClaudeExecutable.preferenceKey)
        }
    }

    private var isReady: Bool { FileManager.default.fileExists(atPath: directory.appendingPathComponent("agent").path) }

    /// The design once its running request takes information and waits to end.
    @MainActor
    func start() async throws -> AppState {
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory.appendingPathComponent("autosaves")),
                             defaults: preferences.defaults)
        state.newProject()
        state.selectAgentVendor(vendor)
        state.prompt = Self.request; state.submit()
        try await wait("The task has built its design.") { state.canSteerQueuedRequests && isReady }
        return state
    }

    @MainActor
    func queue(_ text: String, in state: AppState) async throws -> UUID {
        state.prompt = text; state.submit()
        let id = try XCTUnwrap(state.queuedRequests.last?.id)
        try await wait("The files it names are looked for.") { !state.preparingQueuedRequestIDs.contains(id) }
        return id
    }

    func finishTask() throws { try Data().write(to: directory.appendingPathComponent("finish")) }

    /// Holds the main actor, so that LAD learns of the end afterward. The
    /// agent's process ends once LAD's connection to it has.
    @MainActor
    func blockUntilTheTaskEnded() throws {
        let text = try String(contentsOf: directory.appendingPathComponent("agent"), encoding: .utf8)
        let agent = try XCTUnwrap(pid_t(text))
        let deadline = ContinuousClock.now + .seconds(120)
        while kill(agent, 0) == 0 {
            guard ContinuousClock.now < deadline else { throw LADError.message("The agent did not end.") }
            usleep(10_000)
        }
    }

    /// The information the agent received, oldest first.
    func added() throws -> [String] {
        if let claude { return try claude.notes().filter { $0 != "interrupted" } }
        return try XCTUnwrap(codex).rpcRequests().filter { $0["method"] as? String == "turn/steer" }.map { request in
            let input = (request["params"] as? [String: Any])?["input"] as? [[String: Any]] ?? []
            return input.compactMap { $0["text"] as? String }.joined()
        }
    }

    @MainActor
    func requests(in state: AppState) -> [String] { state.messages.filter { $0.role == "user" }.map(\.content) }

    @MainActor
    func wait(_ reason: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(180)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw LADError.message("\(vendor) timed out: \(reason)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func remove() {
        codex?.remove(); claude?.remove()
        try? FileManager.default.removeItem(at: directory)
    }
}
