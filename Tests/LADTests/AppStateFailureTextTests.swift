import Foundation
import XCTest
@testable import LAD

/// What went wrong is told in the user's words in the conversation, the alert
/// and LAD's own entries of Tool Activity, and in the agent's words in its
/// requests, with both agents.
final class AppStateFailureTextTests: XCTestCase {
    private static let printingParts = "The 3D printing version of this design has different parts. It must keep the same parts as the design."
    private static let printingInstructions = "The lad.print = True build must produce the same physical parts as the ordinary build: identical lad_id values"

    /// A line of the conversation file staged for the agent.
    private struct Line: Decodable { let role, content: String }

    @MainActor
    func testAPrintingVersionWithOtherPartsIsExplainedToTheUserAndToTheAgent() async throws {
        for vendor in AgentVendor.allCases {
            let fixture = try FailureTextFixture(vendor, turns: ["ready(build(['base'], fails=True))", "ready(build(['base'], fails=True))",
                                                                 "answer('It had an extra part.')", """
                                                                 (pathlib.Path(__file__).parent/'conversation.jsonl').write_bytes(pathlib.Path('context/conversation.jsonl').read_bytes())
                                                                 answer('Nothing.')
                                                                 """])
            defer { fixture.remove() }
            let state = fixture.state()
            try await fixture.run("Make a box.", in: state)
            XCTAssertEqual(fixture.statuses(of: state), [
                "CAD validation failed: \(Self.printingParts)\nRepairing the design (one attempt).",
                "Design could not be completed: \(Self.printingParts)",
            ], "\(vendor)")
            XCTAssertEqual(state.error, Self.printingParts, "\(vendor)")
            XCTAssertEqual(state.queuePauseReason, Self.printingParts, "\(vendor)")
            fixture.assertNoAgentTerms(in: state)
            let repair = try fixture.request(1)
            XCTAssertTrue(repair.contains("CAD validation error: \(Self.printingInstructions)"), "\(vendor): \(repair)")
            XCTAssertTrue(repair.contains("The design has 1 solids and its lad.print version has 2. Added lad_id values: extra."), "\(vendor): \(repair)")

            try await fixture.run("What happened?", in: state)
            let next = try fixture.request(2)
            XCTAssertTrue(next.contains("SYSTEM: Design could not be completed: \(Self.printingInstructions)"), "\(vendor): \(next)")
            XCTAssertTrue(next.contains("Added lad_id values: extra."), "\(vendor): \(next)")

            // The saved design keeps it for the agent of a later session.
            await state.prepareToQuit()
            let saved = try ProjectStore.read(from: XCTUnwrap(state.projectURL))
            XCTAssertEqual(saved.messages, state.messages, "\(vendor)")
            try await fixture.run("And now?", in: state)
            let conversation = try String(contentsOf: fixture.directory.appendingPathComponent("conversation.jsonl"), encoding: .utf8)
                .split(separator: "\n").map { try JSONDecoder().decode(Line.self, from: Data($0.utf8)) }.filter { $0.role == "system" }
            XCTAssertEqual(conversation.count, 2, "\(vendor)")
            for (line, start) in zip(conversation, ["CAD validation failed: ", "Design could not be completed: "]) {
                XCTAssertTrue(line.content.hasPrefix(start + Self.printingInstructions), "\(vendor): \(line.content)")
            }
            await state.prepareToQuit()
        }
    }

    /// The agent never built the printing version, so LAD's build is the first.
    @MainActor
    func testAPrintingVersionThatCannotBeBuiltIsExplainedToTheUserAndToTheAgent() async throws {
        let cases = [
            ("metadata={'lad_id':'base'}", "Two parts have the same ID: 'base'.", "Assembly metadata lad_id must be unique: 'base'."),
            ("metadata={'lad_id':' '}", "A part's ID is not valid.", "Assembly metadata lad_id must be a nonempty string."),
            ("metadata={'lad_id':'lid','lad_print_down':(0,0,0)}", "A part's 3D printing direction is not valid.",
             "Assembly metadata lad_print_down must be a nonzero direction."),
            ("metadata={'lad_id':'lid','lad_print_down':(0,1)}", "A part's 3D printing direction is not valid.",
             "The assembly metadata lad_print_down must be a list of 3 numbers, not 2."),
            // The program's own error is the same for both.
            ("metadata={'lad_id':missing}", "Python design at line 4: NameError: name 'missing' is not defined",
             "Python design at line 4: NameError: name 'missing' is not defined"),
        ]
        for (part, shown, instructions) in cases {
            let fixture = try FailureTextFixture(.codex, turns: ["""
            pathlib.Path('print.py').write_text('''result=cq.Assembly()
            result.add(cq.Workplane('XY').box(4,4,4), name='base', metadata={'lad_id':'base'})
            if lad.print:
                result.add(cq.Workplane('XY').box(4,4,4).translate((10,0,0)), name='lid', \(part))
            ''')
            ready(call('lad_build', {'programPath':'print.py'})['artifactID'])
            """, "ready(build(['base']))"])
            defer { fixture.remove() }
            let state = fixture.state()
            try await fixture.run("Make a box.", in: state)
            XCTAssertNil(state.error)
            XCTAssertEqual(fixture.statuses(of: state).first,
                           "CAD validation failed: The 3D printing version of this design failed: \(shown)\nRepairing the design (one attempt).")
            fixture.assertNoAgentTerms(in: state)
            let repair = try fixture.request(1)
            XCTAssertTrue(repair.contains("CAD validation error: The lad.print = True build failed: \(instructions)"), repair)
            await state.prepareToQuit()
        }
    }

    @MainActor
    func testABuildTheAgentAsksForKeepsItsWholeError() async throws {
        let fixture = try FailureTextFixture(.codex, turns: ["""
        pathlib.Path('ids.py').write_text('''result=cq.Assembly()
        for x in (0,10): result.add(cq.Workplane('XY').box(4,4,4).translate((x,0,0)), name=f'part {x}', metadata={'lad_id':'base'})
        ''')
        try: call('lad_build', {'programPath':'ids.py'})
        except AssertionError as error: answer(error.args[0]['content'][0]['text'])
        """])
        defer { fixture.remove() }
        let state = fixture.state()
        try await fixture.run("Make a box.", in: state)
        XCTAssertEqual(state.messages.last?.content, "The CAD engine could not build this design.\n\nLAD CAD engine: Assembly metadata lad_id must be unique: 'base'.")
        await state.prepareToQuit()
    }

    @MainActor
    func testADesignLADCannotTakeIsExplainedToTheUserAndToTheAgent() async throws {
        let shown = "The agent returned a design that it did not build."
        for vendor in AgentVendor.allCases {
            let fixture = try FailureTextFixture(vendor, turns: ["ready('not-a-build')", "ready('still-not-a-build')", "answer('It was not built.')"])
            defer { fixture.remove() }
            let state = fixture.state()
            try await fixture.run("Make a box.", in: state)
            XCTAssertEqual(fixture.statuses(of: state), ["Design could not be completed: \(shown)"], "\(vendor)")
            XCTAssertEqual(state.error, shown, "\(vendor)")
            let event = try XCTUnwrap(state.taskAudits.flatMap(\.events).first { $0.title == "Response not accepted" })
            XCTAssertEqual(event.output, "\(shown)\n\nThe agent was asked to correct its response.", "\(vendor)")
            fixture.assertNoAgentTerms(in: state)
            let correction = try fixture.request(1)
            XCTAssertTrue(correction.hasPrefix("LAD could not accept your final response: This task has no build ‘not-a-build’. Build and validate"),
                          "\(vendor): \(correction)")

            try await fixture.run("What happened?", in: state)
            let next = try fixture.request(2)
            XCTAssertTrue(next.contains("""
            SYSTEM: Design could not be completed: Received an unreadable CAD design. This task has no build ‘still-not-a-build’. Build and validate
            """), "\(vendor): \(next)")
            await state.prepareToQuit()
        }
    }

    @MainActor
    func testEachReasonNotToTakeAResponseHasATextForTheUser() async throws {
        let program = "result=cq.Workplane('XY').box(4,4,4 if lad.print else 5)\\n"
        let cases = [
            ("ready(call('lad_build', {'programPath':'box.py','print':True})['artifactID'])",
             "The agent returned the 3D printing version instead of the design.", "Commit the program's ordinary build"),
            ("ready(call('lad_build', {'programPath':'box.py','versionID':call('lad_versions', {})['items'][0]['versionID']})['artifactID'])",
             "The agent returned a saved version instead of a new design.", "Historical builds use read-only saved input bindings."),
            ("answer(' ')", "The agent’s answer was empty.", "A conversational response must include a message"),
            ("respond({'status':'message','message':'Here it is.','model':{'artifactID':'a','title':'Box','summary':'A box.','reorganizePartIDs':[]}})",
             "The agent returned an answer and a design at once.", "A conversational response must not contain a replacement design."),
        ]
        let prepare = "pathlib.Path('box.py').write_text(\"\(program)\")\n"
        let fixture = try FailureTextFixture(.codex, turns: ["ready(build(['base']))"] + cases.flatMap { [prepare + $0.0, "answer('Never mind.')"] })
        defer { fixture.remove() }
        let state = fixture.state()
        try await fixture.run("Make a box.", in: state)
        XCTAssertEqual(state.revisions.count, 1)
        for (index, (_, shown, instructions)) in cases.enumerated() {
            try await fixture.run("Change it.", in: state)
            XCTAssertNil(state.error, shown)
            let events = state.taskAudits.last?.events.filter { $0.title == "Response not accepted" }.map(\.output)
            XCTAssertEqual(events, ["\(shown)\n\nThe agent was asked to correct its response."])
            let correction = try fixture.request(2 + index * 2)
            XCTAssertTrue(correction.hasPrefix("LAD could not accept your final response: \(instructions)"), correction)
        }
        fixture.assertNoAgentTerms(in: state)
        await state.prepareToQuit()
    }
}

/// Turns of an agent, each a Python scenario using LAD's tools.
private struct FailureTextFixture {
    let vendor: AgentVendor
    let directory: URL
    let codex: FakeCodex?
    let claude: FakeClaude?
    let preferences: TestPreferences

    init(_ vendor: AgentVendor, turns: [String]) throws {
        self.vendor = vendor
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-FailureText-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        for (index, turn) in turns.enumerated() {
            try Data((AgentScenario.tools + Self.responses + turn + "\n").utf8).write(to: directory.appendingPathComponent("turn-\(index).py"))
        }
        switch vendor {
        case .codex:
            claude = nil
            codex = try FakeCodex(body: """
            n=$(cat '\(directory.path)/turns' 2>/dev/null || echo 0); echo $((n+1)) > '\(directory.path)/turns'
            cp "$(dirname "$0")/request.txt" "\(directory.path)/request-$n.txt"
            python3 "\(directory.path)/turn-$n.py" > "$output"
            """, resumable: true)
            preferences = TestPreferences(codex: codex?.executable.path)
        case .claude:
            codex = nil
            claude = try FakeClaude(scenario: """
            import subprocess
            text = subprocess.run([sys.executable, f'\(directory.path)/turn-{LAUNCH-1}.py'], stdout=subprocess.PIPE, check=True).stdout.decode()
            send({'type': 'result', 'subtype': 'success', 'is_error': False, 'result': text, 'structured_output': json.loads(text), 'num_turns': 2})
            """)
            preferences = TestPreferences()
            preferences.defaults.set(claude?.executable.path, forKey: ClaudeExecutable.preferenceKey)
        }
    }

    @MainActor
    func state() -> AppState {
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory.appendingPathComponent("autosaves")),
                             defaults: preferences.defaults)
        state.newProject()
        state.selectAgentVendor(vendor)
        return state
    }

    @MainActor
    func run(_ request: String, in state: AppState) async throws {
        state.prompt = request; state.submit()
        let deadline = ContinuousClock.now + .seconds(180)
        while state.isWorking {
            guard ContinuousClock.now < deadline else { throw LADError.message("\(vendor) timed out: \(state.messages.map(\.content))") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func request(_ turn: Int) throws -> String {
        if let claude { return try claude.requests()[turn] }
        return try String(contentsOf: directory.appendingPathComponent("request-\(turn).txt"), encoding: .utf8)
    }

    @MainActor
    func statuses(of state: AppState) -> [String] { state.messages.filter { $0.role == "system" }.map(\.content) }

    /// Tool Activity shows the agent's own calls as they are; the rest is LAD's.
    @MainActor
    func assertNoAgentTerms(in state: AppState, line: UInt = #line) {
        let events = state.taskAudits.flatMap(\.events).filter { ["validation", "diagnostic", "lifecycle"].contains($0.category) }
        XCTAssertFalse(events.isEmpty, line: line)
        for text in state.messages.map(\.content) + events.flatMap({ [$0.title, $0.output ?? ""] }) + [state.error, state.queuePauseReason].compactMap({ $0 }) {
            XCTAssertNil(text.firstMatch(of: #/\blad[._]\w|artifactID|programPath|versionID/#), "\(vendor): \(text)", line: line)
        }
    }

    func remove() {
        codex?.remove(); claude?.remove()
        try? FileManager.default.removeItem(at: directory)
    }

    private static let responses = """
    def respond(value): print(json.dumps(value))
    def ready(design): respond({'status':'ready','message':'','model':{'artifactID':design,'title':'Box','summary':'A box.','reorganizePartIDs':[]}})
    def answer(text): respond({'status':'message','message':text,'model':None})

    """
}
