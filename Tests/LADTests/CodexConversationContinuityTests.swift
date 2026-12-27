import Foundation
import XCTest
@testable import LAD

/// A design's requests continue one agent conversation in one private task
/// workspace, so the agent keeps what it already read and analyzed.
final class CodexConversationContinuityTests: XCTestCase {
    @MainActor
    func testFollowUpResumesTheDesignConversationInItsWorkspace() async throws {
        let fixture = try FakeCodex(responseJSON: try reply("The board outline is 80 x 50 mm."), delay: 0.01, resumable: true)
        defer { fixture.remove() }
        let service = CodexService()
        _ = try await service.generate(prompt: "Analyze the attached board", current: nil,
            history: [ChatMessage(role: "user", content: "EARLIER_REQUEST_MARKER")],
            executable: fixture.executable.path, model: "", onProgress: { _ in })
        let workspace = try workingDirectory(fixture)
        let first = try String(contentsOf: fixture.inputURL, encoding: .utf8)
        XCTAssertFalse(first.contains("EARLIER_REQUEST_MARKER"), "The conversation is a file reference, not prompt text.")
        XCTAssertTrue(first.hasPrefix("DESIGN CONTEXT\n"), "A new conversation's request is not marked as continuing.")
        XCTAssertEqual(try fixture.stagedConversation(request: first).map(\.content), ["EARLIER_REQUEST_MARKER"])
        XCTAssertFalse(first.contains("CONTINUING THIS DESIGN'S CONVERSATION"))
        let start = try XCTUnwrap(try fixture.rpcRequests().first { $0["method"] as? String == "thread/start" }?["params"] as? [String: Any])
        XCTAssertEqual(start["ephemeral"] as? Bool, false, "The app-server must save the thread so it can be resumed.")
        let instructions = try XCTUnwrap(start["developerInstructions"] as? String)
        XCTAssertTrue(instructions.contains("You are the CAD designer inside LAD"))
        XCTAssertTrue(instructions.contains("In a new conversation, read its latest messages before acting on the request"))
        XCTAssertFalse(first.contains("JSON Lines"), "The conversation file is described in the design instructions.")
        XCTAssertFalse(first.contains("You are the CAD designer inside LAD"),
                       "Design instructions are developer instructions, which survive the agent's context compaction.")
        // Analysis the agent wrote during the first request.
        try Data("outline 80 x 50".utf8).write(to: workspace.appendingPathComponent("board-notes.txt"))

        let history = [ChatMessage(role: "user", content: "EARLIER_REQUEST_MARKER"),
                       ChatMessage(role: "user", content: "Analyze the attached board"),
                       ChatMessage(role: "assistant", content: "Reading the board file.", phase: "commentary"),
                       ChatMessage(role: "assistant", content: "The board outline is 80 x 50 mm.", phase: "response")]
        _ = try await service.generate(prompt: "Add mounting holes", current: nil, history: history,
            executable: fixture.executable.path, model: "", onProgress: { _ in })
        XCTAssertEqual(try threadMethods(fixture), ["thread/start", "thread/resume"])
        let resume = try fixture.threadRequest()
        XCTAssertEqual(resume["threadId"] as? String, "thread")
        XCTAssertEqual(resume["excludeTurns"] as? Bool, true, "Resuming must not return the thread's complete history to LAD.")
        XCTAssertEqual(resume["developerInstructions"] as? String, instructions,
                       "A resumed thread keeps the design instructions for later compaction.")
        XCTAssertEqual(try workingDirectory(fixture), workspace)
        XCTAssertEqual(try String(contentsOf: workspace.appendingPathComponent("board-notes.txt"), encoding: .utf8), "outline 80 x 50",
                       "Files the agent wrote stay available to its next request.")
        let second = try String(contentsOf: fixture.inputURL, encoding: .utf8)
        XCTAssertTrue(second.hasPrefix("CONTINUING THIS DESIGN'S CONVERSATION\n\nDESIGN CONTEXT\n"),
                      "The rules for a continued conversation are in the design instructions, not repeated with every turn.")
        XCTAssertTrue(instructions.contains("A request that begins with CONTINUING THIS DESIGN'S CONVERSATION continues your earlier conversation"))
        XCTAssertTrue(instructions.contains("LAD tool artifact IDs from earlier turns are no longer valid"))
        XCTAssertFalse(second.contains("artifact IDs"))
        XCTAssertTrue(second.contains("SINCE YOUR LAST TURN:\nASSISTANT [response]: The board outline is 80 x 50 mm.\n\nUSER REQUEST:\nAdd mounting holes"))
        XCTAssertFalse(second.contains("EARLIER_REQUEST_MARKER"), "The resumed conversation already holds the earlier requests.")
        XCTAssertFalse(second.contains("Reading the board file."))
        XCTAssertFalse(second.contains("Read its latest messages"))
        let saved = try fixture.stagedConversation(request: second)
        XCTAssertEqual(saved.map(\.content), ["EARLIER_REQUEST_MARKER", "Analyze the attached board", "The board outline is 80 x 50 mm."],
                       "The whole conversation stays available to search, without progress updates.")
        XCTAssertEqual(saved.map(\.id), [history[0].id, history[1].id, history[3].id])
        XCTAssertEqual(saved.last?.phase, "response")

        service.endConversation()
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.path),
                       "The task workspace is removed when the design's conversation ends.")
    }

    @MainActor
    func testUnresumableConversationContinuesInANewConversation() async throws {
        let fixture = try FakeCodex(responseJSON: try reply("Ready."), delay: 0.01, resumable: false)
        defer { fixture.remove() }
        let service = CodexService()
        _ = try await service.generate(prompt: "Analyze the attached board", current: nil, history: [],
            executable: fixture.executable.path, model: "", onProgress: { _ in })
        let original = try workingDirectory(fixture)

        let capture = ConversationActivityCapture()
        let result = try await service.generate(prompt: "Add mounting holes", current: nil,
            history: [ChatMessage(role: "user", content: "Analyze the attached board")],
            executable: fixture.executable.path, model: "", onProgress: { _ in }, onActivity: { capture.append($0) })
        XCTAssertEqual(result, .response("Ready."))
        let notice = try XCTUnwrap(capture.events.first { $0.title == "Earlier session not resumed" },
                                   "The task audit must show that the request continued in a new session.")
        XCTAssertTrue(notice.output?.contains("no rollout found for thread id thread") == true)
        XCTAssertEqual(try threadMethods(fixture), ["thread/start", "thread/resume", "thread/start"])
        XCTAssertEqual(try fixture.rpcRequests().filter { $0["method"] as? String == "turn/start" }.count, 2,
                       "The request runs once, in the new conversation.")
        let request = try String(contentsOf: fixture.inputURL, encoding: .utf8)
        XCTAssertTrue(request.hasPrefix("DESIGN CONTEXT\n"), "A new conversation reads the saved conversation instead.")
        XCTAssertEqual(try fixture.stagedConversation(request: request).map(\.content), ["Analyze the attached board"])
        XCTAssertFalse(request.contains("CONTINUING THIS DESIGN'S CONVERSATION"))
        let replacement = try workingDirectory(fixture)
        XCTAssertNotEqual(replacement, original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        try fixture.assertJobWasCleanedUp(ending: service)
    }

    /// Only a session that does not exist is replaced at once. The other errors
    /// are those of Codex 0.179.0, and can end without the session's loss.
    @MainActor
    func testASessionThatIsNotMissingIsKeptWhenItCannotBeResumed() async throws {
        let refusals: [(Int, String)] = [
            (-32603, "failed to read thread: Permission denied (os error 13)"),
            (-32600, "failed to load configuration: invalid transport"),
            (-32600, "session thread is archived. Run `codex unarchive thread` to unarchive it first."),
            (-32600, "This chat uses model provider “gateway”, which is no longer configured."),
            (-32603, "error resuming thread: Fatal error: Failed to initialize session: required MCP servers failed to initialize: lad"),
            (-32600, "thread thread is closing; retry after it has closed"),
        ]
        for (code, message) in refusals {
            let fixture = try FakeCodex(responseJSON: try reply("Ready."), delay: 0.01, resumable: true)
            defer { fixture.remove() }
            let service = CodexService(sessions: nil), capture = ConversationActivityCapture()
            _ = try await service.generate(prompt: "Analyze the attached board", current: nil, history: [],
                executable: fixture.executable.path, model: "", onProgress: { _ in })
            let workspace = try workingDirectory(fixture)

            try fixture.refuse("thread/resume", code: code, message: message)
            do {
                _ = try await service.generate(prompt: "Add mounting holes", current: nil, history: [],
                    executable: fixture.executable.path, model: "", onProgress: { _ in }, onActivity: { capture.append($0) })
                XCTFail("The request must fail: \(message)")
            } catch {
                XCTAssertEqual(error.localizedDescription, message)
            }
            XCTAssertFalse(capture.events.contains { $0.title == "Earlier session not resumed" }, message)
            XCTAssertEqual(try threadMethods(fixture).filter { $0 == "thread/start" }.count, 1, message)

            try fixture.refuseNothing()
            _ = try await service.generate(prompt: "Add mounting holes", current: nil, history: [],
                executable: fixture.executable.path, model: "", onProgress: { _ in })
            XCTAssertEqual(try fixture.threadRequest()["threadId"] as? String, "thread", message)
            XCTAssertEqual(try workingDirectory(fixture), workspace, message)
            try fixture.assertJobWasCleanedUp(ending: service)
        }
    }

    /// A damaged session fails every time, so a design must not depend on it.
    @MainActor
    func testASessionThatCanNeverBeResumedIsReplacedAtTheNextRequest() async throws {
        let fixture = try FakeCodex(responseJSON: try reply("Ready."), delay: 0.01, resumable: true)
        defer { fixture.remove() }
        let service = CodexService(), capture = ConversationActivityCapture()
        func generate(_ prompt: String) async throws -> CodexProjectResult {
            try await service.generate(prompt: prompt, current: nil, history: [], executable: fixture.executable.path, model: "",
                onProgress: { _ in }, onActivity: { capture.append($0) })
        }
        _ = try await generate("Analyze the attached board")
        let original = try workingDirectory(fixture)
        try fixture.refuse("thread/resume", code: -32603, message: "failed to read thread: rollout is empty")
        do {
            _ = try await generate("Add mounting holes")
            XCTFail("The first failure keeps the session.")
        } catch { XCTAssertEqual(error.localizedDescription, "failed to read thread: rollout is empty") }
        let result = try await generate("Add mounting holes")
        XCTAssertEqual(result, .response("Ready."))
        XCTAssertTrue(capture.events.contains { $0.title == "Session failed again" && $0.output?.contains("rollout is empty") == true })
        XCTAssertEqual(try threadMethods(fixture), ["thread/start", "thread/resume", "thread/resume", "thread/start"])
        XCTAssertNotEqual(try workingDirectory(fixture), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))

        try fixture.refuseNothing()
        _ = try await generate("Add a lid")
        XCTAssertEqual(try threadMethods(fixture).last, "thread/resume", "The new session became the design's conversation.")
        try fixture.assertJobWasCleanedUp(ending: service)
    }

    /// What keeps every session from starting is no reason to give one up.
    @MainActor
    func testASessionIsKeptWhenANewOneCannotStartEither() async throws {
        for vendor in AgentVendor.allCases {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-Unstartable-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let executable = directory.appendingPathComponent(vendor.rawValue), started = directory.appendingPathComponent("started")
            try Data("""
            #!/usr/bin/python3
            import sys
            if sys.argv[1:] == ['--version']: print('2.1.357 (Claude Code)'); sys.exit(0)
            with open('\(started.path)', 'a') as file: file.write('started\\n')
            sys.stderr.write('The configuration is damaged.\\n'); sys.exit(1)
            """.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            let cache = AgentSessionCache(directory: directory.appendingPathComponent("Agents"))
            let project = AgentConversationKey(path: "/Designs/Bracket.lad", projectID: UUID())
            let earlier = try AgentConversation(vendor: vendor, in: cache.directory)
            earlier.sessionID = "session-0"
            cache.store(earlier, for: project)
            let service = CodexService(sessions: cache)
            // The second failure in a row also tries a new session, the third does not.
            for (request, starts) in [(1, 1), (2, 3), (3, 4)] {
                do {
                    _ = try await service.generate(vendor: vendor, project: project, prompt: "Add mounting holes", current: nil,
                        history: [], executable: executable.path, model: "", onProgress: { _ in })
                    XCTFail("\(vendor.rawValue), request \(request)")
                } catch { XCTAssertTrue(error.localizedDescription.contains("The configuration is damaged."), "\(error)") }
                XCTAssertEqual(try String(contentsOf: started, encoding: .utf8).split(separator: "\n").count, starts, "\(vendor.rawValue), request \(request)")
                XCTAssertEqual(cache.entries.map(\.sessionID), ["session-0"], "\(vendor.rawValue), request \(request)")
            }
            service.endConversation()
        }
    }

    /// Claude Code itself reports a damaged session as one it does not have.
    /// Whatever else keeps it from resuming one ends its process.
    @MainActor
    func testAClaudeSessionThatIsNotMissingIsKeptUntilANewOneTakesTheRequest() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-Unresumable-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("claude")
        try Data("""
        #!/usr/bin/python3
        import json, sys
        if sys.argv[1:] == ['--version']: print('2.1.357 (Claude Code)'); sys.exit(0)
        if '--resume' in sys.argv: sys.stderr.write('Error: the session cannot be read.\\n'); sys.exit(1)
        def send(item): print(json.dumps(item), flush=True)
        frame = json.loads(sys.stdin.readline())
        send({'type': 'system', 'subtype': 'init', 'session_id': 'session-1', 'mcp_servers': [{'name': 'lad', 'status': 'connected'}]})
        send({'type': 'command_lifecycle', 'command_uuid': frame['uuid'], 'state': 'started'})
        output = {'status': 'message', 'message': 'Ready.', 'model': None}
        send({'type': 'result', 'subtype': 'success', 'is_error': False, 'structured_output': output, 'num_turns': 1})
        for line in sys.stdin: pass
        """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let cache = AgentSessionCache(directory: directory.appendingPathComponent("Agents"))
        let project = AgentConversationKey(path: "/Designs/Bracket.lad", projectID: UUID())
        let earlier = try AgentConversation(vendor: .claude, in: cache.directory)
        earlier.sessionID = "session-0"
        cache.store(earlier, for: project)
        let service = CodexService(sessions: cache)
        func generate() async throws -> CodexProjectResult {
            try await service.generate(vendor: .claude, project: project, prompt: "Add mounting holes", current: nil, history: [],
                executable: executable.path, model: "", onProgress: { _ in })
        }
        do { _ = try await generate(); XCTFail("The first failure keeps the session.") }
        catch { XCTAssertTrue(error.localizedDescription.contains("the session cannot be read"), "\(error)") }
        XCTAssertEqual(cache.entries.map(\.sessionID), ["session-0"])
        let result = try await generate()
        XCTAssertEqual(result, .response("Ready."))
        XCTAssertEqual(cache.entries.map(\.sessionID), ["session-1"])
        service.endConversation()
    }

    /// Claude Code ends without reading a request that needs a session it does
    /// not have. A large one is then still being written.
    @MainActor
    func testARequestOfAnySizeReplacesAMissingClaudeSession() async throws {
        for prompt in ["Add mounting holes", String(repeating: "Add mounting holes. ", count: 20_000)] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-MissingSession-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let executable = directory.appendingPathComponent("claude")
            try Data("""
            #!/usr/bin/python3
            import json, os, sys, time
            if sys.argv[1:] == ['--version']: print('2.1.357 (Claude Code)'); sys.exit(0)
            def send(item): print(json.dumps(item), flush=True)
            if '--resume' in sys.argv:
                os.close(0); time.sleep(0.2)
                send({'type': 'result', 'subtype': 'error_during_execution', 'is_error': True, 'num_turns': 0,
                      'errors': ['No conversation found with session ID: session-0'], 'startup_failure_reason': 'resume_target_not_found'})
                sys.exit(1)
            frame = json.loads(sys.stdin.readline())
            send({'type': 'system', 'subtype': 'init', 'session_id': 'session-1', 'mcp_servers': [{'name': 'lad', 'status': 'connected'}]})
            send({'type': 'command_lifecycle', 'command_uuid': frame['uuid'], 'state': 'started'})
            output = {'status': 'message', 'message': str(len(frame['message']['content'][0]['text'])), 'model': None}
            send({'type': 'result', 'subtype': 'success', 'is_error': False, 'structured_output': output, 'num_turns': 1})
            for line in sys.stdin: pass
            """.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            let cache = AgentSessionCache(directory: directory.appendingPathComponent("Agents"))
            let project = AgentConversationKey(path: "/Designs/Bracket.lad", projectID: UUID())
            let earlier = try AgentConversation(vendor: .claude, in: cache.directory)
            earlier.sessionID = "session-0"
            cache.store(earlier, for: project)
            let service = CodexService(sessions: cache), capture = ConversationActivityCapture()
            guard case .response(let length) = try await service.generate(vendor: .claude, project: project, prompt: prompt, current: nil,
                history: [], executable: executable.path, model: "", onProgress: { _ in }, onActivity: { capture.append($0) }) else {
                return XCTFail("The stand-in answers with a message.")
            }
            XCTAssertGreaterThan(try XCTUnwrap(Int(length)), prompt.count, "The new session receives the whole request.")
            XCTAssertTrue(capture.events.contains { $0.title == "Earlier session not resumed" })
            XCTAssertEqual(cache.entries.map(\.sessionID), ["session-1"])
            service.endConversation()
        }
    }

    @MainActor
    func testTheDefaultReasoningFollowsAnExplicitLevelInTheSameSession() async throws {
        let fixture = try FakeCodex(responseJSON: try reply("Ready."), delay: 0.01, resumable: true)
        defer { fixture.remove() }
        let service = CodexService()
        for (model, effort) in [("deep", "high"), ("deep", ""), ("deep", "low"), ("quick", "low"), ("quick", "")] {
            _ = try await service.generate(prompt: "Make a box", current: nil, history: [], executable: fixture.executable.path,
                model: model, reasoningEffort: try XCTUnwrap(CodexReasoningEffort(rawValue: effort)), onProgress: { _ in })
        }
        XCTAssertEqual(try fixture.turnSettings(), [["deep", "high"], ["deep", "default"], ["deep", "low"], ["quick", "low"], ["quick", "default"]])
        XCTAssertEqual(try threadMethods(fixture), ["thread/start"] + Array(repeating: "thread/resume", count: 4))
        try fixture.assertJobWasCleanedUp(ending: service)
    }

    @MainActor
    func testFailedTaskKeepsTheConversation() async throws {
        let fixture = try FakeCodex(body: try scenario([.fail]), resumable: true)
        defer { fixture.remove() }
        let service = CodexService()
        await assertFails(service, fixture, "Make a box")
        let workspace = try workingDirectory(fixture)
        _ = try await service.generate(prompt: "Make a box again", current: nil, history: [],
            executable: fixture.executable.path, model: "", onProgress: { _ in })
        XCTAssertEqual(try threadMethods(fixture), ["thread/start", "thread/resume"],
                       "A failed task does not make the agent's session unusable.")
        XCTAssertEqual(try workingDirectory(fixture), workspace)
        try fixture.assertJobWasCleanedUp(ending: service)
    }

    @MainActor
    func testFailureBeforeResumingKeepsTheConversation() async throws {
        let fixture = try FakeCodex(responseJSON: try reply("Ready."), delay: 0.01, resumable: true)
        defer { fixture.remove() }
        let service = CodexService()
        _ = try await service.generate(prompt: "Analyze the attached board", current: nil, history: [],
            executable: fixture.executable.path, model: "", onProgress: { _ in })
        let workspace = try workingDirectory(fixture)

        try fixture.failNextResume()
        let capture = ConversationActivityCapture()
        var history = [ChatMessage(role: "user", content: "Analyze the attached board"),
                       ChatMessage(role: "assistant", content: "Ready.", phase: "response")]
        do {
            _ = try await service.generate(prompt: "Add mounting holes", current: nil, history: history,
                executable: fixture.executable.path, model: "", onProgress: { _ in }, onActivity: { capture.append($0) })
            XCTFail("The request must fail when the app-server stops before resuming.")
        } catch let error as CodexError {
            XCTAssertTrue(error.localizedDescription.contains("The app-server stopped before resuming."))
        }
        XCTAssertFalse(capture.events.contains { $0.title == "Earlier session not resumed" })
        XCTAssertEqual(try threadMethods(fixture), ["thread/start", "thread/resume"],
                       "Only the agent's refusal to resume replaces the conversation.")

        history += [ChatMessage(role: "user", content: "Add mounting holes"),
                    ChatMessage(role: "system", content: "Design could not be completed: The app-server stopped before resuming.")]
        _ = try await service.generate(prompt: "Try again", current: nil, history: history,
            executable: fixture.executable.path, model: "", onProgress: { _ in })
        XCTAssertEqual(try threadMethods(fixture), ["thread/start", "thread/resume", "thread/resume"])
        XCTAssertEqual(try fixture.threadRequest()["threadId"] as? String, "thread")
        XCTAssertEqual(try workingDirectory(fixture), workspace)
        XCTAssertTrue(try String(contentsOf: fixture.inputURL, encoding: .utf8).contains(
            "SINCE YOUR LAST TURN:\nASSISTANT [response]: Ready.\n\nUSER: Add mounting holes\n\nSYSTEM: Design could not be completed: The app-server stopped before resuming.\n\nUSER REQUEST:\nTry again"),
            "The session never received the failed request, so it is part of what it has not seen.")

        // Once a request reaches the session, the next one starts after it.
        history += [ChatMessage(role: "user", content: "Try again"), ChatMessage(role: "assistant", content: "Ready.", phase: "response")]
        _ = try await service.generate(prompt: "Thanks", current: nil, history: history,
            executable: fixture.executable.path, model: "", onProgress: { _ in })
        XCTAssertTrue(try String(contentsOf: fixture.inputURL, encoding: .utf8).contains(
            "SINCE YOUR LAST TURN:\nASSISTANT [response]: Ready.\n\nUSER REQUEST:\nThanks"))
        try fixture.assertJobWasCleanedUp(ending: service)
    }

    @MainActor
    func testFullResumedConversationContinuesInANewConversation() async throws {
        let fixture = try FakeCodex(body: try scenario([.reply, .full]), resumable: true)
        defer { fixture.remove() }
        let service = CodexService()
        _ = try await service.generate(prompt: "Analyze the attached board", current: nil, history: [],
            executable: fixture.executable.path, model: "", onProgress: { _ in })
        let original = try workingDirectory(fixture)

        let capture = ConversationActivityCapture()
        let result = try await service.generate(prompt: "Add mounting holes", current: nil,
            history: [ChatMessage(role: "user", content: "Analyze the attached board")],
            executable: fixture.executable.path, model: "", onProgress: { _ in }, onActivity: { capture.append($0) })
        XCTAssertEqual(result, .response("Ready."))
        let notice = try XCTUnwrap(capture.events.first { $0.title == "Session context full" })
        XCTAssertTrue(notice.output?.contains("The context window is full.") == true)
        XCTAssertEqual(try threadMethods(fixture), ["thread/start", "thread/resume", "thread/start"],
                       "The request runs once more, in a new conversation.")
        let request = try String(contentsOf: fixture.inputURL, encoding: .utf8)
        XCTAssertTrue(request.hasPrefix("DESIGN CONTEXT\n"), "A new conversation reads the saved conversation instead.")
        XCTAssertNotEqual(try workingDirectory(fixture), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        try fixture.assertJobWasCleanedUp(ending: service)
    }

    @MainActor
    func testFullNewConversationIsNotRunAgain() async throws {
        let fixture = try FakeCodex(body: try scenario([.full]), resumable: true)
        defer { fixture.remove() }
        let service = CodexService()
        do {
            _ = try await service.generate(prompt: "Analyze the attached board", current: nil, history: [],
                executable: fixture.executable.path, model: "", onProgress: { _ in })
            XCTFail("A new conversation whose context is full must not complete.")
        } catch let error as AgentConversationUnavailable {
            XCTAssertEqual(error.localizedDescription, "The context window is full.")
        }
        XCTAssertEqual(try threadMethods(fixture), ["thread/start"], "A new conversation would be full again.")
        _ = try await service.generate(prompt: "Analyze the attached board", current: nil, history: [],
            executable: fixture.executable.path, model: "", onProgress: { _ in })
        XCTAssertEqual(try threadMethods(fixture), ["thread/start", "thread/start"],
                       "The design's next request starts a new conversation.")
        try fixture.assertJobWasCleanedUp(ending: service)
    }

    @MainActor
    func testFullConversationCarriesAddedInformationIntoTheNewConversation() async throws {
        let release = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-FakeCodex-release-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: release) }
        let fixture = try FakeCodex(body: try scenario([.reply, .full], release: release), resumable: true)
        defer { fixture.remove() }
        let service = CodexService()
        _ = try await service.generate(prompt: "Analyze the attached board", current: nil, history: [],
            executable: fixture.executable.path, model: "", onProgress: { _ in })
        let original = try workingDirectory(fixture)

        let request = Task {
            try await service.generate(prompt: "Add mounting holes", current: nil,
                history: [ChatMessage(role: "user", content: "Analyze the attached board")],
                executable: fixture.executable.path, model: "", onProgress: { _ in })
        }
        let deadline = Date().addingTimeInterval(5)
        while !service.canSteer {
            guard Date() < deadline else { request.cancel(); return XCTFail("The resumed task never accepted additions.") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let source = SourceAttachment(name: "holes.py", path: "/Designs/holes.py", content: "HOLE_SOURCE_MARKER", sha256: "holes")
        _ = try await service.steer(prompt: "Use M3 screws", attachments: [source])
        try Data().write(to: release)
        let result = try await request.value
        XCTAssertEqual(result, .response("Ready."))

        XCTAssertEqual(try threadMethods(fixture), ["thread/start", "thread/resume", "thread/start"])
        XCTAssertNotEqual(try workingDirectory(fixture), original)
        let input = try String(contentsOf: fixture.inputURL, encoding: .utf8)
        XCTAssertTrue(input.contains("USER REQUEST:\nAdd mounting holes\n\nADDITIONAL USER INFORMATION FOR THE CURRENT DESIGN TASK:\nUse M3 screws"),
                      "The new conversation receives what the user added to the request in the full one.")
        let references = try XCTUnwrap(input.components(separatedBy: "ATTACHED SOURCE FILE REFERENCES (JSON):\n").last?
            .split(separator: "\n").first)
        let staged = try XCTUnwrap(try JSONDecoder().decode([CodexSourceReference].self, from: Data(references.utf8)).first)
        XCTAssertEqual(staged.attachmentID, source.id)
        XCTAssertEqual(String(decoding: try fixture.capturedData(at: staged.readPath), as: UTF8.self), "HOLE_SOURCE_MARKER",
                       "The addition's files are staged again in the new conversation's workspace.")
        try fixture.assertJobWasCleanedUp(ending: service)
    }

    @MainActor
    func testRepeatedlyFailingSessionIsReplacedByANewOneThatCompletesTheRequest() async throws {
        let fixture = try FakeCodex(body: try scenario([.reply, .fail, .fail, .reply, .fail]), resumable: true)
        defer { fixture.remove() }
        let service = CodexService()
        _ = try await service.generate(prompt: "Analyze the attached board", current: nil, history: [],
            executable: fixture.executable.path, model: "", onProgress: { _ in })
        let original = try workingDirectory(fixture)
        await assertFails(service, fixture, "Add mounting holes")
        XCTAssertEqual(try threadMethods(fixture), ["thread/start", "thread/resume"], "One failure keeps the session.")

        let capture = ConversationActivityCapture()
        let result = try await service.generate(prompt: "Add mounting holes", current: nil, history: [],
            executable: fixture.executable.path, model: "", onProgress: { _ in }, onActivity: { capture.append($0) })
        XCTAssertEqual(result, .response("Ready."))
        XCTAssertTrue(capture.events.contains { $0.title == "Session failed again" && $0.output?.contains("The session failed.") == true })
        XCTAssertEqual(try threadMethods(fixture), ["thread/start", "thread/resume", "thread/resume", "thread/start"])
        let replacement = try workingDirectory(fixture)
        XCTAssertNotEqual(replacement, original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))

        await assertFails(service, fixture, "Add a lid")
        XCTAssertEqual(try threadMethods(fixture).last, "thread/resume")
        XCTAssertEqual(try workingDirectory(fixture), replacement, "The new session became the design's conversation.")
        try fixture.assertJobWasCleanedUp(ending: service)
    }

    @MainActor
    func testSessionContinuesWhenANewSessionFailsTheRequestToo() async throws {
        let fixture = try FakeCodex(body: try scenario([.reply, .fail, .fail, .fail, .fail]), resumable: true)
        defer { fixture.remove() }
        let service = CodexService()
        _ = try await service.generate(prompt: "Analyze the attached board", current: nil, history: [],
            executable: fixture.executable.path, model: "", onProgress: { _ in })
        let original = try workingDirectory(fixture)
        for _ in 0..<2 { await assertFails(service, fixture, "Add mounting holes") }
        XCTAssertEqual(try threadMethods(fixture), ["thread/start", "thread/resume", "thread/resume", "thread/start"])

        await assertFails(service, fixture, "Add mounting holes")
        XCTAssertEqual(try threadMethods(fixture), ["thread/start", "thread/resume", "thread/resume", "thread/start", "thread/resume"],
                       "The failure is not the session's, so its next failure runs once.")
        XCTAssertEqual(try workingDirectory(fixture), original)
        try fixture.assertJobWasCleanedUp(ending: service)
    }

    @MainActor
    func testLADRestagesItsOwnFoldersForEveryRequest() throws {
        let conversation = try AgentConversation(vendor: .codex)
        let workspace = conversation.workspace
        for folder in AgentConversation.restagedFolders {
            let url = workspace.appendingPathComponent(folder, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data("stale".utf8).write(to: url.appendingPathComponent("stale.json"))
        }
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: outside) }
        try Data("keep".utf8).write(to: outside.appendingPathComponent("user.txt"))
        try FileManager.default.createSymbolicLink(at: workspace.appendingPathComponent("tmp"), withDestinationURL: outside)
        try Data("analysis".utf8).write(to: workspace.appendingPathComponent("notes.txt"))

        try conversation.prepareForRequest()
        for folder in AgentConversation.restagedFolders {
            XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.appendingPathComponent(folder).path), folder)
        }
        XCTAssertEqual(try String(contentsOf: workspace.appendingPathComponent("notes.txt"), encoding: .utf8), "analysis")
        for folder in ["tmp", ".cache"] {
            let values = try workspace.appendingPathComponent(folder).resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            XCTAssertEqual(values.isDirectory, true, folder)
            XCTAssertEqual(values.isSymbolicLink, false, "\(folder) must be a real folder inside the workspace")
        }
        XCTAssertEqual(try String(contentsOf: outside.appendingPathComponent("user.txt"), encoding: .utf8), "keep",
                       "Replacing a linked folder must not touch its destination.")
    }

    @MainActor
    func testARejectedResponseIsCorrectedInTheSameSessionWithItsBuilds() async throws {
        let fixture = try CorrectionFixture(answers: ["not-a-build", CorrectionFixture.built])
        defer { fixture.remove() }
        let service = CodexService()
        let capture = ConversationActivityCapture()
        let result = try await service.generate(prompt: "Create a bracket", current: nil, history: [],
            executable: fixture.codex.executable.path, model: "", onProgress: { _ in }, onActivity: { capture.append($0) })
        guard case .ready(let delivered) = result else { return XCTFail("Expected the corrected design.") }
        XCTAssertEqual(delivered.script, ModelSpec.bracket.script)
        XCTAssertNotNil(service.validatedPreviews(for: delivered).design, "The correction delivers a build from the same turn's tools.")
        XCTAssertEqual(try threadMethods(fixture.codex), ["thread/start", "thread/resume"],
                       "The correction resumes the session that gave the rejected response.")
        XCTAssertEqual(try fixture.codex.rpcRequests().filter { $0["method"] as? String == "turn/start" }.count, 2)
        let correction = try String(contentsOf: fixture.codex.inputURL, encoding: .utf8)
        XCTAssertTrue(correction.hasPrefix("LAD could not accept your final response: This task has no build ‘not-a-build’."), correction)
        XCTAssertFalse(correction.contains("DESIGN CONTEXT"), "A correction restages nothing.")
        let notice = try XCTUnwrap(capture.events.first { $0.title == "Response not accepted" })
        XCTAssertEqual(notice.status, "failed")
        try fixture.codex.assertJobWasCleanedUp(ending: service)
    }

    @MainActor
    func testAResponseRejectedAgainAfterItsCorrectionFailsTheRequest() async throws {
        let fixture = try CorrectionFixture(answers: ["not-a-build", "still-not-a-build"])
        defer { fixture.remove() }
        let service = CodexService()
        do {
            _ = try await service.generate(prompt: "Create a bracket", current: nil, history: [],
                executable: fixture.codex.executable.path, model: "", onProgress: { _ in })
            XCTFail("A response rejected after its correction must fail the request.")
        } catch let error as CodexError {
            guard case .invalidModel(let reason) = error else { return XCTFail("Expected an invalid design, received \(error).") }
            XCTAssertTrue(reason.instructions.contains("still-not-a-build"), reason.instructions)
        }
        XCTAssertEqual(try fixture.codex.rpcRequests().filter { $0["method"] as? String == "turn/start" }.count, 2,
                       "A response gets one correction.")
        try fixture.codex.assertJobWasCleanedUp(ending: service)
    }

    @MainActor
    func testACorrectionThatCannotResumeTheSessionFailsWithTheRejection() async throws {
        let response = #"{"status":"ready","message":"","model":{"artifactID":"not-a-build","title":"Bracket","summary":"A bracket.","reorganizePartIDs":[]}}"#
        let fixture = try FakeCodex(responseJSON: response, delay: 0.01, resumable: false)
        defer { fixture.remove() }
        let service = CodexService()
        do {
            _ = try await service.generate(prompt: "Create a bracket", current: nil, history: [],
                executable: fixture.executable.path, model: "", onProgress: { _ in })
            XCTFail("The rejected response must stand.")
        } catch let error as CodexError {
            guard case .invalidModel(let reason) = error else { return XCTFail("Expected the rejection, received \(error).") }
            XCTAssertTrue(reason.instructions.contains("not-a-build"), reason.instructions)
        }
        XCTAssertEqual(try threadMethods(fixture), ["thread/start", "thread/resume"], "The request is not run again in a new session.")
        try fixture.assertJobWasCleanedUp(ending: service)
    }

    private func reply(_ message: String) throws -> String {
        let object: [String: Any] = ["status": "message", "message": message, "model": NSNull(), "assetIDs": []]
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private enum Call { case reply, fail, full }

    /// Each task of the fixture counts its call and ends as that call's entry
    /// says; later calls reply. A full context waits for `release`, if given.
    private func scenario(_ calls: [Call], release: URL? = nil) throws -> String {
        let counter = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-FakeCodex-calls-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: counter) }
        let failure: [String: Any] = ["method": "turn/completed", "params": ["threadId": "thread", "turn": [
            "id": "turn", "status": "failed", "items": [Any](),
            "error": ["message": "The context window is full.", "codexErrorInfo": "contextWindowExceeded"]]]]
        let line = String(decoding: try JSONSerialization.data(withJSONObject: failure), as: UTF8.self)
        let wait = release.map { "while [ ! -e '\($0.path)' ]; do sleep 0.02; done; " } ?? ""
        var body = "n=$(cat '\(counter.path)' 2>/dev/null || echo 0); echo $((n+1)) > '\(counter.path)'\ncase \"$n\" in\n"
        for (index, call) in calls.enumerated() {
            switch call {
            case .reply: continue
            case .fail: body += "\(index)) echo 'The session failed.' >&2; exit 3;;\n"
            case .full: body += "\(index)) \(wait)echo '\(line)'; exit 0;;\n"
            }
        }
        return body + "esac\nprintf '%s' '\(try reply("Ready."))' > \"$output\""
    }

    @MainActor
    private func assertFails(_ service: CodexService, _ fixture: FakeCodex, _ prompt: String,
                             file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await service.generate(prompt: prompt, current: nil, history: [],
                executable: fixture.executable.path, model: "", onProgress: { _ in })
            XCTFail("The request must fail.", file: file, line: line)
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("The session failed."), "\(error)", file: file, line: line)
        }
    }

    private func workingDirectory(_ fixture: FakeCodex) throws -> URL {
        URL(fileURLWithPath: try String(contentsOf: fixture.workingDirectoryURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func threadMethods(_ fixture: FakeCodex) throws -> [String] {
        try fixture.rpcRequests().compactMap { $0["method"] as? String }.filter { $0.hasPrefix("thread/") }
    }
}

/// An agent that builds the bracket in its first run and delivers
/// `answers[0]`, then `answers[1]` when LAD asks for a correction. `built`
/// stands for the artifactID of that first run's build.
private struct CorrectionFixture {
    static let built = "BUILT"
    let directory: URL
    let codex: FakeCodex

    init(answers: [String]) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-ResponseCorrection-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let configuration: [String: Any] = ["script": ModelSpec.bracket.script, "answers": answers,
            "turns": directory.appendingPathComponent("turns").path, "built": directory.appendingPathComponent("built").path]
        let encoded = try JSONSerialization.data(withJSONObject: configuration).base64EncodedString()
        codex = try FakeCodex(body: """
        python3 - <<'PY'
        import base64, fcntl, json, os, pathlib, time, uuid
        config=json.loads(base64.b64decode('\(encoded)'))
        turns=pathlib.Path(config['turns'])
        turn=int(turns.read_text()) if turns.exists() else 0
        turns.write_text(str(turn+1))
        built=pathlib.Path(config['built'])
        if turn==0:
            control=pathlib.Path('.lad-tools')
            identity=str(uuid.uuid4())
            pending=control/'requests'/f'{identity}.tmp'
            pending.write_text(json.dumps({'id':identity,'name':'lad_build','arguments':{'programPath':'bracket.py'}}))
            waiting=open(pending); fcntl.flock(waiting,fcntl.LOCK_EX)
            pathlib.Path('bracket.py').write_text(config['script'])
            pending.replace(pending.with_suffix('.json'))
            response=control/'responses'/f'{identity}.json'
            deadline=time.monotonic()+60
            while not response.exists() and time.monotonic()<deadline: time.sleep(0.01)
            value=json.loads(response.read_text())
            assert not value.get('isError'), value
            built.write_text(json.loads(value['content'][0]['text'])['artifactID'])
        answer=config['answers'][min(turn,1)]
        artifact=built.read_text() if answer=='\(Self.built)' else answer
        model={'artifactID':artifact,'title':'Bracket','summary':'A bracket.','reorganizePartIDs':[]}
        pathlib.Path(os.environ['output']).write_text(json.dumps({'status':'ready','message':'','model':model}))
        PY
        """, resumable: true)
    }

    func remove() { codex.remove(); try? FileManager.default.removeItem(at: directory) }
}

private final class ConversationActivityCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [ProjectActivityEvent] = []
    var events: [ProjectActivityEvent] { lock.lock(); defer { lock.unlock() }; return stored }
    func append(_ event: ProjectActivityEvent) { lock.lock(); stored.append(event); lock.unlock() }
}
