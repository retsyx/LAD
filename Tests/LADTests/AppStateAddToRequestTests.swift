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

    init(_ vendor: AgentVendor) throws {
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
                (folder/'ready').touch()
                while not (folder/'finish').exists(): time.sleep(0.02)
                respond({'status':'ready','message':'','model':{'artifactID':design,'title':'Box','summary':'A box.','reorganizePartIDs':[]}})

            """).utf8).write(to: directory.appendingPathComponent("task.py"))
            codex = try FakeCodex(body: "python3 '\(directory.path)/task.py'", resumable: true)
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
                (folder / 'ready').touch()
                while not (folder / 'finish').exists(): time.sleep(0.02)
                output = {'status': 'ready', 'message': '', 'model': {'artifactID': built, 'title': 'Box', 'summary': 'A box.', 'reorganizePartIDs': []}}
                send({'type': 'result', 'subtype': 'success', 'is_error': False, 'result': json.dumps(output), 'structured_output': output, 'num_turns': 2})
            """)
            preferences = TestPreferences()
            preferences.defaults.set(claude?.executable.path, forKey: ClaudeExecutable.preferenceKey)
        }
    }

    private var isReady: Bool { FileManager.default.fileExists(atPath: directory.appendingPathComponent("ready").path) }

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
