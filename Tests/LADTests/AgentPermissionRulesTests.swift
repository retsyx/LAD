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
                XCTAssertEqual(run.permissions.choice(for: run.project), choice)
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
            ("Ask each time", .alwaysAllow, .ask, { $0.permissions.choose(.ask, for: $0.project) }),
            ("Always deny", .ask, .alwaysDeny, { $0.permissions.choose(.alwaysDeny, for: $0.project) }),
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
                XCTAssertEqual(run.permissions.choice(for: run.project), after, place)
            }
        }
    }

    /// LAD starts the agent again to have a response corrected, or when a
    /// session is full. What the user allowed is for the whole request.
    func testAllowedAccessLastsThroughACorrectionAndANewSession() async throws {
        for vendor in AgentVendor.allCases {
            for (end, told) in [("reject", "False"), ("fill", "True")] {
                let run = try Run(vendor, choice: .ask, claude: """
                if LAUNCH > 1:
                    if LAUNCH == 2: request_permission('Install gmsh')
                    note(f"connected: {connect('files.example')}, told: {'NETWORK ACCESS: on' in REQUEST and 'Install gmsh' in REQUEST}")
                \(end)() if LAUNCH == 2 else finish()
                """, codex: """
                turn, text = count('turns'), params['input'][0]['text']
                if turn == 2:
                    request_permission('Install gmsh')
                    return
                if turn > 2: log(f"connected: {params['sandboxPolicy']['networkAccess']}, told: {'NETWORK ACCESS: on' in text and 'Install gmsh' in text}")
                \(end)() if turn == 3 else answer()
                """)
                defer { run.close() }
                let place = "\(vendor.rawValue), \(end)"
                // The session that the next request resumes.
                try await run.generate().value
                let task = run.generate()
                try await run.waitUntil("LAD asks") { run.presenter.prompts.count == 1 }
                run.presenter.respond(0, .decision(allowed: true, remember: false))
                try await task.value
                XCTAssertEqual(try run.notes(), ["connected: True, told: False", "connected: True, told: \(told)"], place)
                XCTAssertEqual(run.lifecycle.map(\.title), ["Network access enabled"], place)
                XCTAssertTrue(run.permissions.accesses.isEmpty, place)

                try run.forgetNotes()
                try await run.generate().value
                XCTAssertEqual(try run.notes(), ["connected: False, told: False"], place)
                XCTAssertEqual(run.presenter.prompts.count, 1, place)
            }
        }
    }

    func testAllowedAccessLastsThroughTheRepairOfTheDesign() async throws {
        for vendor in AgentVendor.allCases {
            let build = #"""
            def build(fails):
                program = "result = cq.Assembly()\nresult.add(cq.Workplane('XY').box(4, 4, 4), name='base', metadata={'lad_id': 'base'})\n"
                if fails: program += "if lad.print: result.add(cq.Workplane('XY').box(1, 1, 1).translate((0, 20, 0)), name='extra', metadata={'lad_id': 'extra'})\n"
                pathlib.Path('box.py').write_text(program)
                artifact = call_tool('lad_build', {'programPath': 'box.py'})['artifactID']
                return {'status': 'ready', 'message': '', 'model': {'artifactID': artifact, 'title': 'Box', 'summary': 'A box.', 'reorganizePartIDs': []}}
            """#
            let run = try Run(vendor, choice: .ask, claude: """
            \(build)
            if LAUNCH == 1: request_permission('Install gmsh')
            note('connected: ' + str(connect('files.example')))
            if LAUNCH == 3: finish()
            else:
                output = build(fails=LAUNCH == 1)
                send({'type': 'result', 'subtype': 'success', 'is_error': False, 'result': json.dumps(output), 'structured_output': output, 'num_turns': 2})
            """, codex: """
            \(build)
            turn = count('turns')
            if turn == 1:
                request_permission('Install gmsh')
                return
            log('connected: ' + str(params['sandboxPolicy']['networkAccess']))
            answer() if turn == 4 else finish(build(fails=turn == 2))
            """)
            defer { run.close() }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-Repair-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            let state = try run.state(savingIn: folder)
            state.prompt = "Make a box."; state.submit()
            try await run.waitUntil("LAD asks") { run.presenter.prompts.count == 1 }
            run.presenter.respond(0, .decision(allowed: true, remember: false))
            try await run.waitUntil("the design is repaired", for: 180) { !state.isWorking }
            XCTAssertNil(state.error, vendor.rawValue)
            XCTAssertEqual(state.revisions.count, 1, vendor.rawValue)
            XCTAssertTrue(state.messages.contains { $0.content.contains("Repairing the design") }, vendor.rawValue)
            XCTAssertEqual(try run.notes(), ["connected: True", "connected: True"], vendor.rawValue)
            XCTAssertTrue(run.permissions.accesses.isEmpty, vendor.rawValue)

            state.prompt = "Thanks."; state.submit()
            try await run.waitUntil("the agent answers") { !state.isWorking }
            XCTAssertEqual(try run.notes().last, "connected: False", vendor.rawValue)
            XCTAssertEqual(run.presenter.prompts.count, 1, vendor.rawValue)
            await state.prepareToQuit()
        }
    }

    func testAllowedAccessEndsAtOnceWithItsRequest() async throws {
        let ends: [(name: String, end: @MainActor (Run) throws -> Void)] = [
            ("Stop", { $0.service.cancel() }), ("closing", { $0.service.endConversation() }), ("failing", { try $0.signal("fail") }),
        ]
        for vendor in AgentVendor.allCases {
            for (name, end) in ends {
                let run = try Run(vendor, choice: .ask, claude: """
                if LAUNCH == 1: request_permission('Install gmsh')
                note('connected: ' + str(connect('files.example')))
                if LAUNCH > 1: finish()
                else:
                    while not (ROOT / 'fail').exists(): time.sleep(0.01)
                    send({'type': 'result', 'subtype': 'error_during_execution', 'is_error': True, 'errors': ['The task failed.'], 'num_turns': 1})
                """, codex: """
                turn = count('turns')
                if turn == 1:
                    request_permission('Install gmsh')
                    return
                log('connected: ' + str(params['sandboxPolicy']['networkAccess']))
                if turn > 2: answer()
                else:
                    while not os.path.exists(os.path.join(ROOT, 'fail')): time.sleep(0.01)
                    note('turn/completed', {'turn': {'id': 'turn-1', 'status': 'failed', 'items': [], 'error': {'message': 'The task failed.'}}})
                """)
                defer { run.close() }
                let place = "\(vendor.rawValue), \(name)"
                let task = run.generate()
                try await run.waitUntil("LAD asks") { run.presenter.prompts.count == 1 }
                run.presenter.respond(0, .decision(allowed: true, remember: false))
                try await run.waitUntil("the agent connects") { try run.notes() == ["connected: True"] }
                XCTAssertEqual(run.permissions.accesses.count, 1, place)
                try end(run)
                if name != "failing" { XCTAssertTrue(run.permissions.accesses.isEmpty, place) }
                do { try await task.value; XCTFail(place) } catch {}
                XCTAssertTrue(run.permissions.accesses.isEmpty, place)
                try await run.generate().value
                XCTAssertEqual(try run.notes().filter { $0 != "interrupted" }, ["connected: True", "connected: False"], place)
            }
        }
    }

    /// The user takes permission back while the agent corrects its response,
    /// or before it has read what to correct.
    func testAllowedAccessIsTakenBackFromACorrection() async throws {
        try Sandbox.require()
        let changes: [(name: String, allowed: AgentPermissionPolicy, after: AgentPermissionPolicy, change: @MainActor (Run) -> Void)] = [
            ("Ask each time", .alwaysAllow, .ask, { $0.permissions.choose(.ask, for: $0.project) }),
            ("Always deny", .ask, .alwaysDeny, { $0.permissions.choose(.alwaysDeny, for: $0.project) }),
            ("reset", .ask, .ask, { $0.permissions.resetAll() }),
        ]
        for vendor in AgentVendor.allCases {
            for starting in [false, true] {
                for (name, allowed, after, change) in changes {
                    let run = try Run(vendor, choice: allowed, startup: """
                    START = count('starts')
                    if START == 2 and \(starting ? "True" : "False"):
                        note('working')
                        time.sleep(60)
                    """, claude: """
                    \(Sandbox.python)
                    if START == 1:
                        request_permission('Download a data set')
                        reject()
                    elif START == 2:
                        note('connected: ' + str(connect('files.example')))
                        commands(note)
                        note('working')
                    else:
                        note(REQUEST)
                        note('connected: ' + str(connect('files.example')))
                        note('allowed: ' + str(request_permission('Download it again')['allowed']))
                        note('connected: ' + str(connect('files.example')))
                        finish()
                    """, codex: """
                    \(Sandbox.python.replacingOccurrences(of: "\n", with: "\n    "))
                    network, start = params['sandboxPolicy']['networkAccess'], os.path.getsize(os.path.join(ROOT, 'starts'))
                    if start == 1:
                        if network: reject()
                        else: request_permission('Download a data set')
                        return
                    if start == 2:
                        log('connected: ' + str(network))
                        commands(log)
                        log('working')
                        return
                    if not os.path.exists('asked'):
                        open('asked', 'w').close()
                        log(params['input'][0]['text'])
                        log('connected: ' + str(network))
                        allowed = request_permission('Download it again')['allowed']
                        log('allowed: ' + str(allowed))
                        if allowed: return
                    log('connected: ' + str(network))
                    answer()
                    """)
                    defer { run.close() }
                    let place = "\(vendor.rawValue), \(name), \(starting ? "starting" : "working")"
                    let task = run.generate()
                    if allowed == .ask {
                        try await run.waitUntil("LAD asks") { run.presenter.prompts.count == 1 }
                        run.presenter.respond(0, .decision(allowed: true, remember: false))
                    }
                    try await run.waitUntil("the correction runs") { try run.notes().last == "working" }
                    if !starting { XCTAssertEqual(try run.notes().first, "connected: True", place) }
                    let commands = try run.notes().compactMap { $0.hasPrefix("pid ") ? pid_t($0.dropFirst(4)) : nil }
                    XCTAssertEqual(commands.filter { kill($0, 0) == 0 }.count, starting ? 0 : 3, place)

                    let shown = run.presenter.prompts.count
                    change(run)
                    XCTAssertTrue(run.permissions.accesses.isEmpty, place)
                    try await run.waitUntil("its commands end") { commands.allSatisfy { kill($0, 0) != 0 } }
                    if after == .ask {
                        try await run.waitUntil("LAD asks again") { run.presenter.prompts.count == shown + 1 }
                        run.presenter.respond(shown, .decision(allowed: true, remember: false))
                    }
                    try await task.value
                    let word = after == .ask ? "True" : "False"
                    let notes = try XCTUnwrap(try run.notes().split(separator: "working").last).filter { $0 != "interrupted" }
                    let correction = "LAD could not accept your final response: "
                    XCTAssertTrue(notes[0].hasPrefix(starting ? correction : CodexService.revocationNotice), "\(place): \(notes[0])")
                    XCTAssertTrue(notes[0].contains(CodexService.revocationNotice), "\(place): \(notes[0])")
                    XCTAssertEqual(Array(notes.dropFirst()), ["connected: False", "allowed: \(word)", "connected: \(word)"], place)
                    XCTAssertEqual(run.lifecycle.map(\.title), ["Network access enabled", "Network access turned off"] + (after == .ask ? ["Network access enabled"] : []), place)
                }
            }
        }
    }

    /// Another design's request does not get what was allowed for this one,
    /// and that design's choice does not take it from this one.
    func testAllowedAccessIsOfItsOwnDesignAlone() async throws {
        for vendor in AgentVendor.allCases {
            let run = try Run(vendor, choice: .ask, claude: """
            if LAUNCH == 1: request_permission('Install gmsh')
            note('connected: ' + str(connect('files.example')))
            while not (ROOT / 'go').exists(): time.sleep(0.01)
            note('connected: ' + str(connect('others.example')))
            finish()
            """, codex: """
            if count('turns') == 1:
                request_permission('Install gmsh')
                return
            log('connected: ' + str(params['sandboxPolicy']['networkAccess']))
            while not os.path.exists(os.path.join(ROOT, 'go')): time.sleep(0.01)
            log('connected: ' + str(params['sandboxPolicy']['networkAccess']))
            answer()
            """)
            defer { run.close() }
            let other = try Run(vendor, choice: .ask, beside: run, claude: "note('connected: ' + str(connect('files.example'))); finish()",
                                codex: "log('connected: ' + str(params['sandboxPolicy']['networkAccess'])); answer()")
            defer { other.close() }
            let task = run.generate()
            try await run.waitUntil("LAD asks") { run.presenter.prompts.count == 1 }
            run.presenter.respond(0, .decision(allowed: true, remember: false))
            try await run.waitUntil("the agent connects") { try run.notes() == ["connected: True"] }
            try await other.generate().value
            XCTAssertEqual(try other.notes(), ["connected: False"], vendor.rawValue)
            run.permissions.choose(.alwaysDeny, for: other.project)
            XCTAssertEqual(run.permissions.accesses.count, 1, vendor.rawValue)
            try run.signal("go")
            try await task.value
            XCTAssertEqual(try run.notes(), ["connected: True", "connected: True"], vendor.rawValue)
        }
    }

    /// LAD builds the design between the agent's response and its repair, and
    /// the user can take permission back then, too.
    func testAllowedAccessTakenBackBetweenTheAgentsTasksStaysOff() async throws {
        for vendor in AgentVendor.allCases {
            let run = try Run(vendor, choice: .ask, claude: """
            if LAUNCH == 1: request_permission('Install gmsh')
            else: note(REQUEST)
            note('connected: ' + str(connect('files.example')))
            finish()
            """, codex: """
            turn = count('turns')
            if turn == 1:
                request_permission('Install gmsh')
                return
            if turn > 2: log(params['input'][0]['text'])
            log('connected: ' + str(params['sandboxPolicy']['networkAccess']))
            answer()
            """)
            defer { run.close() }
            let access = AgentNetworkAccess()
            let task = run.generate(access)
            try await run.waitUntil("LAD asks") { run.presenter.prompts.count == 1 }
            run.presenter.respond(0, .decision(allowed: true, remember: false))
            try await task.value
            XCTAssertEqual(try run.notes(), ["connected: True"], vendor.rawValue)
            XCTAssertTrue(run.permissions.canReset, vendor.rawValue)
            run.permissions.resetAll()
            XCTAssertFalse(access.isOn, vendor.rawValue)
            try await run.generate(access).value
            let notes = try run.notes()
            XCTAssertTrue(notes[1].hasSuffix(CodexService.revocationNotice), "\(vendor.rawValue): \(notes[1])")
            XCTAssertFalse(notes[1].contains("NETWORK ACCESS: on"), vendor.rawValue)
            XCTAssertEqual(notes.last, "connected: False", vendor.rawValue)
            XCTAssertEqual(run.lifecycle.map(\.title), ["Network access enabled", "Network access turned off"], vendor.rawValue)
            access.end()
        }
    }

    /// An external agent works on the same design with permissions of its own.
    func testAnExternalAgentNeitherGetsNorGivesNorEndsAccess() async throws {
        for vendor in AgentVendor.allCases {
            let run = try Run(vendor, choice: .ask, claude: """
            def wait(name):
                while not (ROOT / name).exists(): time.sleep(0.01)
            wait('external allowed')
            note('connected: ' + str(connect('files.example')))
            request_permission('Install gmsh')
            note('connected: ' + str(connect('files.example')))
            wait('external ended')
            note('connected: ' + str(connect('others.example')))
            finish()
            """, codex: """
            def wait(name):
                while not os.path.exists(os.path.join(ROOT, name)): time.sleep(0.01)
            network = params['sandboxPolicy']['networkAccess']
            wait('external allowed')
            log('connected: ' + str(network))
            if not network:
                request_permission('Install gmsh')
                return
            wait('external ended')
            log('connected: ' + str(network))
            answer()
            """)
            defer { run.close() }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-External-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: folder) }
            let external = try CADAgentTools(directory: folder, python: "/usr/bin/true", threads: 1, current: nil, currentPreview: nil,
                                             engine: EngineService(), permissionController: run.permissions, permissionProject: run.project)
            func ask(_ prompt: Int) async throws -> String {
                let answer = Task { try await external.handle(name: "lad_request_permission", arguments: ["operation": "Install a helper", "reason": "Needed"]) }
                try await run.waitUntil("LAD asks for the external agent") { run.presenter.prompts.count == prompt + 1 }
                XCTAssertNil(run.presenter.prompts[prompt].consequence, vendor.rawValue)
                run.presenter.respond(prompt, .decision(allowed: true, remember: false))
                return String(decoding: try JSONSerialization.data(withJSONObject: try await answer.value.metadata), as: UTF8.self)
            }
            let task = run.generate()
            var answer = try await ask(0)
            XCTAssertFalse(answer.contains("networkAccess"), vendor.rawValue)
            XCTAssertTrue(run.permissions.accesses.isEmpty, vendor.rawValue)
            try run.signal("external allowed")
            try await run.waitUntil("LAD asks") { run.presenter.prompts.count == 2 }
            run.presenter.respond(1, .decision(allowed: true, remember: false))
            try await run.waitUntil("the agent connects") { try run.notes().last == "connected: True" }
            answer = try await ask(2)
            XCTAssertFalse(answer.contains("networkAccess"), vendor.rawValue)
            external.cancel()
            XCTAssertEqual(run.permissions.accesses.count, 1, vendor.rawValue)
            try run.signal("external ended")
            try await task.value
            XCTAssertEqual(try run.notes(), ["connected: False", "connected: True", "connected: True"], vendor.rawValue)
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
        let other = AgentPermissionProject()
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
        XCTAssertFalse(run.permissions.accesses.values.contains { $0.project === run.project })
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
        let presenter: Presenter
        let permissions: AgentPermissionController
        let project = AgentPermissionProject()
        private let vendor: AgentVendor
        private let claude: FakeClaude?
        private let codex: AppServerFixture?
        private let activity = ActivityCapture()
        /// Claude Code's stand-in also asks about each connection, as the real one does.
        var lifecycle: [ProjectActivityEvent] { activity.latest.filter { ["Network access enabled", "Network access turned off"].contains($0.title) } }

        /// `startup` runs before the agent has its request. `beside` is another open design.
        init(_ vendor: AgentVendor, choice: AgentPermissionPolicy, beside other: Run? = nil, startup: String = "pass",
             claude scenario: String, codex onTurn: String) throws {
            self.vendor = vendor
            name = "\(vendor.rawValue), \(choice.title)"
            presenter = other?.presenter ?? Presenter()
            permissions = other?.permissions ?? AgentPermissionController(presenter: presenter)
            permissions.choose(choice, for: project)
            // An answer LAD cannot accept, and a session that takes no more.
            claude = vendor == .claude ? try FakeClaude(startup: Self.count + startup, scenario: """
            def reject(): finish(' ')
            def fill():
                send({'type': 'assistant', 'uuid': str(uuid.uuid4()), 'error': 'invalid_request', 'api_error': 'prompt_too_long',
                      'message': {'content': [{'type': 'text', 'text': 'Prompt is too long'}]}})
                send({'type': 'result', 'subtype': 'success', 'is_error': True, 'result': 'Prompt is too long', 'num_turns': 1})

            """ + scenario) : nil
            codex = vendor == .codex ? try AppServerFixture(onThread: Self.count + startup.replacingOccurrences(of: "note(", with: "log("), onTurn: Self.count + """
            def answer(): finish({'status': 'message', 'message': 'Done.', 'model': None})
            def reject(): finish({'status': 'message', 'message': ' ', 'model': None})
            def fill(): note('turn/completed', {'turn': {'id': 'turn-1', 'status': 'failed', 'items': [],
                             'error': {'message': 'The context window is full.', 'codexErrorInfo': 'contextWindowExceeded'}}})

            """ + onTurn, onInterrupt: """
            reply(rpc, {})
            note('turn/completed', {'turn': {'id': 'turn-1', 'status': 'interrupted', 'items': []}})
            """, configuration: ["mcp_servers": ["mine": ["command": "/usr/bin/true"]], "web_search": "live"]) : nil
        }

        /// Counts over all processes of the stand-in.
        private static let count = """
        def count(name):
            path = os.path.join(ROOT, name)
            with open(path, 'a') as file: file.write('x')
            return os.path.getsize(path)

        """

        /// An app with the stand-in as its agent.
        func state(savingIn folder: URL) throws -> AppState {
            let preferences = TestPreferences(codex: codex?.executable.path)
            if let claude { preferences.defaults.set(claude.executable.path, forKey: ClaudeExecutable.preferenceKey) }
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: folder), defaults: preferences.defaults,
                                 permissionController: permissions)
            state.newProject()
            state.selectAgentVendor(vendor)
            return state
        }

        /// Tells the stand-in, by a file next to it.
        func signal(_ name: String) throws {
            try Data().write(to: XCTUnwrap(claude?.directory ?? codex?.directory).appendingPathComponent(name))
        }

        func close() {
            service.endConversation()
            claude?.remove(); codex?.remove()
        }

        func generate(_ access: AgentNetworkAccess? = nil) -> Task<Void, Error> {
            Task {
                let result = try await service.generate(vendor: vendor, prompt: "Design a bracket", current: nil, history: [],
                    executable: try XCTUnwrap(claude?.executable ?? codex?.executable).path, model: "", onProgress: { _ in },
                    onActivity: { [activity] in activity.append($0) }, python: "/usr/bin/true", permissionController: permissions, permissionProject: project,
                    networkAccess: access)
                XCTAssertEqual(result, .response("Done."))
            }
        }

        func notes() throws -> [String] { try claude?.notes() ?? codex?.notes() ?? [] }
        func forgetNotes() throws {
            let folder = try XCTUnwrap(claude?.directory ?? codex?.directory)
            try FileManager.default.removeItem(at: folder.appendingPathComponent("notes.jsonl"))
        }

        func waitUntil(_ what: String, for seconds: Int = 20, _ condition: () throws -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(seconds)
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
