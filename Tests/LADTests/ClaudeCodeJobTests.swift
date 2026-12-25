import Foundation
import XCTest
@testable import LAD

final class ClaudeCodeJobTests: XCTestCase {
    func testStructuredResponseCommentaryAndPublicActivity() async throws {
        let fixture = try ClaudeFixture(scenario: """
        init()
        text('I will model the bracket and check its holes.')
        tool('t1', 'Bash', {'command': 'python3 build.py'})
        tool_result('t1', 'built')
        tool('t2', 'mcp__lad__lad_build', {'programPath': 'design.py'})
        tool_result('t2', 'ok')
        tool('t3', 'Read', {'file_path': 'context/image.png'})
        tool_result('t3', [{'type': 'image', 'source': {'type': 'base64', 'media_type': 'image/png', 'data': 'AAAA'}}])
        text('The bracket is ready.')
        tool('t4', 'StructuredOutput', {'status': 'message', 'message': 'done', 'model': None, 'assetIDs': []})
        tool_result('t4', 'Structured output provided successfully')
        result({'status': 'message', 'message': 'done', 'model': None, 'assetIDs': []})
        """)
        defer { fixture.remove() }
        let capture = ClaudeCapture()
        let data = try await fixture.job(capture: capture).run(input: Data("Make a bracket".utf8))
        let response = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(response["status"] as? String, "message")
        XCTAssertEqual(response["message"] as? String, "done")
        XCTAssertEqual(capture.messages.map(\.text), ["I will model the bracket and check its holes."],
                       "Prose immediately before the structured response must not duplicate the final answer")
        let events = Dictionary(capture.events.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        XCTAssertEqual(events["claude:t1"]?.category, "command")
        XCTAssertEqual(events["claude:t1"]?.status, "completed")
        XCTAssertEqual(events["claude:t1"]?.output, "built")
        XCTAssertNil(events["claude:t2"], "Native LAD tool calls are recorded by the LAD bridge")
        XCTAssertNil(events["claude:t4"], "The final structured response is not activity")
        XCTAssertEqual(events["claude:t3"]?.output, "Derived media attachment (not stored)")
        XCTAssertFalse(capture.events.contains { ($0.output ?? "").contains("AAAA") })
        XCTAssertTrue(capture.events.contains { $0.title == "Session started" })
        let initial = try XCTUnwrap(fixture.requests().first)
        XCTAssertEqual(initial["type"] as? String, "user")
        XCTAssertNotNil(UUID(uuidString: initial["uuid"] as? String ?? ""))
        let message = try XCTUnwrap(initial["message"] as? [String: Any])
        XCTAssertEqual((message["content"] as? [[String: Any]])?.first?["text"] as? String, "Make a bracket")
        XCTAssertEqual(capture.availability.first, true)
        XCTAssertEqual(capture.availability.last, false)
    }

    /// A message with code shows as Claude wrote it. A final answer written
    /// as text does not show, whether or not it is delivered again.
    func testEveryMessageShowsWholeWithItsCodeAndAFinalAnswerDoesNot() async throws {
        let code = "The bore was wrong. I now use:\n\n```python\nimport cadquery as cq\nresult = cq.Workplane('XY').box(4, 4, 4)\n```\n\nNext I check the holes."
        let long = "I use:\n\n~~~\n" + (0..<1_000).map { "hole_\($0) = 1" }.joined(separator: "\n") + "\n~~~\n\nThat is all."
        let fixture = try ClaudeFixture(scenario: """
        texts = json.loads(r'''\(String(decoding: try JSONEncoder().encode([code, long]), as: UTF8.self))''')
        response = {'status': 'message', 'message': 'ANSWER', 'model': None}
        init()
        for number in range(300): text(f'Update {number}.')
        for value in texts + ['result = None', json.dumps(response), '```json\\n' + json.dumps(response, indent=2) + '\\n```']: text(value)
        tool('t1', 'Bash', {'command': 'python3 build.py'})
        tool_result('t1', 'built')
        text(json.dumps(response))
        tool('t2', 'StructuredOutput', response)
        result(response)
        """)
        defer { fixture.remove() }
        let capture = ClaudeCapture()
        _ = try await fixture.job(capture: capture).run(input: Data("Make a bracket".utf8))
        XCTAssertEqual(capture.messages.map(\.text), (0..<300).map { "Update \($0)." } + [code, long, "result = None"])
    }

    /// Claude Code starts agents and some commands in the background: their
    /// call returns at once, and how they ended follows on its own.
    func testAgentsAndCommandsInTheBackgroundRunUntilTheyEnd() async throws {
        let fixture = try ClaudeFixture(scenario: """
        def launch(identity, name, outcome, text='Launched.'):
            tool(identity, name, {'description': identity})
            send({'type': 'user', 'parent_tool_use_id': None, 'tool_use_result': outcome,
                  'message': {'content': [{'type': 'tool_result', 'tool_use_id': identity, 'content': [{'type': 'text', 'text': text}]}]}})
        def end(status, **values): send(dict({'type': 'system', 'subtype': 'task_notification', 'status': status, 'summary': status + '.', 'output_file': ''}, **values))
        init()
        for name in ['completed', 'failed', 'stopped']: launch('agent-' + name, 'Agent', {'status': 'async_launched', 'agentId': 'task-' + name})
        launch('agent-lost', 'Agent', {'status': 'async_launched', 'agentId': 'task-lost'})
        launch('agent-waited', 'Agent', {'status': 'completed', 'agentId': 'task-waited'}, 'Checked.')
        launch('command', 'Bash', {'stdout': '', 'stderr': '', 'backgroundTaskId': 'task-command'})
        tool('agent-refused', 'Agent', {'description': 'x'})
        tool_result('agent-refused', 'No such agent', True)
        for name in ['completed', 'failed', 'stopped']: end(name, tool_use_id='agent-' + name, task_id='task-' + name)
        end('failed', task_id='task-command')
        end('failed', task_id='task-of-an-earlier-request')
        result({'status': 'message', 'message': 'done', 'model': None})
        """)
        defer { fixture.remove() }
        let capture = ClaudeCapture()
        _ = try await fixture.job(capture: capture).run(input: Data("Make a bracket".utf8))
        let events = Dictionary(grouping: capture.events.filter { $0.category != "lifecycle" }) { String($0.id.dropFirst("claude:".count)) }
        XCTAssertEqual(events.mapValues { $0.dropFirst().map(\.status) }, [
            "agent-completed": ["running", "completed"], "agent-failed": ["running", "failed"], "agent-stopped": ["running", "interrupted"],
            "agent-lost": ["running"], "agent-waited": ["completed"], "command": ["running", "failed"], "agent-refused": ["failed"]
        ])
        XCTAssertEqual(events["agent-failed"]?.last?.output, "Launched.\n\nfailed.")
        XCTAssertEqual(events["agent-failed"]?.map(\.title), ["Agent", "Agent", "Agent"])
        XCTAssertEqual(events["agent-failed"]?.map { $0.durationSeconds != nil }, [false, false, true])
    }

    func testResumedSessionContinuesAndReportsItsConversation() async throws {
        let fixture = try ClaudeFixture(scenario: """
        init()
        result({'status': 'message', 'message': 'continued', 'model': None, 'assetIDs': []})
        """)
        defer { fixture.remove() }
        let capture = ClaudeCapture()
        let job = fixture.job(capture: capture, resuming: true)
        _ = try await job.run(input: Data("Continue the design".utf8))
        XCTAssertEqual(job.conversationID, "session-1", "The session stays known after the task ends so the next request can resume it.")
        XCTAssertTrue(capture.events.contains { $0.title == "Session resumed" })
    }

    /// The frames of Claude Code 2.1.357 resuming a session whose process was
    /// stopped while two background commands ran.
    func testASessionResumedAfterBackgroundCommandsWereStoppedStillTakesTheRequest() async throws {
        let fixture = try ClaudeFixture(scenario: """
        for _ in range(2):
            init()
            send({'type': 'result', 'subtype': 'success', 'is_error': False, 'num_turns': 0, 'result': '', 'stop_reason': None,
                  'origin': {'kind': 'task-notification'}})
        time.sleep(0.2)
        init()
        result({'status': 'message', 'message': 'Continued.', 'model': None})
        """)
        defer { fixture.remove() }
        let capture = ClaudeCapture()
        let data = try await fixture.job(capture: capture, resuming: true).run(input: Data("Add a hole".utf8))
        XCTAssertEqual(try message(AgentTaskResponse(data: data, additions: 0)), "Continued.")
        XCTAssertEqual(capture.events.filter { $0.title == "Task finished" }.map(\.status), ["completed"])
    }

    func testUnresumableSessionIsReportedBeforeAnyTaskStarts() async throws {
        // Claude Code reports an unknown session as an error result without
        // starting a session.
        let fixture = try ClaudeFixture(scenario: """
        send({'type': 'result', 'subtype': 'error_during_execution', 'is_error': True, 'session_id': 'session-0', 'num_turns': 0,
              'errors': ['No conversation found with session ID: session-0'], 'startup_failure_reason': 'resume_target_not_found'})
        sys.exit(1)
        """)
        defer { fixture.remove() }
        let job = fixture.job(resuming: true)
        do {
            _ = try await job.run(input: Data("Continue the design".utf8))
            XCTFail("An unresumable session must not complete.")
        } catch let error as AgentConversationUnavailable {
            XCTAssertEqual(error.reason, .missing)
        }
        XCTAssertNil(job.conversationID)
        XCTAssertFalse(job.receivedRequest)
    }

    func testUnresumableSessionReportedOnlyInTextIsRecognized() async throws {
        let fixture = try ClaudeFixture(scenario: """
        sys.stderr.write('No conversation found with session ID: session-0\\n'); sys.stderr.flush()
        sys.exit(1)
        """)
        defer { fixture.remove() }
        do {
            _ = try await fixture.job(resuming: true).run(input: Data("Continue the design".utf8))
            XCTFail("An unresumable session must not complete.")
        } catch let error as AgentConversationUnavailable {
            XCTAssertEqual(error.reason, .missing)
        }
    }

    func testAFailureReportedAfterTheOutputClosedIsNotLost() async throws {
        let fixture = try ClaudeFixture(scenario: """
        os.dup2(os.open(os.devnull, os.O_WRONLY), 1)
        time.sleep(0.2)
        sys.stderr.write('No conversation found with session ID: session-0\\n'); sys.stderr.flush()
        time.sleep(0.1)
        sys.exit(3)
        """)
        defer { fixture.remove() }
        do {
            _ = try await fixture.job(resuming: true).run(input: Data("Continue the design".utf8))
            XCTFail("An unresumable session must not complete.")
        } catch let error as AgentConversationUnavailable {
            XCTAssertEqual(error.reason, .missing)
            XCTAssertTrue(error.detail.contains("exited with status 3"), error.detail)
        }
    }

    func testATaskWhoseOutputClosedEndsWhileItsProcessGoesOn() async throws {
        let fixture = try ClaudeFixture(scenario: """
        os.dup2(os.open(os.devnull, os.O_WRONLY), 1)
        time.sleep(60)
        """)
        defer { fixture.remove() }
        let start = ContinuousClock.now
        do {
            _ = try await fixture.job().run(input: Data("Design".utf8))
            XCTFail("The task has no response.")
        } catch let error as CodexError {
            XCTAssertTrue(error.localizedDescription.contains("connection closed before the design was complete"), error.localizedDescription)
        }
        XCTAssertLessThan(start.duration(to: .now), .seconds(30))
    }

    /// A request over 64 KB does not fit into the input pipe, so LAD is still
    /// writing it when the CLI ends without reading.
    func testWhyTheCLIFailedAtItsStartIsReportedForRequestsOfAnySize() async throws {
        // A write to a closed pipe would end this process.
        let previous = signal(SIGPIPE, SIG_DFL)
        defer { signal(SIGPIPE, previous) }
        let missing = "No conversation found with session ID: session-0"
        let endings: [(script: String, reason: AgentConversationUnavailable.Reason?, detail: String)] = [
            ("send({'type': 'result', 'subtype': 'error_during_execution', 'is_error': True, 'num_turns': 0, 'errors': ['\(missing)'], "
             + "'startup_failure_reason': 'resume_target_not_found'})", .missing, missing),
            ("sys.stderr.write('\(missing)\\n'); sys.stderr.flush()", .missing, "exited with status 1.\n\n\(missing)"),
            ("send({'type': 'result', 'subtype': 'success', 'is_error': True, 'result': 'Invalid API key · Please run /login'})", nil,
             "Invalid API key · Please run /login"),
            ("sys.stderr.write(\"error: unknown option '--json-schema'\\n\"); sys.stderr.flush()", nil,
             "exited with status 1.\n\nerror: unknown option '--json-schema'"),
        ]
        for ending in endings {
            for closing in ["", "os.close(0); time.sleep(0.2)\n"] {
                let fixture = try ClaudeFixture(scenario: closing + ending.script + "\nsys.exit(1)", readsRequest: false)
                defer { fixture.remove() }
                for request in ["Continue the design", String(repeating: "Continue the design. ", count: 20_000)] {
                    let job = fixture.job(resuming: true)
                    do {
                        _ = try await job.run(input: Data(request.utf8))
                        XCTFail("The task has no response: \(ending.script)")
                    } catch {
                        XCTAssertEqual((error as? AgentConversationUnavailable)?.reason, ending.reason, "\(request.utf8.count) bytes: \(error)")
                        XCTAssertTrue(error.localizedDescription.contains(ending.detail), "\(request.utf8.count) bytes: \(error.localizedDescription)")
                    }
                    XCTAssertFalse(job.receivedRequest)
                }
            }
        }
    }

    func testEverythingTheCLIPrintedAfterItClosedItsInputIsRead() async throws {
        let fixture = try ClaudeFixture(scenario: """
        os.close(0); time.sleep(0.2)
        for index in range(3000):
            tool(f't{index}', 'Bash', {'command': f'echo {index} ' + 'x' * 1000})
        send({'type': 'result', 'subtype': 'success', 'is_error': True, 'result': 'Usage limit reached.'})
        sys.exit(1)
        """, readsRequest: false)
        defer { fixture.remove() }
        let capture = ClaudeCapture()
        do {
            _ = try await fixture.job(capture: capture).run(input: Data(count: 400_000))
            XCTFail("The task has no response.")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Usage limit reached.")
        }
        XCTAssertEqual(capture.events.filter { $0.category == "command" }.count, 3_000)
    }

    func testATaskWhoseCLIClosedItsInputGoesOnToItsResponse() async throws {
        // One closes it before it read the whole request, the other while LAD
        // answers it. Both keep working.
        for (scenario, readsRequest) in [
            ("os.close(0)\ninit()", false),
            ("init()\nos.close(0)\nsend({'type': 'control_request', 'request_id': 'r1', 'request': {'subtype': 'can_use_tool', 'tool_name': 'Write', 'input': {}}})", true),
        ] {
            let fixture = try ClaudeFixture(scenario: scenario + """

            time.sleep(1)
            open(os.path.join(ROOT, 'closed'), 'w').close()
            while not os.path.exists(os.path.join(ROOT, 'go')): time.sleep(0.01)
            result({'status': 'message', 'message': 'Done.', 'model': None})
            """, readsRequest: readsRequest)
            defer { fixture.remove() }
            let capture = ClaudeCapture()
            let job = fixture.job(capture: capture)
            defer { job.cancel() }
            let task = Task { try await job.run(input: Data(String(repeating: "Design. ", count: 50_000).utf8)) }
            try await waitUntil { FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("closed").path) }
            XCTAssertFalse(job.canSteer, "Information can no longer reach the task.")
            XCTAssertNotEqual(capture.availability.last, true)
            do {
                _ = try await job.steer(text: "One more change")
                XCTFail("Information can no longer reach the task.")
            } catch let error as CodexSteeringError { XCTAssertFalse(error.mayHaveBeenAccepted) }
            try Data().write(to: fixture.directory.appendingPathComponent("go"))
            let last = try await message(AgentTaskResponse(data: task.value, additions: 0))
            XCTAssertEqual(last, "Done.")
        }
    }

    func testATaskThatCannotReadItsRequestEndsWhileItsProcessGoesOn() async throws {
        let fixture = try ClaudeFixture(scenario: """
        sys.stderr.write('The request is not readable.\\n'); sys.stderr.flush()
        os.close(0)
        time.sleep(60)
        """, readsRequest: false)
        defer { fixture.remove() }
        let start = ContinuousClock.now
        do {
            _ = try await fixture.job().run(input: Data(count: 400_000))
            XCTFail("The task has no response.")
        } catch let error as CodexError {
            XCTAssertEqual(error.localizedDescription, "The design task exited.\n\nThe request is not readable.\n")
        }
        XCTAssertLessThan(start.duration(to: .now), .seconds(30))
    }

    func testStoppingWhileTheRequestIsWrittenEndsTheTask() async throws {
        for closing in ["", "os.close(0)"] {
            let fixture = try ClaudeFixture(scenario: """
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            \(closing)
            open(os.path.join(ROOT, 'started'), 'w').close()
            time.sleep(60)
            """, readsRequest: false)
            defer { fixture.remove() }
            let job = fixture.job()
            let task = Task { try await job.run(input: Data(count: 400_000)) }
            try await waitUntil { FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("started").path) }
            let start = ContinuousClock.now
            job.cancel()
            do {
                _ = try await task.value
                XCTFail("A stopped task has no response.")
            } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
            XCTAssertLessThan(start.duration(to: .now), .seconds(3))
        }
    }

    func testOtherFailureBeforeResumingKeepsTheSession() async throws {
        let fixture = try ClaudeFixture(scenario: """
        send({'type': 'result', 'subtype': 'error_during_execution', 'is_error': True, 'session_id': 'session-0', 'num_turns': 0,
              'errors': ['Claude Code could not start.']})
        sys.exit(1)
        """)
        defer { fixture.remove() }
        do {
            _ = try await fixture.job(resuming: true).run(input: Data("Continue the design".utf8))
            XCTFail("The failed task must not complete.")
        } catch is AgentConversationUnavailable {
            XCTFail("Only the agent's report that the session is missing replaces the conversation.")
        } catch let error as CodexError {
            XCTAssertTrue(error.localizedDescription.contains("Claude Code could not start."))
        }
    }

    func testFullContextIsReported() async throws {
        let fixture = try ClaudeFixture(scenario: """
        init()
        send({'type': 'assistant', 'uuid': str(uuid.uuid4()), 'parent_tool_use_id': None, 'api_error': 'prompt_too_long',
              'message': {'content': [{'type': 'text', 'text': 'Prompt is too long'}]}})
        send({'type': 'result', 'subtype': 'success', 'is_error': True, 'result': 'Prompt is too long', 'num_turns': 1})
        """)
        defer { fixture.remove() }
        let job = fixture.job(resuming: true)
        do {
            _ = try await job.run(input: Data("Continue the design".utf8))
            XCTFail("A task whose context is full must not complete.")
        } catch let error as AgentConversationUnavailable {
            XCTAssertEqual(error.reason, .full)
            XCTAssertEqual(error.localizedDescription, "Prompt is too long")
        }
        XCTAssertEqual(job.conversationID, "session-1")
        XCTAssertTrue(job.receivedRequest)
    }

    func testRejectedHistoryIsReported() async throws {
        let fixture = try ClaudeFixture(scenario: """
        init()
        send({'type': 'assistant', 'uuid': str(uuid.uuid4()), 'parent_tool_use_id': None, 'api_error': 'tool_history_mismatch',
              'message': {'content': [{'type': 'text', 'text': 'API Error: 400 tool_use ids were found without tool_result blocks'}]}})
        send({'type': 'result', 'subtype': 'success', 'is_error': True,
              'result': 'API Error: 400 tool_use ids were found without tool_result blocks', 'num_turns': 1})
        """)
        defer { fixture.remove() }
        do {
            _ = try await fixture.job(resuming: true).run(input: Data("Continue the design".utf8))
            XCTFail("A session whose history the API refuses must not complete.")
        } catch let error as AgentConversationUnavailable {
            XCTAssertEqual(error.reason, .rejected)
            XCTAssertTrue(error.localizedDescription.contains("tool_use ids were found without tool_result blocks"))
        }
    }

    func testResumedSessionFailureAfterStartingIsAnOrdinaryFailure() async throws {
        let fixture = try ClaudeFixture(scenario: """
        init()
        send({'type': 'result', 'subtype': 'error_during_execution', 'is_error': True, 'num_turns': 1})
        """)
        defer { fixture.remove() }
        let job = fixture.job(resuming: true)
        do {
            _ = try await job.run(input: Data("Continue the design".utf8))
            XCTFail("The failed task must not complete.")
        } catch is AgentConversationUnavailable {
            XCTFail("Work may have started, so the request must not silently run again in a new conversation.")
        } catch {}
        XCTAssertEqual(job.conversationID, "session-1")
    }

    func testAcknowledgedSteeringJoinsTheActiveTask() async throws {
        let fixture = try ClaudeFixture(scenario: """
        init()
        steer = read()
        lifecycle(steer['uuid'], 'queued')
        send({'type': 'user', 'isReplay': True, 'uuid': steer['uuid'], 'message': steer['message']})
        lifecycle(steer['uuid'], 'started')
        lifecycle(steer['uuid'], 'completed')
        result({'status': 'message', 'message': steer['message']['content'][0]['text'], 'model': None, 'assetIDs': []})
        lifecycle(FIRST['uuid'], 'completed')
        """)
        defer { fixture.remove() }
        let capture = ClaudeCapture()
        let job = fixture.job(capture: capture)
        defer { job.cancel() }
        let task = Task { try await job.run(input: Data("initial request".utf8)) }
        try await waitUntil { job.canSteer }
        XCTAssertEqual(job.currentTurnID, "session-1")
        let accepted = try await job.steer(text: "Make the wall 3 mm")
        XCTAssertEqual(accepted, "session-1")
        let data = try await task.value
        let response = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(response["message"] as? String, "Make the wall 3 mm")
        XCTAssertFalse(job.canSteer)
        XCTAssertNil(job.currentTurnID)
        do {
            _ = try await job.steer(text: "too late")
            XCTFail("A finished task cannot receive a new message")
        } catch let error as CodexSteeringError {
            XCTAssertFalse(error.mayHaveBeenAccepted)
        }
    }

    func testMessageAcknowledgedAsTheTurnEndsKeepsTheTaskOpenForItsResult() async throws {
        let fixture = try ClaudeFixture(scenario: """
        init()
        steer = read()
        result({'status': 'message', 'message': 'first', 'model': None, 'assetIDs': []})
        time.sleep(0.3)
        lifecycle(steer['uuid'], 'queued')
        lifecycle(FIRST['uuid'], 'completed')
        lifecycle(steer['uuid'], 'started')
        time.sleep(0.3)
        result({'status': 'message', 'message': 'second', 'model': None, 'assetIDs': []})
        lifecycle(steer['uuid'], 'completed')
        """)
        defer { fixture.remove() }
        let job = fixture.job()
        defer { job.cancel() }
        let task = Task { try await job.run(input: Data("initial request".utf8)) }
        try await waitUntil { job.canSteer }
        let accepted = try await job.steer(text: "One more change")
        XCTAssertEqual(accepted, "session-1")
        let data = try await task.value
        let response = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(response["message"] as? String, "second")
        XCTAssertEqual(try job.earlierResponses.map(message), ["first"])
    }

    /// Claude Code takes up a message between tool calls, or else in another
    /// turn after the response it was writing.
    func testAResponseCompletedBeforeTheTurnForAddedInformationIsKept() async throws {
        let fixture = try ClaudeFixture(scenario: """
        init()
        early = read()
        lifecycle(early['uuid'], 'queued')
        replay(early)
        lifecycle(early['uuid'], 'started')
        lifecycle(early['uuid'], 'completed')
        late, later = read(), read()
        lifecycle(late['uuid'], 'queued')
        lifecycle(later['uuid'], 'queued')
        result({'status': 'message', 'message': 'first', 'model': None})
        lifecycle(FIRST['uuid'], 'completed')
        for steer in (late, later): lifecycle(steer['uuid'], 'started')
        init()
        for steer in (late, later): replay(steer)
        during = read()
        lifecycle(during['uuid'], 'queued')
        result({'status': 'message', 'message': 'second', 'model': None})
        for steer in (late, later): lifecycle(steer['uuid'], 'completed')
        lifecycle(during['uuid'], 'started')
        init()
        replay(during)
        result({'status': 'message', 'message': 'third', 'model': None})
        lifecycle(during['uuid'], 'completed')
        """)
        defer { fixture.remove() }
        let capture = ClaudeCapture()
        let job = fixture.job(capture: capture)
        defer { job.cancel() }
        let task = Task { try await job.run(input: Data("initial request".utf8)) }
        try await waitUntil { job.canSteer }
        _ = try await job.steer(text: "Taken in at once")
        async let late = job.steer(text: "Taken in after the first response")
        async let later = job.steer(text: "Taken in with it")
        _ = try await (late, later)
        try await waitUntil { capture.earlierResponses == 1 && job.canSteer }
        XCTAssertEqual(job.earlierResponses.count, 1, "A completed response is there while the task goes on.")
        _ = try await job.steer(text: "Taken in after the second response")
        let last = try await message(AgentTaskResponse(data: task.value, additions: 0))
        XCTAssertEqual(last, "third")
        XCTAssertEqual(try job.earlierResponses.map(message), ["first", "second"])
        XCTAssertEqual(job.earlierResponses.map(\.additions), [1, 3])
        XCTAssertEqual(capture.earlierResponses, 2)
        XCTAssertEqual(capture.availability, [true, false, true, false, true, false])
    }

    func testACompletedResponseOutlastsWhateverEndsTheTurnAfterIt() async throws {
        let turn = "lifecycle(steer['uuid'], 'started'); init(); replay(steer); "
        let endings = [
            turn + "send({'type': 'result', 'subtype': 'success', 'is_error': True, 'result': 'Usage limit reached.'}); lifecycle(steer['uuid'], 'cancelled')",
            turn + "send({'type': 'result', 'subtype': 'error_during_execution', 'is_error': True}); lifecycle(steer['uuid'], 'cancelled')",
            turn + "sys.exit(3)",
            "sys.exit(3)",
            turn + "json.loads('')",
        ]
        for ending in endings {
            let fixture = try ClaudeFixture(scenario: """
            init()
            steer = read()
            lifecycle(steer['uuid'], 'queued')
            result({'status': 'message', 'message': 'first', 'model': None})
            lifecycle(FIRST['uuid'], 'completed')
            \(ending)
            """)
            defer { fixture.remove() }
            let job = fixture.job()
            defer { job.cancel() }
            let task = Task { try await job.run(input: Data("initial request".utf8)) }
            try await waitUntil { job.canSteer }
            _ = try await job.steer(text: "One more change")
            do { _ = try await task.value; XCTFail("The task did not take in the information: \(ending)") }
            catch { XCTAssertTrue(error is CodexError, "\(error)") }
            XCTAssertEqual(try job.earlierResponses.map(message), ["first"], ending)
        }
    }

    func testTheResponseToEveryAdditionIsTheLastOneEvenIfTheProcessEndsRightAfterIt() async throws {
        let fixture = try ClaudeFixture(scenario: """
        init()
        steer = read()
        lifecycle(steer['uuid'], 'queued')
        replay(steer)
        lifecycle(steer['uuid'], 'started')
        result({'status': 'message', 'message': 'only', 'model': None})
        sys.exit(0)
        """)
        defer { fixture.remove() }
        let job = fixture.job()
        defer { job.cancel() }
        let task = Task { try await job.run(input: Data("initial request".utf8)) }
        try await waitUntil { job.canSteer }
        _ = try await job.steer(text: "One more change")
        let last = try await message(AgentTaskResponse(data: task.value, additions: 0))
        XCTAssertEqual(last, "only")
        XCTAssertEqual(job.earlierResponses, [])
    }

    func testStoppingTheTurnForAddedInformationKeepsTheResponseBeforeIt() async throws {
        let fixture = try ClaudeFixture(scenario: """
        init()
        steer = read()
        lifecycle(steer['uuid'], 'queued')
        result({'status': 'message', 'message': 'first', 'model': None})
        lifecycle(FIRST['uuid'], 'completed')
        lifecycle(steer['uuid'], 'started')
        init()
        while read().get('request', {}).get('subtype') != 'interrupt': pass
        send({'type': 'result', 'subtype': 'error_during_execution', 'is_error': True})
        lifecycle(steer['uuid'], 'cancelled')
        """)
        defer { fixture.remove() }
        let capture = ClaudeCapture()
        let job = fixture.job(capture: capture)
        let task = Task { try await job.run(input: Data("initial request".utf8)) }
        try await waitUntil { job.canSteer }
        _ = try await job.steer(text: "One more change")
        try await waitUntil { capture.earlierResponses == 1 }
        job.cancel()
        do { _ = try await task.value; XCTFail("A stopped task has no result") }
        catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(try job.earlierResponses.map(message), ["first"])
        XCTAssertFalse(job.canSteer)
    }

    private func message(_ response: AgentTaskResponse) throws -> String {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: response.data) as? [String: Any])
        return try XCTUnwrap(object["message"] as? String)
    }

    func testNetworkRequestsAreDeniedUntilAPermissionIsAllowed() async throws {
        let fixture = try ClaudeFixture(scenario: """
        init()
        answers = [ask('SandboxNetworkAccess', {'host': 'pypi.org'}),
                   ask('WebFetch', {'url': 'https://example.com/early', 'prompt': 'summarize'})]
        steer = read()
        lifecycle(steer['uuid'], 'queued')
        answers += [ask('SandboxNetworkAccess', {'host': 'files.pythonhosted.org'}),
                    ask('WebFetch', {'url': 'https://example.com/doc', 'prompt': 'summarize'}),
                    ask('Write', {'file_path': '/etc/hosts'})]
        lifecycle(steer['uuid'], 'completed')
        result({'status': 'message', 'message': json.dumps(answers), 'model': None, 'assetIDs': []})
        """)
        defer { fixture.remove() }
        let capture = ClaudeCapture()
        let job = fixture.job(capture: capture)
        defer { job.cancel() }
        let task = Task { try await job.run(input: Data("initial".utf8)) }
        try await waitUntil { capture.events.contains { $0.title == "Web page" } }
        job.grantNetworkAccess(for: "Install an optional mesh helper")
        _ = try await job.steer(text: "Continue with the approved installation")
        let answers = try await answers(AgentTaskResponse(data: task.value, additions: 0))
        XCTAssertEqual(answers.map { $0["behavior"] as? String }, ["deny", "deny", "allow", "allow", "deny"],
                       "Hosts and fetches need an allowed decision; other prompts stay declined")
        let refusals = answers.prefix(2).map { $0["message"] as? String ?? "" }
        XCTAssertTrue(refusals[0].contains("Call lad_request_permission"), "The agent is told how to ask.")
        XCTAssertFalse(refusals[1].contains("permission"), "A page is found with a search instead: \(refusals[1])")
        XCTAssertEqual((answers[3]["updatedInput"] as? [String: String])?["url"], "https://example.com/doc")
        let allowed = capture.events.filter { $0.title == "Network access" && $0.status == "completed" }.compactMap(\.input)
        XCTAssertEqual(allowed, ["files.pythonhosted.org"])
        XCTAssertEqual(capture.events.filter { $0.title == "Network access denied" }.map(\.input), ["pypi.org"])
        let pages = capture.events.filter { $0.title == "Web page" }
        XCTAssertEqual(pages.map(\.input), ["https://example.com/early", "https://example.com/doc"])
        XCTAssertEqual(pages.map(\.status), ["failed", "completed"])
    }

    func testPermissionPromptsAreDeclinedInsteadOfWaitingForAPerson() async throws {
        let fixture = try ClaudeFixture(scenario: """
        init()
        answers = [ask('Write', {'file_path': '/etc/hosts'})]
        command = {'command': 'for i in 1 2; do echo $i; done'}
        tool('t1', 'Bash', command)
        answers.append(ask('Bash', command, reason="A variable in this command can't be checked before it runs", use='t1'))
        tool_result('t1', answers[-1]['message'], error=True)
        send({'type': 'control_request', 'request_id': 'question', 'request': {'subtype': 'elicitation', 'mcp_server_name': 'other', 'message': 'Name?'}})
        answers.append(read()['response'])
        result({'status': 'message', 'message': json.dumps(answers), 'model': None, 'assetIDs': []})
        """)
        defer { fixture.remove() }
        let capture = ClaudeCapture()
        let answers = try await answers(AgentTaskResponse(data: fixture.job(capture: capture).run(input: Data("initial".utf8)), additions: 0))
        XCTAssertEqual(answers.prefix(2).map { $0["behavior"] as? String }, ["deny", "deny"])
        XCTAssertEqual(answers.prefix(2).map { $0["message"] as? String }, [
            "LAD does not allow this operation in design tasks. Work inside the task workspace with the available tools.",
            "LAD does not allow this operation in design tasks: A variable in this command can't be checked before it runs. Work inside the task workspace with the available tools."
        ], "The agent can only change its command if it knows what was wrong with it.")
        XCTAssertEqual(answers[2]["subtype"] as? String, "error", "Claude Code cancels an MCP server's question on an error.")
        XCTAssertEqual(capture.events.filter { $0.title == "Interactive request declined" }.map(\.input), ["Write"],
                       "A declined call that the record already shows is not recorded twice.")
        XCTAssertEqual(capture.events.last { $0.id == "claude:t1" }?.status, "failed")
    }

    private func answers(_ response: AgentTaskResponse) throws -> [[String: Any]] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(message(response).utf8)) as? [[String: Any]])
    }

    func testUnavailableLADToolsFailTheTaskPromptly() async throws {
        let fixture = try ClaudeFixture(scenario: "init(status='failed')\ntime.sleep(20)")
        defer { fixture.remove() }
        let started = Date()
        do {
            _ = try await fixture.job().run(input: Data("initial".utf8))
            XCTFail("A task without LAD tools must fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("CAD tools could not start"), error.localizedDescription)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testErrorResultsReportTheCLIExplanation() async throws {
        let fixture = try ClaudeFixture(scenario: """
        init()
        send({'type': 'result', 'subtype': 'success', 'is_error': True, 'result': 'Not logged in · Please run /login'})
        """)
        defer { fixture.remove() }
        do {
            _ = try await fixture.job().run(input: Data("initial".utf8))
            XCTFail("An error result must fail the task")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Please run /login"))
        }
        let missing = try ClaudeFixture(scenario: "init()\nsend({'type': 'result', 'subtype': 'success', 'is_error': False, 'result': 'plain text'})")
        defer { missing.remove() }
        do {
            _ = try await missing.job().run(input: Data("initial".utf8))
            XCTFail("A result without a structured response must fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("structured CAD response"))
        }
    }

    func testStopInterruptsAndKillsAnUnresponsiveCLI() async throws {
        let fixture = try ClaudeFixture(scenario: """
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        init()
        read()
        time.sleep(30)
        """)
        defer { fixture.remove() }
        let job = fixture.job()
        let task = Task { try await job.run(input: Data("initial".utf8)) }
        try await waitUntil { job.canSteer }
        let started = Date()
        job.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancellation must stop the task")
        } catch is CancellationError {}
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        let requests = try fixture.requests()
        XCTAssertTrue(requests.contains { ($0["request"] as? [String: Any])?["subtype"] as? String == "interrupt" })
    }

    func testArgumentsConfineEditsAndCommandsToTheTaskWorkspace() throws {
        let workspace = URL(fileURLWithPath: "/tmp/LAD-Claude-task")
        let schema = Data(#"{"type":"object","properties":{"status":{"type":"string"}}}"#.utf8)
        let arguments = try ClaudeCodeJob.arguments(model: "opus", effort: "xhigh", schema: schema, workspace: workspace,
                                                    python: "/runtime/bin/python3", server: URL(fileURLWithPath: "/app/agent_server.py"),
                                                    instructions: "LAD DESIGN INSTRUCTIONS")
        func value(after flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
        }
        for flag in ["-p", "--strict-mcp-config", "--replay-user-messages", "--verbose"] {
            XCTAssertTrue(arguments.contains(flag), flag)
        }
        XCTAssertFalse(arguments.contains("--no-session-persistence"), "The design's next request resumes this saved session.")
        XCTAssertFalse(arguments.contains("--resume"), "A new conversation must not resume another session.")
        XCTAssertEqual(value(after: "--append-system-prompt"), "LAD DESIGN INSTRUCTIONS",
                       "Design instructions extend the system prompt, which survives context compaction.")
        XCTAssertEqual(value(after: "--input-format"), "stream-json")
        XCTAssertEqual(value(after: "--output-format"), "stream-json")
        XCTAssertEqual(value(after: "--permission-mode"), "acceptEdits")
        XCTAssertEqual(value(after: "--model"), "opus")
        XCTAssertEqual(value(after: "--effort"), "xhigh")
        XCTAssertFalse(arguments.contains("--dangerously-skip-permissions"))
        let settings = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(value(after: "--settings")).utf8)) as? [String: Any])
        let sandbox = try XCTUnwrap(settings["sandbox"] as? [String: Any])
        XCTAssertEqual(sandbox["enabled"] as? Bool, true)
        XCTAssertEqual(sandbox["autoAllowBashIfSandboxed"] as? Bool, true)
        XCTAssertEqual(sandbox["allowUnsandboxedCommands"] as? Bool, false)
        let allowed = try XCTUnwrap((settings["permissions"] as? [String: Any])?["allow"] as? [String])
        XCTAssertFalse(allowed.contains { ["Bash", "Edit", "Write", "WebFetch"].contains($0) }, "Edits, commands and fetches are limited by the workspace, sandbox and network grant")
        XCTAssertEqual(value(after: "--permission-prompt-tool"), "stdio", "Without it Claude Code refuses web fetches instead of asking LAD.")
        let denied = try XCTUnwrap((settings["permissions"] as? [String: Any])?["deny"] as? [String])
        XCTAssertEqual(Set(denied), ["AskUserQuestion", "EnterPlanMode", "ExitPlanMode"],
                       "Claude Code offers these only because LAD answers its prompts, and plan mode would end all file changes.")
        XCTAssertEqual((sandbox["network"] as? [String: Any])?["allowedDomains"] as? [String], [], "No host is reachable before an allowed permission decision")
        let mcp = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(value(after: "--mcp-config")).utf8)) as? [String: Any])
        let lad = try XCTUnwrap((mcp["mcpServers"] as? [String: Any])?["lad"] as? [String: Any])
        XCTAssertEqual(lad["command"] as? String, "/runtime/bin/python3")
        XCTAssertEqual(lad["args"] as? [String], ["/app/agent_server.py", "--workspace", workspace.path])
        XCTAssertEqual(lad["timeout"] as? Int, 2_147_483_000, "A call can wait for the user for weeks, without a word to Claude Code.")
        XCTAssertLessThanOrEqual(try XCTUnwrap(lad["timeout"] as? Int), Int(Int32.max), "A longer JavaScript timer ends at once.")
        XCTAssertNotNil(try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(value(after: "--json-schema")).utf8)) as? [String: Any])
        let configured = try ClaudeCodeJob.arguments(model: "", effort: "", schema: schema, workspace: workspace,
                                                     python: "/runtime/bin/python3", server: URL(fileURLWithPath: "/app/agent_server.py"))
        XCTAssertFalse(configured.contains("--model"))
        XCTAssertFalse(configured.contains("--effort"))
        // Claude Code's recommended model differs from its configured model.
        let recommended = try ClaudeCodeJob.arguments(model: "default", effort: "", schema: schema, workspace: workspace,
                                                      python: "/runtime/bin/python3", server: URL(fileURLWithPath: "/app/agent_server.py"))
        XCTAssertEqual(recommended.firstIndex(of: "--model").map { recommended[$0 + 1] }, "default")
        XCTAssertFalse(recommended.contains("--effort"))
        let resumed = try ClaudeCodeJob.arguments(model: "opus", effort: "", schema: schema, workspace: workspace,
                                                  python: "/runtime/bin/python3", server: URL(fileURLWithPath: "/app/agent_server.py"),
                                                  instructions: "LAD DESIGN INSTRUCTIONS", resumeSessionID: "session-1")
        XCTAssertEqual(resumed.firstIndex(of: "--resume").map { resumed[$0 + 1] }, "session-1")
        XCTAssertEqual(resumed.firstIndex(of: "--append-system-prompt").map { resumed[$0 + 1] }, "LAD DESIGN INSTRUCTIONS",
                       "Every launch supplies the design instructions again.")
        XCTAssertTrue(ClaudeCodeJob.controlArguments.contains("--no-session-persistence"),
                      "Control connections such as model discovery leave no saved session.")
    }

    func testTaskEnvironmentNeverUpdatesTheInstallationOrInheritsAnotherSession() async throws {
        let fixture = try ClaudeFixture(scenario: "init()\nresult({'status': 'message', 'message': 'ok', 'model': None, 'assetIDs': []})")
        defer { fixture.remove() }
        setenv("CLAUDECODE", "1", 1)
        defer { unsetenv("CLAUDECODE") }
        _ = try await fixture.job(environment: ["TMPDIR": fixture.directory.appendingPathComponent("tmp").path]).run(input: Data("initial".utf8))
        let environment = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture.directory.appendingPathComponent("environment.json"))) as? [String: String])
        XCTAssertNil(environment["CLAUDECODE"])
        XCTAssertEqual(environment["DISABLE_AUTOUPDATER"], "1")
        XCTAssertEqual(environment["CLAUDE_CODE_DISABLE_AUTO_MEMORY"], "1")
        XCTAssertEqual(environment["MCP_TOOL_TIMEOUT"], "2147483000")
        XCTAssertEqual(environment["TMPDIR"], fixture.directory.appendingPathComponent("tmp").path)
        XCTAssertEqual(environment["PATH"]?.split(separator: ":").first.map(String.init), fixture.directory.path)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            if Date() > deadline { throw NSError(domain: "ClaudeCodeJobTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "The task did not become ready"]) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

private final class ClaudeCapture: @unchecked Sendable {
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

/// A stream-json CLI fixture using the frame shapes Claude Code emits.
private struct ClaudeFixture {
    let directory: URL
    let executable: URL
    private let arguments: [String]

    init(scenario: String, readsRequest: Bool = true) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-Claude-Job-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        executable = directory.appendingPathComponent("claude")
        arguments = try ClaudeCodeJob.arguments(model: "", effort: nil, schema: Data("{}".utf8), workspace: directory,
                                                python: "/usr/bin/python3", server: directory.appendingPathComponent("agent_server.py"))
        let body = scenario.split(separator: "\n", omittingEmptySubsequences: false).map { "    " + $0 }.joined(separator: "\n")
        let script = """
        #!/usr/bin/python3
        import json, os, signal, sys, time, uuid
        ROOT = os.path.dirname(os.path.abspath(__file__))
        with open(os.path.join(ROOT, 'arguments.json'), 'w') as f: json.dump(sys.argv[1:], f)
        with open(os.path.join(ROOT, 'environment.json'), 'w') as f: json.dump(dict(os.environ), f)
        def send(frame): print(json.dumps(frame), flush=True)
        def record(frame):
            with open(os.path.join(ROOT, 'requests.jsonl'), 'a') as f: f.write(json.dumps(frame) + '\\n')
        held = []
        def receive():
            line = sys.stdin.readline()
            if not line: sys.exit(0)
            frame = json.loads(line); record(frame); return frame
        def read(): return held.pop(0) if held else receive()
        def init(status='connected'):
            send({'type': 'system', 'subtype': 'init', 'session_id': 'session-1', 'model': 'claude-test',
                  'mcp_servers': [{'name': 'lad', 'status': status}]})
        def lifecycle(identity, state): send({'type': 'command_lifecycle', 'command_uuid': identity, 'state': state})
        def replay(steer): send({'type': 'user', 'isReplay': True, 'uuid': steer['uuid'], 'message': steer['message']})
        def assistant(block, parent=None):
            send({'type': 'assistant', 'uuid': str(uuid.uuid4()), 'parent_tool_use_id': parent, 'message': {'content': [block]}})
        def text(value): assistant({'type': 'text', 'text': value})
        def tool(identity, name, values): assistant({'type': 'tool_use', 'id': identity, 'name': name, 'input': values})
        def tool_result(identity, content, error=False):
            send({'type': 'user', 'parent_tool_use_id': None, 'message': {'content': [{'type': 'tool_result', 'tool_use_id': identity, 'content': content, 'is_error': error}]}})
        def result(output):
            send({'type': 'result', 'subtype': 'success', 'is_error': False, 'result': json.dumps(output), 'structured_output': output, 'num_turns': 2})
        # Claude Code 2.1.357 always asks about the connections of its sandboxed
        # commands. It asks about tools only when started with this option, and
        # otherwise refuses them itself.
        PROMPTS = 'stdio' in [value for flag, value in zip(sys.argv, sys.argv[1:]) if flag == '--permission-prompt-tool']
        def ask(tool, values, reason=None, use=None):
            if tool != 'SandboxNetworkAccess' and not PROMPTS:
                return {'behavior': 'refused', 'message': f"Claude requested permissions to use {tool}, but you haven't granted it yet."}
            request = {'subtype': 'can_use_tool', 'tool_name': tool, 'display_name': tool, 'input': values, 'tool_use_id': use or str(uuid.uuid4())}
            if reason: request['decision_reason'] = reason
            identity = str(uuid.uuid4())
            send({'type': 'control_request', 'request_id': identity, 'request': request})
            # Added information can arrive before the answer.
            while (frame := receive())['type'] != 'control_response': held.append(frame)
            reply = frame['response']
            assert reply['request_id'] == identity, reply
            return reply['response']
        def scenario():
        \(body)
        if \(readsRequest ? "True" : "False"):
            FIRST = read()
            lifecycle(FIRST['uuid'], 'queued')
            lifecycle(FIRST['uuid'], 'started')
        scenario()
        while True:
            read()
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    func requests() throws -> [[String: Any]] {
        try String(contentsOf: directory.appendingPathComponent("requests.jsonl"), encoding: .utf8)
            .split(separator: "\n").map { try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
    }

    func job(capture: ClaudeCapture = ClaudeCapture(), environment: [String: String] = [:], resuming: Bool = false) -> ClaudeCodeJob {
        ClaudeCodeJob(executable: executable, arguments: arguments + (resuming ? ["--resume", "session-0"] : []), directory: directory,
            resuming: resuming, onProgress: { _ in }, onMessage: { capture.append($0) }, onActivity: { capture.append($0) },
            onSteeringAvailability: { capture.setAvailability($0) }, onEarlierResponse: { capture.countEarlierResponse() },
            environment: environment)
    }
}
