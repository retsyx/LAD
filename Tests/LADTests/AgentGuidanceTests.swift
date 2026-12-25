import Foundation
import XCTest
@testable import LAD

/// An agent session outlives LAD updates, but keeps following the design
/// instructions it began with. It receives this LAD's once.
final class AgentGuidanceTests: XCTestCase {
    private static let old = "The rules of another LAD build."

    @MainActor
    func testASessionOfAnotherBuildReceivesTheCurrentInstructionsOnce() async throws {
        // Entries of builds that kept no record have none.
        for record in [nil, "another build"] {
            let cache = AgentSessionCache(directory: try folder())
            let fixture = try FakeCodex(responseJSON: Self.reply, delay: 0.01, resumable: true)
            defer { fixture.remove() }
            let project = try earlierSession(in: cache, vendor: .codex, session: "thread", guidance: record)
            try fixture.saveThread(instructions: Self.old)
            let service = CodexService(sessions: cache)
            try await request("Add a hole", service, project, fixture.executable)
            let current = try XCTUnwrap(try fixture.threadRequest()["developerInstructions"] as? String)
            var seen = try fixture.modelInstructions()
            XCTAssertEqual(seen.count, 2)
            XCTAssertEqual(seen.first, Self.old, "Codex keeps the instructions a thread began with.")
            XCTAssertTrue(try XCTUnwrap(seen.last).hasSuffix(current))
            XCTAssertTrue(try XCTUnwrap(seen.last).contains("replace all earlier ones"))
            try assertNamesToolDefinitions(try XCTUnwrap(seen.last))
            XCTAssertFalse(try String(contentsOf: fixture.inputURL, encoding: .utf8).contains("CURRENT LAD DESIGN INSTRUCTIONS"))
            XCTAssertEqual(try threadMethods(fixture), ["thread/resume", "thread/inject_items"])

            try await request("Add a lid", service, project, fixture.executable)
            service.endConversation()
            // The design reopens after LAD relaunches.
            let reopened = CodexService(sessions: AgentSessionCache(directory: cache.directory))
            try await request("Add a foot", reopened, project, fixture.executable)
            seen = try fixture.modelInstructions()
            XCTAssertEqual(seen.count, 2, "The update stays in the thread and is not repeated.")
            XCTAssertEqual(try threadMethods(fixture), ["thread/resume", "thread/inject_items", "thread/resume", "thread/resume"])
            reopened.endConversation()
        }
    }

    @MainActor
    func testACompactedSessionHoldsOnlyTheCurrentInstructions() async throws {
        let cache = AgentSessionCache(directory: try folder())
        let fixture = try FakeCodex(responseJSON: Self.reply, delay: 0.01, resumable: true)
        defer { fixture.remove() }
        let project = try earlierSession(in: cache, vendor: .codex, session: "thread", guidance: nil)
        try fixture.saveThread(instructions: Self.old)
        let service = CodexService(sessions: cache)
        for prompt in ["Add a hole", "Add a lid", "Add a foot"] {
            if prompt == "Add a lid" { try fixture.compactNextTurn() }
            try await request(prompt, service, project, fixture.executable)
        }
        XCTAssertEqual(try fixture.modelInstructions(), [try XCTUnwrap(try fixture.threadRequest()["developerInstructions"] as? String)])
        XCTAssertEqual(try threadMethods(fixture).filter { $0 == "thread/inject_items" }.count, 1)
        service.endConversation()
    }

    @MainActor
    func testARequestThatFailsOrStopsAfterTheUpdateDoesNotRepeatIt() async throws {
        let cache = AgentSessionCache(directory: try folder())
        let project = try earlierSession(in: cache, vendor: .codex, session: "thread", guidance: nil)
        let service = CodexService(sessions: cache)
        let failing = try FakeCodex(body: "echo 'The session failed.' >&2; exit 3", resumable: true)
        defer { failing.remove() }
        try failing.saveThread(instructions: Self.old)
        // The app-server ends before it answers: the thread received nothing.
        let unreached = try earlierSession(in: cache, vendor: .codex, session: "thread", guidance: nil)
        try failing.failNextResume()
        for (key, service) in [(unreached, CodexService(sessions: cache)), (project, service)] {
            do {
                try await request("Add a hole", service, key, failing.executable)
                XCTFail("The request must fail.")
            } catch {}
        }
        XCTAssertEqual(try threadMethods(failing), ["thread/resume", "thread/resume", "thread/inject_items"],
                       "The update waits for a request that reaches the thread.")
        XCTAssertEqual(try failing.modelInstructions().count, 2)
        service.endConversation()

        // Another design's session has not received it. Its request is stopped.
        let other = try earlierSession(in: cache, vendor: .codex, session: "thread", guidance: nil)
        let slow = try FakeCodex(responseJSON: Self.reply, delay: 30, resumable: true)
        defer { slow.remove() }
        try slow.saveThread(instructions: Self.old)
        let stopping = CodexService(sessions: cache)
        let running = Task { try await self.request("Add a hole", stopping, other, slow.executable) }
        let deadline = Date().addingTimeInterval(10)
        while !stopping.canSteer, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(stopping.canSteer)
        running.cancel()
        do { try await running.value; XCTFail("The request must stop.") } catch {}
        stopping.endConversation()

        for (key, thread, methods) in [(project, failing, ["thread/resume"]), (other, slow, ["thread/resume"]),
                                       (unreached, nil, ["thread/resume", "thread/inject_items"])] {
            let again = try FakeCodex(responseJSON: Self.reply, delay: 0.01, resumable: true)
            defer { again.remove() }
            if let thread { try FileManager.default.copyItem(at: thread.modelContextURL, to: again.modelContextURL) }
            else { try again.saveThread(instructions: Self.old) }
            let reopened = CodexService(sessions: AgentSessionCache(directory: cache.directory))
            try await request("Try again", reopened, key, again.executable)
            XCTAssertEqual(try threadMethods(again), methods)
            XCTAssertEqual(try again.modelInstructions().count, 2)
            reopened.endConversation()
        }
    }

    @MainActor
    func testACodexThatCannotUpdateASessionContinuesInANewOne() async throws {
        let cache = AgentSessionCache(directory: try folder())
        let fixture = try FakeCodex(responseJSON: Self.reply, delay: 0.01, resumable: true, injectsItems: false)
        defer { fixture.remove() }
        let project = try earlierSession(in: cache, vendor: .codex, session: "thread", guidance: nil)
        try fixture.saveThread(instructions: Self.old)
        let service = CodexService(sessions: cache)
        for prompt in ["Add a hole", "Add a lid"] { try await request(prompt, service, project, fixture.executable) }
        XCTAssertEqual(try threadMethods(fixture), ["thread/resume", "thread/inject_items", "thread/start", "thread/resume"])
        XCTAssertEqual(try fixture.modelInstructions(), [try XCTUnwrap(try fixture.threadRequest()["developerInstructions"] as? String)])
        XCTAssertEqual(try fixture.rpcRequests().filter { $0["method"] as? String == "turn/start" }.count, 2)
        service.endConversation()
    }

    @MainActor
    func testASessionThatCodexFailsToUpdateIsKept() async throws {
        let cache = AgentSessionCache(directory: try folder())
        let fixture = try FakeCodex(responseJSON: Self.reply, delay: 0.01, resumable: true)
        defer { fixture.remove() }
        let project = try earlierSession(in: cache, vendor: .codex, session: "thread", guidance: nil)
        try fixture.saveThread(instructions: Self.old)
        let service = CodexService(sessions: cache)
        try fixture.refuse("thread/inject_items", code: -32603, message: "failed to record items: No space left on device (os error 28)")
        do {
            try await request("Add a hole", service, project, fixture.executable)
            XCTFail("The request must fail.")
        } catch { XCTAssertEqual(error.localizedDescription, "failed to record items: No space left on device (os error 28)") }
        try fixture.refuseNothing()
        try await request("Add a hole", service, project, fixture.executable)
        XCTAssertEqual(try threadMethods(fixture), ["thread/resume", "thread/inject_items", "thread/resume", "thread/inject_items"])
        XCTAssertEqual(try fixture.modelInstructions().count, 2)
        service.endConversation()
    }

    @MainActor
    func testAResumedClaudeSessionFollowsTheCurrentInstructions() async throws {
        // Claude Code 2.1.354 sends the prompt recorded with a session's first
        // request; 2.1.256 has neither the record nor the option.
        for version in ["2.1.354", "2.1.256"] {
            let cache = AgentSessionCache(directory: try folder())
            let claude = try ClaudeSessionFixture(version: version, recordedPrompt: Self.old)
            let project = try earlierSession(in: cache, vendor: .claude, session: "session-1", guidance: "another build")
            let service = CodexService(sessions: cache)
            for prompt in ["Add a hole", "Add a lid"] { try await request(prompt, service, project, claude.executable, vendor: .claude) }
            service.endConversation()
            let launches = try claude.launches()
            XCTAssertEqual(launches.count, 2, version)
            for launch in launches {
                XCTAssertTrue(launch.prompt.hasPrefix("You are the CAD designer inside LAD"), "\(version): \(launch.prompt.prefix(80))")
                XCTAssertTrue(launch.request.hasPrefix("CONTINUING THIS DESIGN'S CONVERSATION\n"))
                XCTAssertFalse(launch.request.contains("You are the CAD designer inside LAD"))
            }
            let notice = "CURRENT LAD DESIGN INSTRUCTIONS\n"
            XCTAssertEqual(launches.map { $0.request.contains(notice) }, [true, false], "The session is told once.")
            try assertNamesToolDefinitions(launches[0].request)
        }
    }

    @MainActor
    func testANewSessionNeedsNoUpdate() async throws {
        let codex = try FakeCodex(responseJSON: Self.reply, delay: 0.01, resumable: true)
        defer { codex.remove() }
        let claude = try ClaudeSessionFixture(version: "2.1.354", recordedPrompt: nil)
        for (vendor, executable) in [(AgentVendor.codex, codex.executable), (.claude, claude.executable)] {
            let service = CodexService()
            for prompt in ["Make a box", "Add a lid"] { try await request(prompt, service, nil, executable, vendor: vendor) }
            service.endConversation()
        }
        XCTAssertEqual(try threadMethods(codex), ["thread/start", "thread/resume"])
        XCTAssertEqual(try codex.modelInstructions().count, 1)
        XCTAssertFalse(try claude.launches().contains { $0.request.contains("CURRENT LAD DESIGN INSTRUCTIONS") })
    }

    func testGuidanceIsIdentifiedByItsInstructionsAndTools() throws {
        let directory = try folder()
        let server = directory.appendingPathComponent("agent_server.py")
        let tools = directory.appendingPathComponent("agent-tools.json")
        try Data("server".utf8).write(to: server)
        try Data("tools".utf8).write(to: tools)
        let first = try AgentGuidance(instructions: "rules", server: server).digest
        XCTAssertEqual(try AgentGuidance(instructions: "rules", server: server).digest, first)
        XCTAssertNotEqual(try AgentGuidance(instructions: "new rules", server: server).digest, first)
        try Data("new tools".utf8).write(to: tools)
        XCTAssertNotEqual(try AgentGuidance(instructions: "rules", server: server).digest, first)
        try Data("tools".utf8).write(to: tools)
        try Data("new server".utf8).write(to: server)
        XCTAssertNotEqual(try AgentGuidance(instructions: "rules", server: server).digest, first)
    }

    func testClaudeCodeReleaseIsRead() async throws {
        for (output, version) in [("echo '2.1.354 (Claude Code)'", [2, 1, 354]), ("echo 'Unknown'", nil), ("exit 1", nil)] {
            let directory = try folder()
            let binary = directory.appendingPathComponent("claude")
            try Data("#!/bin/sh\n\(output)\n".utf8).write(to: binary)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
            let read = await ClaudeExecutable.version(of: binary)
            XCTAssertEqual(read, version)
        }
    }

    private static let reply = #"{"status":"message","message":"Ready.","model":null}"#

    @MainActor
    private func request(_ prompt: String, _ service: CodexService, _ project: AgentConversationKey?, _ executable: URL,
                         vendor: AgentVendor = .codex) async throws {
        let result = try await service.generate(vendor: vendor, project: project, prompt: prompt, current: nil, history: [],
                                                executable: executable.path, model: "", onProgress: { _ in })
        XCTAssertEqual(result, .response("Ready."))
    }

    /// A design whose session another LAD build began.
    @MainActor
    private func earlierSession(in cache: AgentSessionCache, vendor: AgentVendor, session: String,
                                guidance: String?) throws -> AgentConversationKey {
        let project = AgentConversationKey(path: "/Designs/Bracket.lad", projectID: UUID())
        let conversation = try AgentConversation(vendor: vendor, in: cache.directory)
        conversation.sessionID = session
        conversation.guidance = guidance
        cache.store(conversation, for: project)
        return project
    }

    private func assertNamesToolDefinitions(_ text: String, line: UInt = #line) throws {
        let start = try XCTUnwrap(text.range(of: "CURRENT LAD TOOL DEFINITIONS FILE:\n"), line: line).upperBound
        let path = try JSONDecoder().decode(String.self, from: Data(try XCTUnwrap(text[start...].split(separator: "\n").first).utf8))
        let tools = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [[String: Any]])
        XCTAssertTrue(tools.contains { $0["name"] as? String == "lad_build" && $0["inputSchema"] != nil }, line: line)
    }

    private func folder() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-AgentGuidance-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func threadMethods(_ fixture: FakeCodex) throws -> [String] {
        try fixture.rpcRequests().compactMap { $0["method"] as? String }.filter { $0.hasPrefix("thread/") }
    }
}

/// A Claude Code whose session keeps the system prompt of its first request
/// the way releases since 2.1.265 do, or not at all, as earlier ones.
private struct ClaudeSessionFixture {
    struct Launch: Decodable {
        /// The system prompt the model sees.
        var prompt: String
        var request: String
    }

    let executable: URL
    private let log: URL

    init(version: String, recordedPrompt: String?) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-ClaudeSession-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        executable = directory.appendingPathComponent("claude")
        log = directory.appendingPathComponent("launches.jsonl")
        if let recordedPrompt { try Data(recordedPrompt.utf8).write(to: directory.appendingPathComponent("prompt.txt")) }
        try Data("""
        #!/usr/bin/python3
        import json, pathlib, sys
        ROOT = pathlib.Path(__file__).parent
        VERSION = '\(version)'
        release = tuple(map(int, VERSION.split('.')))
        arguments = sys.argv[1:]
        if arguments == ['--version']:
            print(VERSION + ' (Claude Code)'); sys.exit(0)
        def value(name): return arguments[arguments.index(name) + 1] if name in arguments else None
        snapshot = value('--system-prompt-snapshot')
        if snapshot is not None and release < (2, 1, 257):
            sys.exit("error: unknown option '--system-prompt-snapshot'")
        prompt = value('--append-system-prompt')
        recorded = ROOT / 'prompt.txt'
        if release >= (2, 1, 265) and snapshot != 'off':
            if value('--resume') and recorded.exists(): prompt = recorded.read_text()
            else: recorded.write_text(prompt)
        frame = json.loads(sys.stdin.readline())
        with open(ROOT / 'launches.jsonl', 'a') as log:
            log.write(json.dumps({'prompt': prompt, 'request': frame['message']['content'][0]['text']}) + '\\n')
        def send(item): print(json.dumps(item), flush=True)
        send({'type': 'system', 'subtype': 'init', 'session_id': 'session-1', 'model': 'claude-test',
              'mcp_servers': [{'name': 'lad', 'status': 'connected'}]})
        send({'type': 'command_lifecycle', 'command_uuid': frame['uuid'], 'state': 'started'})
        output = {'status': 'message', 'message': 'Ready.', 'model': None}
        send({'type': 'result', 'subtype': 'success', 'is_error': False, 'result': json.dumps(output),
              'structured_output': output, 'num_turns': 1})
        for line in sys.stdin: pass
        """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    }

    func launches() throws -> [Launch] {
        try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map {
            try JSONDecoder().decode(Launch.self, from: Data($0.utf8))
        }
    }
}
