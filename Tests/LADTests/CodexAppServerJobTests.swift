import CoreGraphics
import Darwin
import Foundation
import ImageIO
import XCTest
@testable import LAD

final class CodexAppServerJobTests: XCTestCase {
    func testModelRejectionExplainsHowToRetryAndPreservesProviderDiagnostic() async throws {
        let fixture = try AppServerFixture(onTurn: """
        provider = {'type': 'invalid_request_error', 'code': 'model_not_found',
                    'message': "The 'gpt-6.2-astra' model is not supported when using Codex with a ChatGPT account."}
        error = {'message': json.dumps({'type': 'error', 'status': 400, 'error': provider})}
        note('error', {'error': error, 'willRetry': False})
        note('turn/completed', {'turn': {'id': 'turn-1', 'status': 'failed', 'error': error}})
        """)
        defer { fixture.remove() }
        let capture = AppServerCapture()
        do {
            _ = try await fixture.job(capture: capture).run(input: Data("initial request".utf8))
            XCTFail("The rejected turn must fail")
        } catch {
            XCTAssertEqual(error.localizedDescription,
                "The 'gpt-6.2-astra' model is not supported when using Codex with a ChatGPT account. Choose another model in the chat composer and send your request again.")
        }
        let diagnostic = try XCTUnwrap(capture.events.first { $0.title == "Task error" })
        XCTAssertTrue(diagnostic.output?.contains("model_not_found") == true)
        XCTAssertEqual(try fixture.requests().filter { $0["method"] as? String == "turn/start" }.count, 1)
    }

    func testAFailureReportedAfterTheOutputClosedIsNotLost() async throws {
        let fixture = try AppServerFixture(onTurn: """
        os.dup2(os.open(os.devnull, os.O_WRONLY), 1)
        time.sleep(0.2)
        sys.stderr.write('The disk is full.\\n'); sys.stderr.flush()
        time.sleep(0.1)
        os._exit(3)
        """)
        defer { fixture.remove() }
        do {
            _ = try await fixture.job().run(input: Data("initial request".utf8))
            XCTFail("The task has no response.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("exited with status 3"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("The disk is full."), error.localizedDescription)
        }
    }

    /// The server ends while LAD still writes a request that does not fit into
    /// the input pipe.
    func testWhyTheServerEndedIsReportedForRequestsOfAnySize() async throws {
        for request in ["initial", String(repeating: "initial ", count: 50_000)] {
            let fixture = try AppServerFixture(onThread: """
            os.close(0)
            reply(rpc, {'thread': {'id': 'thread-1'}})
            time.sleep(0.2)
            sys.stderr.write('401 Unauthorized: sign in again\\n'); sys.stderr.flush()
            os._exit(3)
            """)
            defer { fixture.remove() }
            let job = fixture.job(resuming: "thread-1")
            do {
                _ = try await job.run(input: Data(request.utf8))
                XCTFail("The task has no response.")
            } catch let error as CodexError {
                XCTAssertEqual(error.localizedDescription, "The design task exited with status 3.\n\n401 Unauthorized: sign in again\n")
            }
            XCTAssertFalse(job.receivedRequest)
        }
    }

    func testATaskWhoseServerClosedItsInputGoesOnToItsResponse() async throws {
        // One closes it before it read the whole request, the other while LAD
        // answers it. Both keep working.
        let work = """
        note('turn/started', {'turn': {'id': 'turn-1', 'status': 'inProgress', 'items': []}})
        time.sleep(1)
        open(os.path.join(ROOT, 'closed'), 'w').close()
        while not os.path.exists(os.path.join(ROOT, 'go')): time.sleep(0.01)
        finish({'done': True})
        time.sleep(60)
        """
        for fixture in [
            try AppServerFixture(onThread: "os.close(0)\nreply(rpc, {'thread': {'id': 'thread-1'}})\n" + work),
            try AppServerFixture(onTurn: "os.close(0)\nsend({'id': 99, 'method': 'item/fileChange/requestApproval', 'params': {}})\n" + work),
        ] {
            defer { fixture.remove() }
            let capture = AppServerCapture()
            let job = fixture.job(capture: capture)
            defer { job.cancel() }
            let task = Task { try await job.run(input: Data(String(repeating: "Design. ", count: 50_000).utf8)) }
            try await waitUntil { FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("closed").path) }
            XCTAssertFalse(job.canSteer, "Information can no longer reach the task.")
            XCTAssertNotEqual(capture.availability.last, true)
            try Data().write(to: fixture.directory.appendingPathComponent("go"))
            let response = try await task.value
            XCTAssertEqual((try JSONSerialization.jsonObject(with: response) as? [String: Bool])?["done"], true)
        }
    }

    func testUnsupportedProtocolOperationsExplainHowToRepairCodex() async throws {
        for (method, code) in [("initialize", -32601), ("thread/start", -32602), ("turn/start", -32602)] {
            let fixture = try AppServerFixture(onTurn: "finish({'unexpected': True})", rejectMethod: method, rejectionCode: code)
            defer { fixture.remove() }
            do {
                _ = try await fixture.job().run(input: Data("initial request".utf8))
                XCTFail("Unsupported \(method) must fail")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("Update the app or CLI and check its configuration"))
                XCTAssertTrue(error.localizedDescription.contains("Unsupported \(method)"))
            }
            let requests = try fixture.requests()
            XCTAssertEqual(requests.filter { $0["method"] as? String == method }.count, 1,
                           "A rejected operation must not be retried or start another turn")
        }
    }

    func testSteeringUsesOneThreadAndOneTurnWithCapturedExecutionOptions() async throws {
        let fixture = try AppServerFixture(onSteer: """
        reply(rpc, {'turnId': 'turn-1'})
        finish({'supplement': params['input'][0]['text']})
        """)
        defer { fixture.remove() }
        let capture = AppServerCapture()
        let job = fixture.job(capture: capture)
        defer { job.cancel() }
        let task = Task { try await job.run(input: Data("initial request".utf8)) }
        try await waitUntil { job.canSteer }
        let accepted = try await job.steer(text: "Make the wall 3 mm")
        XCTAssertEqual(accepted, "turn-1")
        let response = try await task.value
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: response) as? [String: String])
        XCTAssertEqual(object["supplement"], "Make the wall 3 mm")
        let requests = try fixture.requests()
        let initialization = try XCTUnwrap(requests.first { $0["method"] as? String == "initialize" }?["params"] as? [String: Any])
        XCTAssertEqual(initialization["clientInfo"] as? [String: String], CodexAppServerClient.info())
        XCTAssertEqual(requests.filter { $0["method"] as? String == "thread/start" }.count, 1)
        XCTAssertEqual(requests.filter { $0["method"] as? String == "turn/start" }.count, 1)
        let start = try XCTUnwrap(requests.first { $0["method"] as? String == "turn/start" }?["params"] as? [String: Any])
        XCTAssertEqual(start["model"] as? String, "captured-model")
        XCTAssertEqual(start["effort"] as? String, "ultra")
        XCTAssertNotNil(start["outputSchema"] as? [String: Any])
        XCTAssertEqual(start["approvalPolicy"] as? String, "never")
        let policy = try XCTUnwrap(start["sandboxPolicy"] as? [String: Any])
        XCTAssertEqual(policy["type"] as? String, "workspaceWrite")
        XCTAssertEqual(policy["writableRoots"] as? [String], [fixture.directory.path])
        XCTAssertEqual(policy["excludeSlashTmp"] as? Bool, true)
        XCTAssertEqual(policy["excludeTmpdirEnvVar"] as? Bool, true)
        let steer = try XCTUnwrap(requests.first { $0["method"] as? String == "turn/steer" }?["params"] as? [String: Any])
        XCTAssertEqual(steer["expectedTurnId"] as? String, "turn-1")
        XCTAssertEqual(steer["threadId"] as? String, "thread-1")
        XCTAssertFalse(job.canSteer)
        XCTAssertEqual(capture.availability.first, true)
        XCTAssertEqual(capture.availability.last, false)
    }

    func testAllowedPermissionContinuesTheSameThreadWithNetworkAccess() async throws {
        let fixture = try AppServerFixture(onTurn: """
        if params['sandboxPolicy']['networkAccess']:
            finish({'network': True, 'continuation': params['input'][0]['text']})
        """, onInterrupt: """
        reply(rpc, {})
        note('turn/completed', {'turn': {'id': 'turn-1', 'status': 'interrupted', 'items': []}})
        """)
        defer { fixture.remove() }
        let capture = AppServerCapture()
        let job = fixture.job(capture: capture)
        defer { job.cancel() }
        let task = Task { try await job.run(input: Data("initial request".utf8)) }
        try await waitUntil { job.canSteer }
        job.grantNetworkAccess(for: "Install an optional mesh helper")
        job.grantNetworkAccess(for: "A second allowed operation")
        let data = try await task.value
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["network"] as? Bool, true)
        XCTAssertTrue((object["continuation"] as? String)?.contains("Install an optional mesh helper") == true)
        let requests = try fixture.requests()
        let turns = requests.filter { $0["method"] as? String == "turn/start" }.compactMap { $0["params"] as? [String: Any] }
        XCTAssertEqual(turns.count, 2, "One allowed decision continues the task once")
        XCTAssertEqual((turns[0]["sandboxPolicy"] as? [String: Any])?["networkAccess"] as? Bool, false)
        XCTAssertEqual((turns[1]["sandboxPolicy"] as? [String: Any])?["networkAccess"] as? Bool, true)
        XCTAssertEqual(turns[1]["threadId"] as? String, "thread-1")
        XCTAssertEqual(turns[1]["model"] as? String, "captured-model")
        XCTAssertEqual(turns[1]["effort"] as? String, "ultra")
        XCTAssertNotNil(turns[1]["outputSchema"] as? [String: Any])
        XCTAssertEqual(requests.filter { $0["method"] as? String == "thread/start" }.count, 1)
        XCTAssertEqual(requests.filter { $0["method"] as? String == "turn/interrupt" }.count, 1)
        XCTAssertTrue(capture.events.contains { $0.title == "Network access enabled" })
        XCTAssertFalse(capture.events.contains { $0.title == "Task finished" && $0.status == "canceled" },
                       "Continuing with network access is not a canceled task")
    }

    /// The stand-in applies a thread's configuration as Codex 0.179.0 does.
    func testATaskLoadsNoServerAppOrLiveSearchOfTheUsersOwn() async throws {
        let servers: [String: Any] = ["plain": ["command": "a"], "my.server": ["url": "https://example.com/mcp"],
                                      "with space": ["command": "b"], "quo\"te": ["command": "c", "enabled": true]]
        for resuming in [false, true] {
            let fixture = try AppServerFixture(onTurn: "finish(LOADED)", configuration: ["mcp_servers": servers, "web_search": "live"])
            defer { fixture.remove() }
            let data = try await fixture.job(resuming: resuming ? "thread-1" : nil).run(input: Data("initial request".utf8))
            let loaded = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(loaded["servers"] as? [String: String], ["lad": "/runtime/python"], "resuming: \(resuming)")
            XCTAssertEqual(loaded["features"] as? [String], [], "resuming: \(resuming)")
            XCTAssertEqual(loaded["web_search"] as? String, "cached", "resuming: \(resuming)")
            let methods = try fixture.requests().compactMap { $0["method"] as? String }
            XCTAssertEqual(methods, ["initialize", "initialized", "config/read", resuming ? "thread/resume" : "thread/start", "turn/start"])
            let read = try XCTUnwrap(fixture.requests().first { $0["method"] as? String == "config/read" }?["params"] as? [String: Any])
            XCTAssertEqual(read["cwd"] as? String, fixture.directory.path)
        }
    }

    func testAServerOfTheUsersThatSharesLADsNameIsNotMixedIntoIt() async throws {
        let fixture = try AppServerFixture(onTurn: """
        for server in ('lad_design', 'lad'):
            note('item/completed', {'item': {'id': server, 'type': 'mcpToolCall', 'server': server, 'tool': 'lad_build', 'status': 'completed'}})
        finish(LOADED)
        """, configuration: ["mcp_servers": ["lad": ["url": "http://127.0.0.1:1/mcp"]], "web_search": "disabled"])
        defer { fixture.remove() }
        let capture = AppServerCapture()
        let data = try await fixture.job(capture: capture).run(input: Data("initial request".utf8))
        let loaded = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(loaded["servers"] as? [String: String], ["lad_design": "/runtime/python"])
        XCTAssertEqual(loaded["web_search"] as? String, "disabled", "A user who turned web search off keeps it off.")
        XCTAssertEqual(capture.events.filter { $0.category == "tool" }.map(\.title), ["lad · lad_build"],
                       "LAD already records the calls to its own tools.")
    }

    func testATaskDoesNotStartWhenItsConfigurationCannotBeRead() async throws {
        let fixture = try AppServerFixture(rejectMethod: "config/read", rejectionCode: -32603)
        defer { fixture.remove() }
        do {
            _ = try await fixture.job().run(input: Data("initial request".utf8))
            XCTFail("The user's servers are unknown.")
        } catch { XCTAssertEqual(error.localizedDescription, "Unsupported config/read") }
        XCTAssertFalse(try fixture.requests().contains { $0["method"] as? String == "thread/start" })
    }

    func testCompletionBeforeSteeringAcknowledgementStillAcceptsTheSameTurn() async throws {
        let fixture = try AppServerFixture(onSteer: """
        finish({'complete': True})
        time.sleep(0.08)
        reply(rpc, {'turnId': 'turn-1'})
        """)
        defer { fixture.remove() }
        let job = fixture.job()
        defer { job.cancel() }
        let task = Task { try await job.run(input: Data("initial".utf8)) }
        try await waitUntil { job.canSteer }
        let accepted = try await job.steer(text: "extra information")
        XCTAssertEqual(accepted, "turn-1")
        let response = try await task.value
        XCTAssertFalse(response.isEmpty)
        do {
            _ = try await job.steer(text: "too late")
            XCTFail("Completed turns cannot receive a new message")
        } catch let error as CodexSteeringError {
            guard case .unavailable = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(try fixture.requests().filter { $0["method"] as? String == "turn/start" }.count, 1)
    }

    /// Codex takes in information accepted between its final message and the
    /// end of the turn by continuing the turn, with a second final message.
    func testAFinalMessageCompletedBeforeAddedInformationIsKept() async throws {
        let ends = [
            "answer('final-2', 'second'); note('turn/completed', {'turn': {'id': 'turn-1', 'status': 'completed', 'items': [message('final-1', 'first'), message('final-2', 'second')]}})",
            "note('turn/completed', {'turn': {'id': 'turn-1', 'status': 'completed', 'items': [message('final-1', 'first')]}})",
            "note('turn/completed', {'turn': {'id': 'turn-1', 'status': 'failed', 'items': [], 'error': {'message': 'Usage limit reached.'}}})",
            "note('turn/completed', {'turn': {'id': 'turn-1', 'status': 'interrupted', 'items': []}})",
            "sys.exit(3)",
        ]
        for (index, end) in ends.enumerated() {
            let fixture = try AppServerFixture(onTurn: """
            user('item-1', None)
            """, onSteer: """
            reply(rpc, {'turnId': 'turn-1'})
            user(rpc['id'], params['clientUserMessageId'])
            if params['input'][0]['text'] == 'early':
                answer('final-1', 'first')
            else:
                \(end)
            """)
            defer { fixture.remove() }
            let capture = AppServerCapture()
            let job = fixture.job(capture: capture)
            defer { job.cancel() }
            let task = Task { try await job.run(input: Data("initial".utf8)) }
            try await waitUntil { job.canSteer }
            _ = try await job.steer(text: "early")
            XCTAssertEqual(job.earlierResponses, [], "Information taken in before the final message is part of its response.")
            _ = try await job.steer(text: "late")
            do {
                let last = try await task.value
                XCTAssertEqual(index, 0, "Only the first case answers the late information: \(end)")
                XCTAssertEqual(String(decoding: last, as: UTF8.self), #"{"message": "second"}"#)
            } catch {
                XCTAssertGreaterThan(index, 0, "\(error)")
                XCTAssertTrue(error is CodexError, "\(error)")
            }
            XCTAssertEqual(job.earlierResponses, [AgentTaskResponse(data: Data(#"{"message": "first"}"#.utf8), additions: 1)], end)
            XCTAssertEqual(capture.earlierResponses, 1)
        }
    }

    func testExplicitRejectionDiffersFromLostAcknowledgement() async throws {
        for losesAcknowledgement in [false, true] {
            let fixture = try AppServerFixture(onSteer: losesAcknowledgement ? """
            finish({'complete': True})
            sys.exit(0)
            """ : """
            send({'id': rpc['id'], 'error': {'code': -32600, 'message': 'Turn has already ended'}})
            finish({'complete': True})
            """)
            defer { fixture.remove() }
            let job = fixture.job()
            defer { job.cancel() }
            let task = Task { try await job.run(input: Data("initial".utf8)) }
            try await waitUntil { job.canSteer }
            do {
                _ = try await job.steer(text: "extra")
                XCTFail("Missing/rejected acknowledgement must fail")
            } catch let error as CodexSteeringError {
                switch error {
                case .uncertain: XCTAssertTrue(losesAcknowledgement, "The task refused it.")
                case .rejected: XCTAssertFalse(losesAcknowledgement, "The task may have taken it.")
                case .unavailable: XCTFail("The task could still take it.")
                }
            }
            let response = try await task.value
            XCTAssertFalse(response.isEmpty)
        }
    }

    func testRootCommentaryAndPublicActivityStreamWithoutPrivateReasoningOrFinalJSON() async throws {
        let fixture = try AppServerFixture(onTurn: """
        note('item/started', {'item': {'id': 'message', 'type': 'agentMessage', 'phase': 'commentary', 'text': ''}})
        note('item/agentMessage/delta', {'itemId': 'message', 'delta': 'I will check the wall.'})
        note('item/completed', {'item': {'id': 'private', 'type': 'reasoning', 'text': 'PRIVATE_REASONING'}})
        note('item/completed', {'item': {'id': 'private-message', 'type': 'agentMessage', 'phase': 'analysis', 'text': 'PRIVATE_ANALYSIS'}})
        note('item/agentMessage/delta', {'itemId': 'unknown-phase', 'delta': 'SOURCE_FRAGMENT'})
        note('item/completed', {'item': {'id': 'unknown-phase', 'type': 'agentMessage', 'phase': 'final_answer', 'text': '{"opaque":true}'}})
        note('item/started', {'item': {'id': 'command', 'type': 'commandExecution', 'command': 'python check.py', 'status': 'inProgress'}})
        note('item/commandExecution/outputDelta', {'itemId': 'command', 'delta': 'dimensions checked'})
        note('item/completed', {'item': {'id': 'command', 'type': 'commandExecution', 'command': 'python check.py', 'status': 'completed', 'exitCode': 0, 'durationMs': 20}})
        note('item/completed', {'item': {'id': 'native', 'type': 'mcpToolCall', 'server': 'lad', 'tool': 'lad_build', 'arguments': {}, 'result': {'content': []}, 'status': 'completed'}})
        note('item/completed', {'item': {'id': 'external', 'type': 'mcpToolCall', 'server': 'other', 'tool': 'image', 'arguments': {}, 'result': {'content': [{'type': 'image', 'mimeType': 'image/png', 'data': 'BASE64_SENTINEL'}]}, 'status': 'completed'}})
        finish({'final': True})
        """)
        defer { fixture.remove() }
        let capture = AppServerCapture()
        let job = fixture.job(capture: capture)
        _ = try await job.run(input: Data("initial".utf8))
        XCTAssertEqual(capture.messages.map(\.text), ["I will check the wall."])
        let events = capture.events
        let completed = try XCTUnwrap(events.last { $0.category == "command" && $0.status == "completed" })
        XCTAssertEqual(completed.output, "dimensions checked")
        XCTAssertEqual(completed.durationSeconds, 0.02)
        XCTAssertFalse(events.contains { $0.title.contains("lad_build") })
        let serialized = String(decoding: try JSONEncoder().encode(events), as: UTF8.self)
        for forbidden in ["PRIVATE_REASONING", "PRIVATE_ANALYSIS", "BASE64_SENTINEL", "SOURCE_FRAGMENT", "opaque", "\"final\""] {
            XCTAssertFalse(serialized.contains(forbidden), "Must omit \(forbidden) from execution records")
        }
        XCTAssertTrue(serialized.contains("encodedByteCount"))
    }

    /// A message with code shows as Codex wrote it, also while it streams in,
    /// where it only grows. The final answer shows neither whole nor in part.
    func testAMessageWithCodeStreamsInWholeAndAFinalAnswerNeverShows() async throws {
        let code = "The bore was wrong. I now use:\n\n```python\nimport cadquery as cq\nresult = cq.Workplane('XY').box(4, 4, 4)\n```\n\nNext I check the holes."
        let long = "I use:\n\n```\n" + (0..<4_000).map { "hole_\($0) = 1" }.joined(separator: "\n") + "\n```\n\nThat is all."
        let fixture = try AppServerFixture(onTurn: """
        texts = json.loads(r'''\(String(decoding: try JSONEncoder().encode([code, long]), as: UTF8.self))''')
        def stream(identity, text, size, phase='commentary'):
            item = {'id': identity, 'type': 'agentMessage', 'phase': phase}
            note('item/started', {'item': dict(item, text='')})
            for start in range(0, len(text), size): note('item/agentMessage/delta', {'itemId': identity, 'delta': text[start:start + size]})
            note('item/completed', {'item': dict(item, text=text)})
        stream('code', texts[0], 3)
        stream('long', texts[1], 80)
        note('item/completed', {'item': {'id': 'no-phase', 'type': 'agentMessage', 'phase': None, 'text': '~~~\\nwall = 2.4\\n~~~'}})
        response = {'status': 'message', 'message': 'ANSWER', 'model': None}
        for number, text in enumerate([json.dumps(response), '```json\\n' + json.dumps(response, indent=2) + '\\n```']):
            stream(f'streamed-answer-{number}', text, 5)
            stream(f'unknown-answer-{number}', text, 5, None)
        finish({'final': True})
        """)
        defer { fixture.remove() }
        let capture = AppServerCapture()
        _ = try await fixture.job(capture: capture).run(input: Data("initial".utf8))
        let shown = Dictionary(grouping: capture.messages, by: \.id).mapValues { $0.map(\.text) }
        XCTAssertEqual(Set(shown.keys), ["code", "long", "no-phase"])
        XCTAssertEqual(shown["code"]?.last, code)
        XCTAssertEqual(shown["long"]?.last, long)
        XCTAssertEqual(shown["no-phase"], ["~~~\nwall = 2.4\n~~~"])
        for (id, texts) in shown {
            XCTAssertTrue(zip(texts, texts.dropFirst()).allSatisfy { $1.hasPrefix($0) }, "“\(id)” only grows.")
        }
        XCTAssertGreaterThan(try XCTUnwrap(shown["code"]?.count), 20, "A short message shows each part as it arrives.")
        let updates = try XCTUnwrap(shown["long"]?.count)
        XCTAssertLessThan(updates, 400, "A long message, laid out again for each update, takes fewer than its 850 parts.")
    }

    /// The states of a task's plan, oldest first, for what Codex sends after its first step is done.
    private func planStates(_ rest: String) async throws -> [String] {
        let fixture = try AppServerFixture(onTurn: """
        def plan(states, **values):
            note('turn/plan/updated', dict({'plan': [{'step': str(i), 'status': state} for i, state in enumerate(states)]}, **values))
        plan(['completed', 'inProgress'])
        \(rest)
        """)
        defer { fixture.remove() }
        let capture = AppServerCapture()
        _ = try? await fixture.job(capture: capture).run(input: Data("initial".utf8))
        let plans = capture.events.filter { $0.category == "plan" }
        XCTAssertEqual(Set(plans.map(\.title)), ["Task plan"])
        XCTAssertTrue(plans.allSatisfy { $0.output?.contains("\"step\"") == true })
        return plans.map { "\($0.id.split(separator: ":").last!) \($0.status)" }
    }

    func testAPlanEndsAsItsStepsOrItsTurnDo() async throws {
        let done = try await planStates("""
        plan(['completed', 'completed'])
        finish({'final': True})
        """)
        XCTAssertEqual(done, ["turn-1 running", "turn-1 completed"])
        // Agents often leave the last step of a finished task open.
        let open = try await planStates("finish({'final': True})")
        XCTAssertEqual(open, ["turn-1 running", "turn-1 completed"])
        let reopened = try await planStates("""
        plan(['completed', 'completed'])
        plan(['completed', 'completed', 'pending'])
        finish({'final': True})
        """)
        XCTAssertEqual(reopened, ["turn-1 running", "turn-1 completed", "turn-1 running", "turn-1 completed"])
        let failed = try await planStates("note('turn/completed', {'turn': {'id': 'turn-1', 'status': 'failed', 'items': [], 'error': {'message': 'No.'}}})")
        XCTAssertEqual(failed, ["turn-1 running", "turn-1 interrupted"])
        let exited = try await planStates("sys.exit(3)")
        XCTAssertEqual(exited, ["turn-1 running", "turn-1 interrupted"])
        let doneThenFailed = try await planStates("""
        plan(['completed', 'completed'])
        sys.exit(3)
        """)
        XCTAssertEqual(doneThenFailed, ["turn-1 running", "turn-1 completed"])
    }

    /// Another agent's plan ends with that agent's own turn.
    func testAPlanOfAnotherAgentEndsWithItsOwnTurn() async throws {
        let states = try await planStates("""
        for name in ['a', 'b', 'c']: plan(['inProgress'], threadId=name, turnId='turn-' + name)
        note('turn/completed', {'threadId': 'a', 'turn': {'id': 'turn-a', 'status': 'completed', 'items': []}})
        note('turn/completed', {'threadId': 'b', 'turn': {'id': 'turn-b', 'status': 'failed', 'items': []}})
        finish({'final': True})
        """)
        XCTAssertEqual(states, ["turn-1 running", "turn-a running", "turn-b running", "turn-c running", "turn-a completed", "turn-b interrupted",
                                "turn-1 completed", "turn-c interrupted"])
    }

    /// Codex states how a call to another agent ended in the call itself.
    func testCallsToOtherAgentsEndAsTheySay() async throws {
        let fixture = try AppServerFixture(onTurn: """
        def agent(identity, status, completed=True, **values):
            note('item/completed' if completed else 'item/started', {'item': dict({'id': identity, 'type': 'collabAgentToolCall', 'tool': 'wait', 'status': status,
                'senderThreadId': 'thread-1', 'receiverThreadIds': ['a'], 'agentsStates': {}}, **values)})
        for status in ['completed', 'failed', 'interrupted']:
            agent(status, 'inProgress', completed=False)
            agent(status, status)
        agent('unended', 'inProgress', completed=False)
        def activity(kind): note('item/completed', {'item': {'id': 'activity-' + kind, 'type': 'subAgentActivity', 'kind': kind, 'agentPath': 'a', 'agentThreadId': 'a'}})
        for kind in ['started', 'interacted', 'interrupted', 'completed']: activity(kind)
        for status, success in [('completed', True), ('failed', False)]:
            note('item/completed', {'item': {'id': 'dynamic-' + status, 'type': 'dynamicToolCall', 'tool': 'look', 'arguments': {}, 'status': status, 'success': success}})
        note('item/completed', {'item': {'id': 'declined', 'type': 'commandExecution', 'command': 'make', 'status': 'declined', 'exitCode': None}})
        finish({'final': True})
        """)
        defer { fixture.remove() }
        let capture = AppServerCapture()
        _ = try await fixture.job(capture: capture).run(input: Data("initial".utf8))
        let states = Dictionary(grouping: capture.events.filter { $0.category != "lifecycle" }) { String($0.id.split(separator: ":").last!) }
            .mapValues { $0.map(\.status) }
        XCTAssertEqual(states, [
            "completed": ["running", "completed"], "failed": ["running", "failed"], "interrupted": ["running", "interrupted"], "unended": ["running"],
            "activity-started": ["completed"], "activity-interacted": ["completed"], "activity-interrupted": ["interrupted"], "activity-completed": ["completed"],
            "dynamic-completed": ["completed"], "dynamic-failed": ["failed"], "declined": ["failed"]
        ])
    }

    func testCompletedImageViewsRetainExactWorkspaceImagesAfterTaskCleanup() async throws {
        let fixture = try AppServerFixture(onTurn: """
        note('item/started', {'item': {'id': 'png', 'type': 'imageView', 'path': os.path.join(ROOT, 'images', 'render.png')}})
        note('item/completed', {'item': {'id': 'png', 'type': 'imageView', 'path': os.path.join(ROOT, 'images', 'render.png')}})
        note('item/completed', {'threadId': 'child-thread', 'item': {'id': 'jpeg', 'type': 'imageView', 'path': 'images/reference.jpg'}})
        finish({'imagesViewed': True})
        """)
        defer { fixture.remove() }
        let imageDirectory = fixture.directory.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createDirectory(at: imageDirectory, withIntermediateDirectories: false)
        let png = try imageData(type: "public.png")
        let jpeg = try imageData(type: "public.jpeg")
        let pngURL = imageDirectory.appendingPathComponent("render.png")
        try png.write(to: pngURL)
        try jpeg.write(to: imageDirectory.appendingPathComponent("reference.jpg"))
        let capture = AppServerCapture()
        let result = try await fixture.job(capture: capture).run(input: Data("Inspect these images".utf8))
        XCTAssertEqual((try JSONSerialization.jsonObject(with: result) as? [String: Bool])?["imagesViewed"], true)
        fixture.remove()

        let events = capture.events.filter { $0.title == "imageView" }
        XCTAssertEqual(events.count, 3)
        XCTAssertNil(events.first?.imageData, "Started events retain metadata only.")
        let completedPNG = try XCTUnwrap(events.first { $0.id == "server:thread-1:png" && $0.status == "completed" })
        let completedJPEG = try XCTUnwrap(events.first { $0.id == "server:child-thread:jpeg" })
        XCTAssertEqual(completedPNG.imageData, png)
        XCTAssertEqual(completedJPEG.imageData, jpeg, "Image viewing preserves the original encoding and bytes.")
        let output = try XCTUnwrap(completedPNG.output)
        let metadata = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: String])
        XCTAssertEqual(metadata, ["id": "png", "type": "imageView", "path": pngURL.path])
        let archived = try JSONEncoder().encode(events)
        XCTAssertTrue(try JSONDecoder().decode([ProjectActivityEvent].self, from: archived).allSatisfy { $0.imageData == nil })
    }

    func testUnsafeOrUnavailableImageViewsKeepMetadataWithoutFailingTheTask() async throws {
        let fixture = try AppServerFixture(onTurn: """
        paths = {
            'missing': 'missing.png',
            'empty': '',
            'no-path': None,
            'directory': 'images',
            'oversized': 'oversized.png',
            'traversal': '../' + os.path.basename(ROOT) + '-outside/reference.png',
            'outside': ROOT + '-outside/reference.png',
            'symlink': 'linked.png',
            'parent-symlink': 'linked-directory/reference.png',
            'hardlink': 'hardlinked.png',
            'pipe': 'pipe.png',
        }
        for id, path in paths.items():
            note('item/completed', {'item': {'id': id, 'type': 'imageView', 'path': path}})
        finish({'imagesUnavailable': True})
        """)
        defer { fixture.remove() }
        let manager = FileManager.default
        let outside = URL(fileURLWithPath: fixture.directory.path + "-outside", isDirectory: true)
        try manager.createDirectory(at: outside, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: outside) }
        let reference = outside.appendingPathComponent("reference.png")
        try imageData(type: "public.png").write(to: reference)
        try manager.createDirectory(at: fixture.directory.appendingPathComponent("images"), withIntermediateDirectories: false)
        try manager.createSymbolicLink(at: fixture.directory.appendingPathComponent("linked.png"), withDestinationURL: reference)
        try manager.createSymbolicLink(at: fixture.directory.appendingPathComponent("linked-directory"), withDestinationURL: outside)
        try manager.linkItem(at: reference, to: fixture.directory.appendingPathComponent("hardlinked.png"))
        let oversized = fixture.directory.appendingPathComponent("oversized.png")
        XCTAssertTrue(manager.createFile(atPath: oversized.path, contents: nil))
        let file = try FileHandle(forWritingTo: oversized)
        try file.truncate(atOffset: 32 * 1024 * 1024 + 1)
        try file.close()
        XCTAssertEqual(Darwin.mkfifo(fixture.directory.appendingPathComponent("pipe.png").path, 0o600), 0)
        let capture = AppServerCapture()
        let result = try await fixture.job(capture: capture).run(input: Data("Inspect these images".utf8))
        XCTAssertEqual((try JSONSerialization.jsonObject(with: result) as? [String: Bool])?["imagesUnavailable"], true)
        let events = capture.events.filter { $0.title == "imageView" }
        XCTAssertEqual(events.count, 11)
        XCTAssertTrue(events.allSatisfy { $0.status == "completed" && $0.imageData == nil && $0.output != nil })
    }

    func testFragmentedOversizedFrameIsScannedOnceAndValidFramesAfterItSurvive() async throws {
        let fixture = try AppServerFixture(onTurn: """
        chunk = 'x' * 16384
        for _ in range(1960):
            sys.stdout.write(chunk)
        sys.stdout.write('\\n')
        sys.stdout.flush()
        note('item/completed', {'item': {'id': 'after-large-frame', 'type': 'agentMessage', 'phase': 'commentary', 'text': 'The connection recovered.'}})
        finish({'complete': True})
        """)
        defer { fixture.remove() }
        let capture = AppServerCapture()
        let started = Date()
        let response = try await fixture.job(capture: capture).run(input: Data("initial".utf8))
        XCTAssertFalse(response.isEmpty)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5,
            "Incremental framing must remain linear for an unterminated 32 MB event")
        XCTAssertEqual(capture.events.filter { $0.title == "Oversized task event" }.count, 1)
        XCTAssertEqual(capture.messages.map(\.text), ["The connection recovered."])
    }

    func testExitedServerFinalFramesAreDrainedBeforeReportingConnectionFailure() async throws {
        let fixture = try AppServerFixture(onTurn: "finish({'quick': True})\nsys.exit(0)")
        defer { fixture.remove() }
        let response = try await fixture.job().run(input: Data("initial".utf8))
        XCTAssertEqual((try JSONSerialization.jsonObject(with: response) as? [String: Bool])?["quick"], true)
    }

    func testStopInterruptsAndKillsUnresponsiveServerWithoutWaitingForDescendantPipes() async throws {
        let fixture = try AppServerFixture(onTurn: """
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        child = subprocess.Popen(['/bin/sleep', '15'])
        with open(os.path.join(ROOT, 'child.pid'), 'w') as file: file.write(str(child.pid))
        """, onInterrupt: "pass")
        defer {
            if let text = try? String(contentsOf: fixture.directory.appendingPathComponent("child.pid")), let pid = Int32(text) { kill(pid, SIGKILL) }
            fixture.remove()
        }
        let job = fixture.job()
        let task = Task { try await job.run(input: Data("initial".utf8)) }
        try await waitUntil { job.canSteer && FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("child.pid").path) }
        let start = Date()
        job.cancel()
        do { _ = try await task.value; XCTFail("Stop must cancel the current turn") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        XCTAssertFalse(job.canSteer)
        XCTAssertTrue(try fixture.requests().contains { $0["method"] as? String == "turn/interrupt" })
    }

    @MainActor
    func testServiceSteeringStagesPortableSourceReferencesWithoutInliningTheirContents() async throws {
        let response: [String: Any] = ["status": "message", "message": "Noted the reference.", "model": NSNull()]
        let responseText = String(decoding: try JSONSerialization.data(withJSONObject: response), as: UTF8.self)
        let encodedLiteral = String(decoding: try JSONSerialization.data(withJSONObject: responseText, options: .fragmentsAllowed), as: UTF8.self)
        let fixture = try AppServerFixture(onSteer: """
        text = params['input'][0]['text']
        with open(os.path.join(ROOT, 'steer-input.txt'), 'w') as file: file.write(text)
        marker = 'ATTACHED SOURCE FILE REFERENCES (JSON):\\n'
        references = json.loads(text.split(marker)[1].split('\\n')[0])
        check = []
        for reference in references:
            with open(reference['readPath']) as file: content = file.read()
            check.append({'path': reference['path'], 'readPath': reference['readPath'], 'matches': content.startswith('SOURCE_STEERING_SENTINEL')})
        with open(os.path.join(ROOT, 'staged-check.json'), 'w') as file: json.dump(check, file)
        reply(rpc, {'turnId': 'turn-1'})
        finish(json.loads(\(encodedLiteral)))
        """)
        defer { fixture.remove() }
        let service = CodexService()
        defer { service.cancel() }
        let task = Task {
            try await service.generate(prompt: "Create a bracket", current: nil, history: [],
                executable: fixture.executable.path, model: "captured-model", onProgress: { _ in })
        }
        let deadline = Date().addingTimeInterval(3)
        while !service.canSteer {
            guard Date() < deadline else { throw NSError(domain: "AppServerTest", code: 2) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let source = SourceAttachment(name: "portable.py", path: "/missing/original/portable.py",
            content: "SOURCE_STEERING_SENTINEL" + String(repeating: "x", count: 100_000), sha256: "not-trusted")
        let accepted = try await service.steer(prompt: "Use this reference", attachments: [source])
        XCTAssertEqual(accepted, "turn-1")
        let model = try await task.value
        XCTAssertEqual(model, .response("Noted the reference."))
        let input = try String(contentsOf: fixture.directory.appendingPathComponent("steer-input.txt"), encoding: .utf8)
        XCTAssertTrue(input.contains("Use this reference"))
        XCTAssertTrue(input.contains(source.path))
        XCTAssertTrue(input.contains("readPath"))
        XCTAssertFalse(input.contains("SOURCE_STEERING_SENTINEL"))
        XCTAssertLessThan(input.utf8.count, 3_000)
        let check = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: fixture.directory.appendingPathComponent("staged-check.json"))) as? [[String: Any]])
        XCTAssertEqual(check.first?["matches"] as? Bool, true)
        XCTAssertNotEqual(check.first?["readPath"] as? String, source.path)
    }

    private func imageData(type: String) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.8, green: 0.6, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, type as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !condition() {
            if Date() > deadline { throw NSError(domain: "AppServerTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "App-server did not become ready"]) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

private final class AppServerCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var storedMessages: [CodexProgressMessage] = []
    private var storedEvents: [ProjectActivityEvent] = []
    private var storedAvailability: [Bool] = []
    private var storedEarlierResponses = 0
    var messages: [CodexProgressMessage] { lock.lock(); defer { lock.unlock() }; return storedMessages }
    var events: [ProjectActivityEvent] { lock.lock(); defer { lock.unlock() }; return storedEvents }
    var availability: [Bool] { lock.lock(); defer { lock.unlock() }; return storedAvailability }
    var earlierResponses: Int { lock.lock(); defer { lock.unlock() }; return storedEarlierResponses }
    func countEarlierResponse() { lock.lock(); storedEarlierResponses += 1; lock.unlock() }
    func append(_ message: CodexProgressMessage) { lock.lock(); storedMessages.append(message); lock.unlock() }
    func append(_ event: ProjectActivityEvent) { lock.lock(); storedEvents.append(event); lock.unlock() }
    func setAvailability(_ value: Bool) { lock.lock(); storedAvailability.append(value); lock.unlock() }
}

/// Deliberately uses actual app-server frames, independent of the old exec-event
/// compatibility fixture used by higher-level request/context tests.
struct AppServerFixture {
    let directory: URL
    let executable: URL
    /// `onThread` runs before the thread's identifier is sent, which LAD
    /// answers with the request.
    init(onThread: String = "pass", onTurn: String = "pass", onSteer: String = "reply(rpc, {'turnId': 'turn-1'})", onInterrupt: String = "reply(rpc, {})",
         rejectMethod: String = "", rejectionCode: Int = -32601, configuration: [String: Any] = [:]) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-AppServer-Test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        executable = directory.appendingPathComponent("codex")
        let methodEncoder = JSONEncoder()
        methodEncoder.outputFormatting = .withoutEscapingSlashes
        try JSONSerialization.data(withJSONObject: configuration).write(to: directory.appendingPathComponent("configuration.json"))
        let rejectedMethod = String(decoding: try methodEncoder.encode(rejectMethod), as: UTF8.self)
        func indent(_ code: String) -> String { code.split(separator: "\n", omittingEmptySubsequences: false).map { "    " + $0 }.joined(separator: "\n") }
        let script = """
        #!/usr/bin/python3
        import fcntl, json, os, pathlib, signal, subprocess, sys, time, uuid
        ROOT = os.path.dirname(os.path.abspath(__file__))
        def send(frame):
            print(json.dumps(frame), flush=True)
        def reply(rpc, result):
            send({'id': rpc['id'], 'result': result})
        def note(method, values):
            send({'method': method, 'params': dict({'threadId': 'thread-1', 'turnId': 'turn-1'}, **values)})
        def message(identity, text):
            return {'id': identity, 'type': 'agentMessage', 'phase': 'final_answer', 'text': json.dumps({'message': text})}
        def answer(identity, text): note('item/completed', {'item': message(identity, text)})
        def user(identity, client):
            item = {'id': str(identity), 'type': 'userMessage', 'clientId': client, 'content': []}
            note('item/started', {'item': item}); note('item/completed', {'item': item})
        def finish(result):
            note('item/completed', {'item': {'id': 'final', 'type': 'agentMessage', 'phase': 'final_answer', 'text': json.dumps(result)}})
            note('turn/completed', {'turn': {'id': 'turn-1', 'status': 'completed', 'items': []}})
        def log(value):
            with open(os.path.join(ROOT, 'notes.jsonl'), 'a') as file: file.write(json.dumps(value) + '\\n')
        def call_tool(name, arguments):
            # As LAD's MCP server asks, which Codex starts.
            identity = str(uuid.uuid4())
            pending = pathlib.Path('.lad-tools/requests') / (identity + '.pending')
            pending.write_text(json.dumps({'id': identity, 'name': name, 'arguments': arguments}))
            waiting = open(pending); fcntl.flock(waiting, fcntl.LOCK_EX)
            pending.rename(pending.with_suffix('.json'))
            response = pathlib.Path('.lad-tools/responses') / (identity + '.json')
            while not response.exists(): time.sleep(0.01)
            return json.loads(json.loads(response.read_text())['content'][0]['text'])
        def request_permission(operation):
            return call_tool('lad_request_permission', {'operation': operation, 'reason': 'The task needs it.'})
        with open(os.path.join(ROOT, 'configuration.json')) as file: USER = json.load(file)
        FEATURES = ['apps', 'plugins', 'browser_use', 'browser_use_external', 'computer_use', 'in_app_browser',
                    'skill_mcp_dependency_install']
        LOADED = {}
        def load(rpc):
            # Codex reads a dotted key as a path, so it cannot name every server.
            given = rpc['params'].get('config', {})
            if any('.' in key for key in given):
                send({'id': rpc['id'], 'error': {'code': -32600, 'message': 'failed to load configuration: invalid transport'}})
                return
            servers = {name: dict(value) for name, value in USER.get('mcp_servers', {}).items()}
            for name, value in given.get('mcp_servers', {}).items(): servers.setdefault(name, {}).update(value)
            for value in servers.values():
                if ('url' in value) == ('command' in value):
                    send({'id': rpc['id'], 'error': {'code': -32600, 'message': 'failed to load configuration: url is not supported for stdio'}})
                    return
            LOADED['servers'] = {name: value.get('command', '') for name, value in servers.items() if value.get('enabled', True)}
            LOADED['features'] = [name for name in FEATURES if given.get('features', {}).get(name, True)]
            LOADED['web_search'] = given.get('web_search', USER.get('web_search', 'cached'))
            on_thread()
            reply(rpc, {'thread': {'id': 'thread-1'}})
        def on_thread():
        \(indent(onThread))
        def on_turn(params, rpc):
        \(indent(onTurn))
        def on_steer(params, rpc):
        \(indent(onSteer))
        def on_interrupt(params, rpc):
        \(indent(onInterrupt))
        for line in sys.stdin:
            rpc = json.loads(line)
            with open(os.path.join(ROOT, 'requests.jsonl'), 'a') as file:
                file.write(json.dumps(rpc) + '\\n')
            method, params = rpc.get('method'), rpc.get('params', {})
            if method == \(rejectedMethod):
                send({'id': rpc['id'], 'error': {'code': \(rejectionCode), 'message': 'Unsupported ' + method}})
                continue
            if method == 'initialize': reply(rpc, {})
            elif method == 'config/read': reply(rpc, {'config': USER})
            elif method in ('thread/start', 'thread/resume'): load(rpc)
            elif method == 'turn/start':
                reply(rpc, {'turn': {'id': 'turn-1', 'status': 'inProgress', 'items': []}})
                on_turn(params, rpc)
            elif method == 'turn/steer': on_steer(params, rpc)
            elif method == 'turn/interrupt': on_interrupt(params, rpc)
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
    func requests() throws -> [[String: Any]] {
        try String(contentsOf: directory.appendingPathComponent("requests.jsonl"), encoding: .utf8)
            .split(separator: "\n").map { try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
    }
    /// What the stand-in noted with `log`, over all of its processes.
    func notes() throws -> [String] {
        let url = directory.appendingPathComponent("notes.jsonl")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map {
            try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0.utf8), options: .fragmentsAllowed) as? String)
        }
    }
}

private extension AppServerFixture {
    func job(capture: AppServerCapture = AppServerCapture(), resuming threadID: String? = nil) -> CodexAppServerJob {
        CodexAppServerJob(executable: executable, arguments: ["app-server", "--listen", "stdio://"], directory: directory,
            model: "captured-model", effort: "ultra", schema: Data("{\"type\":\"object\"}".utf8),
            server: ["command": "/runtime/python", "enabled": true], resumeThreadID: threadID,
            onProgress: { _ in }, onMessage: { capture.append($0) }, onActivity: { capture.append($0) },
            onSteeringAvailability: { capture.setAvailability($0) }, onEarlierResponse: { capture.countEarlierResponse() },
            environment: [:])
    }
}
