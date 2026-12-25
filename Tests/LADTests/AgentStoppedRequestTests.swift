import Foundation
import XCTest
@testable import LAD

/// A request sent right after stopping another one continues its session, for
/// which the stopped agent must have ended. The stand-ins tell whether two of
/// them ever worked in the same workspace at once.
@MainActor
final class AgentStoppedRequestTests: XCTestCase {
    func testARequestSentRightAfterStoppingContinuesTheSession() async throws {
        for vendor in AgentVendor.allCases {
            for (name, stubborn, stops, model) in [("ends at once", false, 1, "same"), ("does not end by itself", true, 1, "same"),
                                                   ("stopped twice", false, 2, "same"), ("another model", false, 1, "other")] {
                let agent = try Agent(vendor, stubborn: stubborn)
                defer { agent.remove() }
                let place = "\(vendor.rawValue), \(name)"
                let first = agent.send("Work until stopped", model: "same")
                try await agent.waitUntil("the agent works") { try agent.notes().count == 1 }
                for _ in 0..<stops { agent.stop(first) }
                let result = try await agent.send("Go on", model: model).value
                XCTAssertEqual(result, .response("Done."), place)
                let workspace = try XCTUnwrap(agent.workspaces().first)
                XCTAssertEqual(try agent.notes(), ["started same \(workspace)", "resumed \(model) \(workspace)"], place)
                await assertStopped(first, place)
            }
        }
    }

    func testARequestStoppedWhileItWaitsNeverStartsItsAgent() async throws {
        for vendor in AgentVendor.allCases {
            let agent = try Agent(vendor, stubborn: true)
            defer { agent.remove() }
            let first = agent.send("Work until stopped")
            try await agent.waitUntil("the agent works") { try agent.notes().count == 1 }
            agent.stop(first)
            let second = agent.send("Work until stopped")
            try await Task.sleep(for: .milliseconds(100))
            agent.stop(second)
            _ = try await agent.send("Go on").value
            XCTAssertEqual(try agent.notes().map { $0.prefix(7) }, ["started", "resumed"], vendor.rawValue)
            XCTAssertEqual(try agent.workspaces().count, 1, vendor.rawValue)
            await assertStopped(first, vendor.rawValue)
            await assertStopped(second, vendor.rawValue)
        }
    }

    /// Closing a design stops its request too.
    func testADesignOpenedAgainContinuesTheSessionThatClosingItStopped() async throws {
        for vendor in AgentVendor.allCases {
            for atOnce in [true, false] {
                let agent = try Agent(vendor, stubborn: true)
                defer { agent.remove() }
                let place = "\(vendor.rawValue), \(atOnce ? "at once" : "later")"
                let first = agent.send("Work until stopped")
                try await agent.waitUntil("the agent works") { try agent.notes().count == 1 }
                first.cancel()
                agent.service.endConversation()
                if !atOnce { await assertStopped(first, place) }
                agent.service = CodexService(sessions: agent.cache)
                _ = try await agent.send("Go on").value
                XCTAssertEqual(try agent.notes().map { $0.prefix(7) }, ["started", "resumed"], place)
                XCTAssertEqual(try agent.workspaces().count, 1, place)
                XCTAssertEqual(agent.cache.entries.count, 1, place)
                await assertStopped(first, place)
            }
        }
    }

    /// Another window's request does not wait for this one's, however long it takes.
    func testAnotherWindowOfTheDesignHasItsOwnSession() async throws {
        for vendor in AgentVendor.allCases {
            let agent = try Agent(vendor)
            defer { agent.remove() }
            let first = agent.send("Work until stopped")
            try await agent.waitUntil("the agent works") { try agent.notes().count == 1 }
            let service = agent.service
            agent.service = CodexService(sessions: agent.cache)
            _ = try await agent.send("Go on").value
            XCTAssertEqual(try agent.notes().map { $0.prefix(7) }, ["started", "started"], vendor.rawValue)
            XCTAssertEqual(try agent.workspaces().count, 2, vendor.rawValue)
            first.cancel()
            service.endConversation()
            await assertStopped(first, vendor.rawValue)
        }
    }

    /// A design keeps one conversation with one agent, so the other agent
    /// neither waits for the stopped one nor continues its session.
    func testAnotherAgentStartsItsOwnSession() async throws {
        for vendor in AgentVendor.allCases {
            let agent = try Agent(vendor, stubborn: true)
            defer { agent.remove() }
            let other = try Agent(vendor == .codex ? .claude : .codex, beside: agent)
            defer { other.remove() }
            let first = agent.send("Work until stopped")
            try await agent.waitUntil("the agent works") { try agent.notes().count == 1 }
            agent.stop(first)
            _ = try await other.send("Go on").value
            await assertStopped(first, vendor.rawValue)
            XCTAssertEqual(try other.notes().map { $0.prefix(7) }, ["started"], vendor.rawValue)
            XCTAssertEqual(agent.cache.entries.map(\.vendor), [other.vendor], vendor.rawValue)
            _ = try await agent.send("Go on").value
            XCTAssertEqual(try agent.notes().map { $0.prefix(7) }, ["started", "started"], vendor.rawValue)
            XCTAssertEqual(try agent.workspaces().count, 2, vendor.rawValue)
        }
    }

    /// There is no session to continue when the agent took no request yet.
    func testARequestSentAfterStoppingBeforeTheAgentHadOneStartsASession() async throws {
        for vendor in AgentVendor.allCases {
            let agent = try Agent(vendor, startup: "time.sleep(60)")
            defer { agent.remove() }
            let first = agent.send("Work until stopped")
            try await agent.waitUntil("the agent starts") { try agent.starts() == 1 }
            agent.stop(first)
            _ = try await agent.send("Go on").value
            XCTAssertEqual(try agent.notes().map { $0.prefix(7) }, ["started"], vendor.rawValue)
            await assertStopped(first, vendor.rawValue)
        }
    }

    /// Codex names its thread before it takes the request, and keeps no thread
    /// without one.
    func testAThreadThatTookNoRequestIsNotResumed() async throws {
        let fixture = try FakeCodex(responseJSON: #"{"status":"message","message":"Done.","model":null}"#, delay: 0.01, resumable: true)
        defer { fixture.remove() }
        let service = CodexService(sessions: nil)
        defer { service.endConversation() }
        func send() async throws {
            _ = try await service.generate(prompt: "Go on", current: nil, history: [], executable: fixture.executable.path,
                                           model: "", onProgress: { _ in }, python: "/usr/bin/true")
        }
        try fixture.refuse("turn/start", code: -32603, message: "The turn could not start.")
        do { try await send(); XCTFail("The request must fail.") } catch {}
        try fixture.refuseNothing()
        try await send()
        XCTAssertEqual(try fixture.rpcRequests().compactMap { $0["method"] as? String }.filter { $0.hasPrefix("thread/") },
                       ["thread/start", "thread/start"])
    }

    /// LAD does not stop in the middle of a message it writes for the agent.
    func testARequestWaitsWhileAStoppedOneIsStillBeingPrepared() async throws {
        let history = [ChatMessage(role: "assistant", content: String(repeating: "long ", count: 20_000_000))]
        for vendor in AgentVendor.allCases {
            let agent = try Agent(vendor)
            defer { agent.remove() }
            func item(_ path: String) -> Int? {
                (try? FileManager.default.contentsOfDirectory(at: agent.cache.directory, includingPropertiesForKeys: nil))?
                    .first { $0.lastPathComponent.hasPrefix("LAD-C") }
                    .flatMap { try? FileManager.default.attributesOfItem(atPath: $0.appendingPathComponent(path).path)[.systemFileNumber] as? Int }
            }
            let first = agent.send("Work until stopped", history: history)
            try await agent.waitUntil("LAD writes the message") { item("context") != nil }
            let folder = try XCTUnwrap(item(".lad-tools"))
            agent.stop(first)
            var isOver = false
            Task { _ = await first.result; isOver = true }
            let second = agent.send("Go on")
            try await agent.waitUntil("LAD prepares the next request") { item(".lad-tools").map { $0 != folder } ?? false }
            try await Task.sleep(for: .milliseconds(10))
            XCTAssertTrue(isOver, vendor.rawValue)
            _ = try await second.value
            XCTAssertEqual(try agent.notes().map { $0.prefix(7) }, ["started"], vendor.rawValue)
            await assertStopped(first, vendor.rawValue)
        }
    }

    /// The same through the app: Stop, then a new request.
    func testTheAppContinuesTheSessionOfAStoppedRequest() async throws {
        for vendor in AgentVendor.allCases {
            let agent = try Agent(vendor, stubborn: true)
            defer { agent.remove() }
            let preferences = TestPreferences(codex: vendor == .codex ? agent.executable.path : nil)
            if vendor == .claude { preferences.defaults.set(agent.executable.path, forKey: ClaudeExecutable.preferenceKey) }
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: agent.cache.directory.appendingPathComponent("Designs")),
                                 defaults: preferences.defaults, permissionController: AgentPermissionController())
            state.newProject()
            state.selectAgentVendor(vendor)
            state.prompt = "Work until stopped"; state.submit()
            try await agent.waitUntil("the agent works") { try agent.notes().count == 1 }
            state.stopGeneration()
            XCTAssertFalse(state.isWorking, vendor.rawValue)
            state.prompt = "Go on"; state.submit()
            XCTAssertTrue(state.isWorking, vendor.rawValue)
            try await agent.waitUntil("the agent answers") { !state.isWorking }
            XCTAssertNil(state.error, vendor.rawValue)
            XCTAssertEqual(state.messages.last?.content, "Done.", vendor.rawValue)
            XCTAssertEqual(try agent.notes().map { $0.prefix(7) }, ["started", "resumed"], vendor.rawValue)
            XCTAssertEqual(try agent.workspaces().count, 1, vendor.rawValue)
            await state.prepareToQuit()
        }
    }

    private func assertStopped(_ task: Task<CodexProjectResult, any Error>, _ place: String, line: UInt = #line) async {
        do { _ = try await task.value; XCTFail("The request was stopped: \(place)", line: line) }
        catch { XCTAssertTrue(error is CancellationError, "\(place): \(error)", line: line) }
    }

    /// A design and its agent's stand-in, which works on a request until it is
    /// stopped or answers it, and notes how it was started.
    @MainActor
    private final class Agent {
        let vendor: AgentVendor
        let cache: AgentSessionCache
        var service: CodexService { get { owner?.service ?? own }  set { own = newValue } }
        private var own: CodexService
        private let owner: Agent?
        private let project: AgentConversationKey
        private let claude: FakeClaude?
        private let codex: AppServerFixture?
        var executable: URL { claude?.executable ?? codex!.executable }
        private var directory: URL { claude?.directory ?? codex!.directory }

        /// A stubborn one has to be killed. `startup` runs in the first one
        /// before it takes its request. `beside` is the other agent of a design.
        init(_ vendor: AgentVendor, stubborn: Bool = false, startup: String = "pass", beside owner: Agent? = nil) throws {
            self.vendor = vendor
            self.owner = owner
            project = owner?.project ?? AgentConversationKey(path: "/Designs/Bracket.lad", projectID: UUID())
            cache = owner?.cache ?? AgentSessionCache(directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("LAD-StoppedRequests-\(UUID().uuidString)", isDirectory: true))
            own = CodexService(sessions: cache)
            let start = """
            import fcntl, signal
            if \(stubborn ? "True" : "False"):
                signal.signal(signal.SIGTERM, signal.SIG_IGN)
                os._exit = lambda status: time.sleep(60)
            workspace = open(os.path.join(ROOT, os.path.basename(os.getcwd()) + '.lock'), 'w')
            try: fcntl.flock(workspace, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError: LOG('two agents at once in ' + os.getcwd())
            globals()['HELD'] = workspace
            with open(os.path.join(ROOT, 'starts'), 'a') as file: file.write('x')
            if os.path.getsize(os.path.join(ROOT, 'starts')) == 1:
                \(startup)
            """
            claude = vendor == .claude ? try FakeClaude(startup: start.replacingOccurrences(of: "LOG(", with: "note("), scenario: """
            note(('resumed ' if option('--resume') else 'started ') + (option('--model') or '') + ' ' + os.getcwd())
            if not REQUEST.endswith('Work until stopped'): finish()
            """) : nil
            codex = vendor == .codex ? try AppServerFixture(onThread: start.replacingOccurrences(of: "LOG(", with: "log(") + "\n" + """
            with open(os.path.join(ROOT, 'requests.jsonl')) as file: globals()['METHOD'] = json.loads(file.readlines()[-1])['method']
            """, onTurn: """
            log(('resumed ' if METHOD == 'thread/resume' else 'started ') + (params.get('model') or '') + ' ' + os.getcwd())
            if not params['input'][0]['text'].endswith('Work until stopped'): finish({'status': 'message', 'message': 'Done.', 'model': None})
            elif \(stubborn ? "True" : "False"): time.sleep(60)
            """, onInterrupt: """
            reply(rpc, {})
            note('turn/completed', {'turn': {'id': 'turn-1', 'status': 'interrupted', 'items': []}})
            """) : nil
        }

        func remove() {
            service.endConversation()
            claude?.remove(); codex?.remove()
            if owner == nil { try? FileManager.default.removeItem(at: cache.directory) }
        }

        func send(_ prompt: String, model: String = "", history: [ChatMessage] = []) -> Task<CodexProjectResult, any Error> {
            Task { [service] in
                try await service.generate(vendor: vendor, project: project, prompt: prompt, current: nil, history: history,
                    executable: executable.path, model: model, onProgress: { _ in }, python: "/usr/bin/true")
            }
        }

        /// As the app does it.
        func stop(_ request: Task<CodexProjectResult, any Error>) {
            request.cancel()
            service.cancel()
        }

        func notes() throws -> [String] { try (claude?.notes() ?? codex?.notes() ?? []).filter { $0 != "interrupted" } }
        func workspaces() throws -> Set<String> {
            Set(try notes().compactMap { $0.split(separator: " ", omittingEmptySubsequences: false).last.map(String.init) })
        }
        func starts() throws -> Int {
            (try? Data(contentsOf: directory.appendingPathComponent("starts")).count) ?? 0
        }

        func waitUntil(_ what: String, _ condition: () throws -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(30)
            while try !condition() {
                guard ContinuousClock.now < deadline else { throw LADError.message("It did not happen that \(what): \(vendor.rawValue).") }
                try await Task.sleep(for: .milliseconds(1))
            }
        }
    }
}
