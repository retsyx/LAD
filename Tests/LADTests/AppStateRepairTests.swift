import Foundation
import XCTest
@testable import LAD

/// A design that fails LAD's final checks is repaired once, by a turn that
/// starts from the rejected design. These tests cover what that turn keeps of
/// the work staged on the rejected design, and what LAD tells its agent.
final class AppStateRepairTests: XCTestCase {
    private static let red = PartColor(red: 0.9, green: 0.1, blue: 0.1)
    private static let green = PartColor(red: 0.1, green: 0.9, blue: 0.1)

    @MainActor
    func testARepairKeepsTheColorsAndMaterialsOfThePartsThatRemain() async throws {
        let fixture = try RepairFixture(first: """
        design=build(['base','lid','clip'], fails=True)
        call('lad_set_part_colors', {'artifactID':design,'changes':[color('base',RED), color('lid',RED), color('clip',RED)]})
        call('lad_set_part_materials', {'artifactID':design,'materials':[{'name':'Alloy X','density':7.5},{'name':'Alloy Y','density':3.5}],
             'changes':[material('base','Alloy X'), material('lid','ABS'), material('clip','ABS')]})
        call('lad_demonstrate', {'artifactID':design,'id':'open','title':'Opening the lid','steps':[{'caption':'The lid lifts.'}]})
        ready(design)
        """, repair: """
        design=build(['base','lid','knob'])
        call('lad_set_part_colors', {'artifactID':design,'changes':[color('lid',GREEN)]})
        call('lad_set_part_materials', {'artifactID':design,'changes':[material('lid','PLA')]})
        ready(design)
        """)
        defer { fixture.remove() }
        let state = try await fixture.run()
        defer { await state.prepareToQuit() }

        XCTAssertNil(state.error)
        XCTAssertEqual(state.revisions.count, 1)
        let revision = try XCTUnwrap(state.revisions.last)
        XCTAssertEqual(Set(PartMaterialState.physicalIDs(in: try XCTUnwrap(revision.partLayout?.nodes))), ["base", "lid", "knob"])
        XCTAssertEqual(revision.partColors?["base"], Self.red, "A color staged on the rejected design stays with its part.")
        XCTAssertEqual(revision.partColors?["lid"], Self.green, "The repair's own color wins.")
        XCTAssertEqual(revision.partColors?["knob"], PartColorState.defaultFinish)
        XCTAssertNil(revision.partColors?["clip"], "The repaired design has no such part.")
        XCTAssertEqual(revision.partMaterials?.mapValues(\.name), ["base": "Alloy X", "lid": "PLA"])
        XCTAssertEqual(Set(state.projectMaterials.map(\.name)), ["Alloy X", "Alloy Y"], "Defined materials are kept whether assigned or not.")
        XCTAssertNil(state.messages.last?.demonstrations, "The demonstration was made for the rejected geometry.")

        let request = try fixture.request(1)
        XCTAssertTrue(request.contains("""
        kept what you staged on the rejected design for these part IDs. It applies to the parts with the same IDs in every design you build now, until you stage something else for them:
        - part colors: ["base","clip","lid"]
        - part materials: ["base","clip","lid"]

        LAD also kept, for your response:
        - materials you defined: ["Alloy X","Alloy Y"]

        LAD did not keep these, because they were made for the rejected geometry. Your response includes them only if you stage them again:
        - demonstrations: ["Opening the lid"]
        """), request)
        XCTAssertFalse(request.contains("Workplane"), "A request never contains a program.")
        await state.prepareToQuit()
        XCTAssertEqual(try ProjectStore.read(from: XCTUnwrap(state.projectURL)).revisions.last?.partColors, revision.partColors)
    }

    @MainActor
    func testARepairSeesTheKeptColorsOnItsBuildsWhateverItStagesOnTheCurrentDesign() async throws {
        let fixture = try RepairFixture(first: """
        ready(build(['base']))
        """, second: """
        design=build(['base','lid'], fails=True)
        call('lad_set_part_colors', {'artifactID':design,'changes':[color('lid',RED)]})
        ready(design)
        """, repair: """
        call('lad_set_part_colors', {'artifactID':'current','changes':[color('base',GREEN)]})
        design=build(['base','lid'])
        note(call('lad_get_part_colors', {'artifactID':design})['items'])
        ready(design)
        """)
        defer { fixture.remove() }
        let state = try await fixture.run(requests: ["Make a box.", "Add a red lid."])
        defer { await state.prepareToQuit() }

        XCTAssertNil(state.error)
        XCTAssertEqual(state.revisions.count, 2)
        let colors = try fixture.notes().compactMap { item -> (String, PartColor)? in
            guard let id = item["partID"] as? String, let color = item["color"] else { return nil }
            return (id, try JSONDecoder().decode(PartColor.self, from: JSONSerialization.data(withJSONObject: color)))
        }
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: colors), ["base": Self.green, "lid": Self.red],
                       "The repair's agent sees and renders the colors LAD will save.")
        XCTAssertEqual(state.revisions.last?.partColors, ["base": Self.green, "lid": Self.red])
    }

    @MainActor
    func testARepairThatOnlyAnswersLeavesThePreviousVersionAsItWas() async throws {
        let fixture = try RepairFixture(first: """
        ready(build(['base','lid']))
        """, second: """
        design=build(['base','lid','clip'], fails=True)
        call('lad_set_part_colors', {'artifactID':design,'changes':[color('base',RED), color('clip',RED)]})
        call('lad_set_part_materials', {'artifactID':design,'changes':[material('base','ABS'), material('clip','ABS')]})
        ready(design)
        """, repair: """
        call('lad_set_part_colors', {'artifactID':'current','changes':[color('lid',GREEN)]})
        answer('The clip cannot be made that thin.')
        """)
        defer { fixture.remove() }
        let state = try await fixture.run(requests: ["Make a box.", "Add a red clip."])
        defer { await state.prepareToQuit() }

        XCTAssertNil(state.error, "What was staged on the rejected design must not lose the answer.")
        XCTAssertEqual(state.messages.last?.content, "The clip cannot be made that thin.")
        XCTAssertEqual(state.revisions.count, 1)
        XCTAssertEqual(state.revisions.last?.partColors, ["base": PartColorState.defaultFinish, "lid": PartColorState.defaultFinish])
        XCTAssertNil(state.revisions.last?.partMaterials)
    }

    @MainActor
    func testARepairsScreenshotShowsTheVersionTheRequestWasMadeOn() async throws {
        let fixture = try RepairFixture(first: """
        ready(build(['base']))
        """, second: """
        ready(build(['base','lid'], fails=True))
        """, repair: """
        view=json.loads(pathlib.Path('context/request-view.json').read_text())['requestView']['id']
        shown=call('lad_screenshot', {'requestView':view})
        note(call('lad_inspect', {'artifactID':shown['artifactID'],'kind':'parts'})['items'])
        ready(build(['base','lid']))
        """)
        defer { fixture.remove() }
        let state = try await fixture.run(requests: ["Make a box.", "Add a lid."])
        defer { await state.prepareToQuit() }

        XCTAssertNil(state.error)
        XCTAssertEqual(try fixture.notes().count, 1, "The user saw the design without the rejected lid.")
    }

    @MainActor
    func testARepairRequestSaysNothingAboutWorkThatWasNotStaged() async throws {
        let fixture = try RepairFixture(first: "ready(build(['base'], fails=True))", repair: "ready(build(['base']))")
        defer { fixture.remove() }
        let state = try await fixture.run()
        defer { await state.prepareToQuit() }

        XCTAssertNil(state.error)
        let request = try fixture.request(1)
        XCTAssertTrue(request.contains("Repair the current design"), request)
        XCTAssertFalse(request.contains("staged"), request)
        XCTAssertTrue(request.hasSuffix("return the complete replacement design."), request)
    }

    /// Building the design's own version never reaches the import.
    @MainActor
    func testAModuleOnlyThePrintingVersionMissesIsRepaired() async throws {
        let fixture = try RepairFixture(first: """
        pathlib.Path('print.py').write_text("result=cq.Workplane('XY').box(4,4,4)\\nif lad.print:\\n    import trimesh\\n")
        ready(call('lad_build', {'programPath':'print.py'})['artifactID'])
        """, repair: "ready(build(['base']))")
        defer { fixture.remove() }
        let state = try await fixture.run()
        defer { await state.prepareToQuit() }

        XCTAssertNil(state.error)
        XCTAssertEqual(state.revisions.count, 1)
        let request = try fixture.request(1)
        XCTAssertTrue(request.contains("Python design at line 3: ModuleNotFoundError: No module named 'trimesh'"), request)
    }

    func testTheKeptPartsOfALargeDesignLeaveRoomForTheRequest() {
        let changes = (0..<4_096).map { CADPartColorChange(partID: "part-\($0)", color: Self.red) }
        let text = CodexService.stagedWork(colors: changes, materials: CADPartMaterialPatch(), images: [], demonstrations: [])
        XCTAssertTrue(text.contains(#""part-99"] and 3996 more"#), text)
        XCTAssertFalse(text.contains("part-100") || text.contains("materials") || text.contains("did not keep"), text)
    }
}

/// Codex turns, each a Python scenario using LAD's tools.
private struct RepairFixture {
    let codex: FakeCodex
    let directory: URL
    let preferences: TestPreferences

    init(first: String, second: String? = nil, repair: String) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-Repair-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let turns = [first, second, repair].compactMap { $0 }
        for (index, turn) in turns.enumerated() {
            try Data((Self.prelude + turn + "\n").utf8).write(to: directory.appendingPathComponent("turn-\(index).py"))
        }
        codex = try FakeCodex(body: """
        n=$(cat '\(directory.path)/turns' 2>/dev/null || echo 0); echo $((n+1)) > '\(directory.path)/turns'
        cp "$(dirname "$0")/request.txt" "\(directory.path)/request-$n.txt"
        LAD_TEST_NOTES='\(directory.path)/notes.json' python3 "\(directory.path)/turn-$n.py"
        """, resumable: true)
        preferences = TestPreferences(codex: codex.executable.path)
    }

    @MainActor
    func run(requests: [String] = ["Make a box."]) async throws -> AppState {
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory.appendingPathComponent("autosaves")),
                             defaults: preferences.defaults)
        state.newProject()
        for request in requests {
            state.prompt = request
            state.submit()
            let deadline = ContinuousClock.now + .seconds(180)
            while state.isWorking, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertFalse(state.isWorking)
        }
        XCTAssertTrue(state.messages.contains { $0.role == "system" && $0.content.hasPrefix("CAD validation failed") },
                      "The design is repaired: \(state.messages.map(\.content))")
        return state
    }

    func request(_ turn: Int) throws -> String {
        try String(contentsOf: directory.appendingPathComponent("request-\(turn).txt"), encoding: .utf8)
            .trimmingCharacters(in: .newlines)
    }

    func notes() throws -> [[String: Any]] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("notes.json"))) as? [[String: Any]])
    }

    func remove() {
        codex.remove()
        try? FileManager.default.removeItem(at: directory)
    }

    private static let prelude = AgentScenario.tools + """
    def note(value): pathlib.Path(os.environ['LAD_TEST_NOTES']).write_text(json.dumps(value))
    def respond(value): pathlib.Path(os.environ['output']).write_text(json.dumps(value))
    def ready(design): respond({'status':'ready','message':'','model':{'artifactID':design,'title':'Box','summary':'A box.','reorganizePartIDs':[]}})
    def answer(text): respond({'status':'message','message':text,'model':None})

    """
}
