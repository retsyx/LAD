import Darwin
import Foundation
import XCTest
@testable import LAD

/// What a design's choice means for its agent. Both agents go through the same
/// steps, with stand-ins that ask, connect and stop as Codex 0.179.0 and Claude
/// Code 2.1.357 were seen to.
@MainActor
final class AgentPermissionRulesTests: XCTestCase {
    func testSearchingAndReadingPagesNeverAsksAndAlwaysWorks() async throws {
        for vendor in AgentVendor.allCases {
            for choice in AgentPermissionPolicy.allCases {
                let run = try Run(vendor, choice: choice, claude: """
                search('bracket', ['https://found.example/spec'])
                note('read' if fetch('https://found.example/spec') == 'https://found.example/spec' else 'refused')
                finish()
                """, codex: """
                log('read' if LOADED['web_search'] != 'disabled' else 'refused')
                answer()
                """)
                defer { run.close() }
                try await run.generate().value
                XCTAssertEqual(try run.notes(), ["read"], run.name)
                XCTAssertEqual(run.presenter.prompts.count, 0, run.name)
            }
        }
    }

    func testTheUsersOwnServersAreNotAvailable() async throws {
        for vendor in AgentVendor.allCases {
            for choice in AgentPermissionPolicy.allCases {
                let run = try Run(vendor, choice: choice, claude: """
                assert '--strict-mcp-config' in sys.argv
                note(', '.join(json.loads(option('--mcp-config'))['mcpServers']))
                finish()
                """, codex: "log(', '.join(LOADED['servers'])); answer()")
                defer { run.close() }
                try await run.generate().value
                XCTAssertEqual(try run.notes(), ["lad"], run.name)
            }
        }
    }

    func testWhatUsesTheNetworkFollowsTheChoice() async throws {
        // The choice, the user's answer if LAD asks, and whether it is allowed.
        let table: [(AgentPermissionPolicy, Bool?, Bool)] = [(.ask, true, true), (.ask, false, false), (.alwaysAllow, nil, true), (.alwaysDeny, nil, false)]
        for vendor in AgentVendor.allCases {
            for (choice, answer, allowed) in table {
                let run = try Run(vendor, choice: choice, claude: """
                note('before: ' + str(connect('files.example')))
                note('allowed: ' + str(request_permission('Install gmsh')['allowed']))
                note('after: ' + str(connect('files.example')))
                finish()
                """, codex: """
                network = params['sandboxPolicy']['networkAccess']
                if not network:
                    log('before: ' + str(network))
                    allowed = request_permission('Install gmsh')['allowed']
                    log('allowed: ' + str(allowed))
                    if allowed: return
                log('after: ' + str(network))
                answer()
                """)
                defer { run.close() }
                let task = run.generate()
                if let answer {
                    try await run.waitUntil("LAD asks") { run.presenter.prompts.count == 1 }
                    XCTAssertEqual(run.presenter.prompts[0].operation, "Install gmsh")
                    XCTAssertEqual(run.presenter.prompts[0].consequence, "Allowing also enables network access for the rest of this design task.")
                    run.presenter.respond(0, .decision(allowed: answer, remember: false))
                }
                try await task.value
                let word = allowed ? "True" : "False"
                XCTAssertEqual(try run.notes(), ["before: False", "allowed: \(word)", "after: \(word)"], run.name)
                XCTAssertEqual(run.presenter.prompts.count, answer == nil ? 0 : 1, run.name)
                XCTAssertEqual(run.lifecycle.map(\.title), allowed ? ["Network access enabled"] : [], run.name)
                XCTAssertEqual(run.lifecycle.map(\.output), allowed ? ["This operation was allowed: Install gmsh"] : [], run.name)

                // An answer lasts until its request ends, and the choice is as it was.
                XCTAssertEqual(run.permissions.choice(for: run.design), choice)
                try run.forgetNotes()
                let next = run.generate()
                if let answer {
                    try await run.waitUntil("LAD asks again") { run.presenter.prompts.count == 2 }
                    run.presenter.respond(1, .decision(allowed: answer, remember: false))
                }
                try await next.value
                XCTAssertEqual(try run.notes(), ["before: False", "allowed: \(word)", "after: \(word)"], run.name)
            }
        }
    }

    /// The user takes back what they allowed while a request has it. Its
    /// commands end, and the agent goes on and has to ask again.
    func testTakingPermissionBackEndsItsCommandsAndTheAgentAsksAgain() async throws {
        try Sandbox.require()
        let changes: [(name: String, allowed: AgentPermissionPolicy, after: AgentPermissionPolicy, change: @MainActor (Run) -> Void)] = [
            ("Ask each time", .alwaysAllow, .ask, { $0.permissions.choose(.ask, for: $0.design) }),
            ("Always deny", .ask, .alwaysDeny, { $0.permissions.choose(.alwaysDeny, for: $0.design) }),
            ("reset", .ask, .ask, { $0.permissions.resetAll() }),
        ]
        for vendor in AgentVendor.allCases {
            for (name, allowed, after, change) in changes {
                let run = try Run(vendor, choice: allowed, claude: """
                \(Sandbox.python)
                if LAUNCH == 1:
                    request_permission('Download a data set')
                    note('connected: ' + str(connect('files.example')))
                    commands(note)
                    note('working')
                    threading.Event().wait()
                note(REQUEST)
                note('connected: ' + str(connect('files.example')))
                note('allowed: ' + str(request_permission('Download it again')['allowed']))
                note('connected: ' + str(connect('files.example')))
                finish()
                """, codex: """
                \(Sandbox.python.replacingOccurrences(of: "\n", with: "\n    "))
                network, text = params['sandboxPolicy']['networkAccess'], params['input'][0]['text']
                resumed = json.loads(open(os.path.join(ROOT, 'requests.jsonl')).readlines()[-2])['method'] == 'thread/resume'
                if resumed:
                    log(text)
                    log('connected: ' + str(network))
                    allowed = request_permission('Download it again')['allowed']
                    log('allowed: ' + str(allowed))
                    if allowed: return
                elif not network:
                    request_permission('Download a data set'); return
                log('connected: ' + str(network))
                if not os.path.exists('commands'):
                    open('commands', 'w').close()
                    commands(log)
                    log('working')
                else: answer()
                """)
                defer { run.close() }
                let place = "\(vendor.rawValue), \(name)"
                let task = run.generate()
                if allowed == .ask {
                    try await run.waitUntil("LAD asks") { run.presenter.prompts.count == 1 }
                    run.presenter.respond(0, .decision(allowed: true, remember: false))
                }
                try await run.waitUntil("the commands run") { try run.notes().last == "working" }
                XCTAssertEqual(try run.notes().first, "connected: True", place)
                let commands = try run.notes().compactMap { $0.hasPrefix("pid ") ? pid_t($0.dropFirst(4)) : nil }
                XCTAssertEqual(commands.filter { kill($0, 0) == 0 }.count, 3, place)
                // What the user adds while the agent works is not lost with its process.
                Task { _ = try? await run.service.steer(prompt: "Use the metric set") }
                try await Task.sleep(for: .milliseconds(100))

                let shown = run.presenter.prompts.count
                change(run)
                try await run.waitUntil("its commands end") { commands.allSatisfy { kill($0, 0) != 0 } }
                if after == .ask {
                    try await run.waitUntil("LAD asks again") { run.presenter.prompts.count == shown + 1 }
                    XCTAssertEqual(run.presenter.prompts[shown].operation, "Download it again")
                    run.presenter.respond(shown, .decision(allowed: true, remember: false))
                }
                try await task.value
                let word = after == .ask ? "True" : "False"
                let notes = try XCTUnwrap(try run.notes().split(separator: "working").last).filter { $0 != "interrupted" }
                XCTAssertTrue(notes[0].hasPrefix(CodexService.revocationNotice), "\(place): \(notes[0])")
                XCTAssertTrue(notes[0].contains("Use the metric set"), "\(place): \(notes[0])")
                XCTAssertEqual(Array(notes.dropFirst()), ["connected: False", "allowed: \(word)", "connected: \(word)"], place)
                XCTAssertEqual(run.presenter.prompts.count, shown + (after == .ask ? 1 : 0), place)
                XCTAssertEqual(run.lifecycle.map(\.title), ["Network access enabled", "Network access turned off"] + (after == .ask ? ["Network access enabled"] : []), place)
                XCTAssertEqual(run.lifecycle[1].output, "This request’s permission was taken back. Its commands were stopped, and the agent continues without network access.")
                XCTAssertEqual(run.permissions.choice(for: run.design), after, place)
            }
        }
    }

    func testAnotherDesignsChoiceLeavesATasksCommandsRunning() async throws {
        try Sandbox.require()
        let run = try Run(.claude, choice: .alwaysAllow, claude: """
        \(Sandbox.python)
        request_permission('Download a data set')
        commands(note)
        note('working')
        take_added()
        finish()
        """, codex: "")
        defer { run.close() }
        let other = AgentPermissionDesign()
        run.permissions.choose(.alwaysAllow, for: other)
        let task = run.generate()
        try await run.waitUntil("the commands run") { try run.notes().last == "working" }
        run.permissions.choose(.alwaysDeny, for: other)
        run.permissions.choose(.ask, for: other)
        try await Task.sleep(for: .milliseconds(700))
        let commands = try run.notes().compactMap { $0.hasPrefix("pid ") ? pid_t($0.dropFirst(4)) : nil }
        XCTAssertEqual(commands.filter { kill($0, 0) == 0 }.count, 3)
        _ = try await run.service.steer(prompt: "Finish")
        try await task.value
        // What was allowed ends with the request, also for a command that detached itself.
        XCTAssertEqual(commands.filter { kill($0, 0) == 0 }, [])
        XCTAssertFalse(run.permissions.accesses.values.contains { $0.design === run.design })
    }

    func testOnlyATasksOwnCommandsEnd() async throws {
        try Sandbox.require()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-TaskProcesses-\(UUID().uuidString)", isDirectory: true)
        let mine = root.appendingPathComponent("mine"), other = root.appendingPathComponent("other")
        for folder in [mine, other] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: root) }
        func start(_ writable: URL?, _ command: [String]) throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: writable == nil ? command[0] : "/usr/bin/sandbox-exec")
            process.arguments = writable.map { ["-p", Sandbox.profile(writing: $0)] + command } ?? Array(command.dropFirst())
            process.currentDirectoryURL = mine
            try process.run()
            return process
        }
        let sleep = ["/bin/sleep", "60"]
        let command = try start(mine, sleep), others = try [start(other, sleep), start(root, sleep), start(nil, sleep)]
        defer { for process in [command] + others where process.isRunning { process.terminate() } }
        // It starts commands for as long as it can.
        let busy = try start(mine, ["/bin/sh", "-c", "while :; do /bin/sleep 60 & /bin/sleep 0.01; done"])
        defer { if busy.isRunning { busy.terminate() } }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertGreaterThan(AgentTaskProcesses.running(in: mine).count, 3)
        XCTAssertTrue(AgentTaskProcesses.running(in: mine).contains(command.processIdentifier))
        AgentTaskProcesses.end(in: mine)
        XCTAssertEqual(AgentTaskProcesses.running(in: mine), [])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(AgentTaskProcesses.running(in: mine), [])
        XCTAssertFalse(command.isRunning)
        XCTAssertEqual(others.map(\.isRunning), [true, true, true])
    }

    /// One design, its agent's stand-in and the user's answers.
    @MainActor
    private final class Run {
        let name: String
        let service = CodexService(sessions: nil)
        let presenter = Presenter()
        let permissions: AgentPermissionController
        let design = AgentPermissionDesign()
        private let vendor: AgentVendor
        private let claude: FakeClaude?
        private let codex: AppServerFixture?
        private let activity = ActivityCapture()
        /// Claude Code's stand-in also asks about each connection, as the real one does.
        var lifecycle: [ProjectActivityEvent] { activity.latest.filter { ["Network access enabled", "Network access turned off"].contains($0.title) } }

        init(_ vendor: AgentVendor, choice: AgentPermissionPolicy, claude scenario: String, codex onTurn: String) throws {
            self.vendor = vendor
            name = "\(vendor.rawValue), \(choice.title)"
            permissions = AgentPermissionController(presenter: presenter)
            permissions.choose(choice, for: design)
            claude = vendor == .claude ? try FakeClaude(scenario: scenario) : nil
            codex = vendor == .codex ? try AppServerFixture(onTurn: "def answer(): finish({'status': 'message', 'message': 'Done.', 'model': None})\n" + onTurn, onInterrupt: """
            reply(rpc, {})
            note('turn/completed', {'turn': {'id': 'turn-1', 'status': 'interrupted', 'items': []}})
            """, configuration: ["mcp_servers": ["mine": ["command": "/usr/bin/true"]], "web_search": "live"]) : nil
        }

        func close() {
            service.endConversation()
            claude?.remove(); codex?.remove()
        }

        func generate() -> Task<Void, Error> {
            Task {
                let result = try await service.generate(vendor: vendor, prompt: "Design a bracket", current: nil, history: [],
                    executable: try XCTUnwrap(claude?.executable ?? codex?.executable).path, model: "", onProgress: { _ in },
                    onActivity: { [activity] in activity.append($0) }, python: "/usr/bin/true", permissionController: permissions, permissionDesign: design)
                XCTAssertEqual(result, .response("Done."))
            }
        }

        func notes() throws -> [String] { try claude?.notes() ?? codex?.notes() ?? [] }
        func forgetNotes() throws {
            let folder = try XCTUnwrap(claude?.directory ?? codex?.directory)
            try FileManager.default.removeItem(at: folder.appendingPathComponent("notes.jsonl"))
        }

        func waitUntil(_ what: String, _ condition: () throws -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(20)
            while try !condition() {
                guard ContinuousClock.now < deadline else { throw LADError.message("It did not happen that \(what): \(name).") }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    @MainActor
    private final class Presenter: AgentPermissionPresenting {
        private(set) var prompts: [AgentPermissionPrompt] = []
        private var completions: [@MainActor (AgentPermissionPromptResponse) -> Void] = []

        func present(_ prompt: AgentPermissionPrompt, completion: @escaping @MainActor (AgentPermissionPromptResponse) -> Void) -> AgentPermissionPresentation {
            prompts.append(prompt); completions.append(completion)
            return AgentPermissionPresentation {}
        }

        func respond(_ index: Int, _ response: AgentPermissionPromptResponse) { completions[index](response) }
    }

    /// Commands in a sandbox like the agents': it lets them write in the task's workspace.
    private enum Sandbox {
        static func profile(writing folder: URL) -> String {
            "(version 1)(allow default)(deny file-write*)(allow file-write* (subpath \"\(try! EngineArtifact.canonicalDirectory(folder).path)\"))"
        }

        /// One the agent waits for, one in the background, and one that detached itself.
        static let python = #"""
        def commands(note):
            import subprocess
            profile = '(version 1)(allow default)(deny file-write*)(allow file-write* (subpath "%s"))' % os.path.realpath(os.getcwd())
            quiet = {'stdin': subprocess.DEVNULL, 'stdout': subprocess.DEVNULL, 'stderr': subprocess.DEVNULL}
            for session in (False, True):
                command = subprocess.Popen(['/usr/bin/sandbox-exec', '-p', profile, '/bin/sleep', '60'], start_new_session=session, **quiet)
                note('pid %d' % command.pid)
            detached = "import os, sys, time\nif os.fork(): sys.exit()\nos.setsid()\nif os.fork(): sys.exit()\nopen('detached', 'w').write(str(os.getpid()))\ntime.sleep(60)"
            subprocess.run(['/usr/bin/sandbox-exec', '-p', profile, sys.executable, '-c', detached], check=True, **quiet)
            while not (os.path.exists('detached') and open('detached').read()): time.sleep(0.01)
            note('pid ' + open('detached').read())
        """#

        static func require() throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            process.arguments = ["-p", "(version 1)(allow default)", "/usr/bin/true"]
            process.standardError = FileHandle.nullDevice
            try process.run(); process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw XCTSkip("Tests that run in a sandbox cannot start another.") }
        }
    }
}
