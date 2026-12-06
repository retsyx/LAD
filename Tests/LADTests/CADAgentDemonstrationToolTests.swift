import AppKit
import XCTest
@testable import LAD

/// lad_demonstrate validates and resolves a demonstration once, when the
/// agent stages it, reports each step, draws one frame per step, and hands
/// the right staged demonstration to a successful response.
final class CADAgentDemonstrationToolTests: XCTestCase {
    @MainActor
    func testStagingResolvesReportsAndDrawsOneFramePerStep() async throws {
        let fixture = try DemonstrationToolFixture()
        defer { fixture.remove() }
        let tools = try fixture.tools()
        let caption = "The lid rides on the base."
        let result = try await tools.handle(name: "lad_demonstrate", arguments: [
            "title": "How the lid slides",
            "steps": [
                ["highlight": [["label": "Lid", "parts": ["lid"]],
                               ["parts": ["gone"], "features": [["kind": "face", "solidIndex": 1, "localIndex": 9]]]],
                 "caption": caption],
                ["camera": ["view": "front", "zoom": 1.5], "section": ["point": [0, 0.5, 0], "normal": [0, 1, 0]],
                 "jointPositions": ["slide": 3], "transition": 2],
                ["jointPositions": ["slide": 99], "hide": ["lid", "missing"], "ghost": ["base"], "section": "off"]
            ] as [[String: Any]]])
        let metadata = result.metadata
        XCTAssertEqual(metadata["staged"] as? Bool, true)
        XCTAssertEqual(metadata["stepCount"] as? Int, 3)
        XCTAssertEqual(metadata["scriptedAspects"] as? [String], ["camera", "section", "pose", "visibility", "highlight"])
        let hold = ProjectDemonstration.defaultHold(caption: caption)
        XCTAssertEqual(try XCTUnwrap(metadata["duration"] as? Double), hold + (2 + 2) + (1 + 2), accuracy: 1e-9)
        let steps = try XCTUnwrap(metadata["steps"] as? [[String: Any]])
        XCTAssertEqual(steps.map { $0["applied"] as? [String] ?? [] },
                       [["highlight"], ["camera", "section", "pose"], ["section", "pose", "visibility"]])
        XCTAssertEqual(steps.map { $0["step"] as? Int }, [0, 1, 2])
        XCTAssertEqual(steps[0]["caption"] as? String, caption)
        XCTAssertEqual(steps[0]["unmapped"] as? [String: [String]], ["highlightParts": ["gone"], "highlightFeatures": ["face:1:9"]])
        XCTAssertNil(steps[1]["unmapped"])
        XCTAssertEqual(steps[2]["unmapped"] as? [String: [String]], ["hide": ["missing"]])
        XCTAssertEqual((steps[0]["jointPositions"] as? [String: Double])?["slide"], 0, "A scripted pose starts at the artifact's.")
        XCTAssertEqual((steps[1]["jointPositions"] as? [String: Double])?["slide"], 3)
        let unreachable = try XCTUnwrap(steps[2]["unreachablePose"] as? [String: Any])
        XCTAssertEqual(unreachable["requested"] as? [String: Double], ["slide": 99])
        XCTAssertEqual((steps[2]["jointPositions"] as? [String: Double])?["slide"], 3, "An unreachable pose keeps the previous one.")

        // One frame per step in a grid with a label strip under each.
        let tile = CADAgentContactSheet.tileSize(count: 3)
        let png = try XCTUnwrap(result.image?.data)
        let sheet = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertEqual(sheet.pixelsWide, 2 * tile.width)
        XCTAssertEqual(sheet.pixelsHigh, 2 * (tile.height + CADAgentContactSheet.labelHeight))
        XCTAssertEqual(metadata["path"] as? String, result.image?.path)

        // The staged demonstration is saved fully resolved.
        let staged = try XCTUnwrap(tools.demonstration(for: nil))
        XCTAssertEqual(staged.title, "How the lid slides")
        let lid = try XCTUnwrap(staged.steps[0].highlight?.first)
        XCTAssertEqual(staged.steps[0].highlight?.count, 1, "A group left with nothing is dropped.")
        XCTAssertEqual(lid.label, "Lid")
        XCTAssertEqual(lid.parts.map(\.partID), ["lid"])
        XCTAssertEqual(lid.parts.first?.solidIndex, 1)
        XCTAssertNotNil(lid.parts.first?.anchor?.volume, "Targets are recorded with anchors, like a request's selection.")
        let front = try CADAgentCamera(zoom: 1.5).resolved(view: "front", bounds: fixture.preview.bounds, width: 1_024,
                                                           height: 768, orthographic: false)
        XCTAssertEqual(staged.steps[1].camera, ProjectDemonstrationCamera(front.rig))
        XCTAssertEqual(staged.steps[0].camera, ProjectDemonstrationCamera.fittedIsometric(bounds: fixture.preview.bounds))
        XCTAssertEqual(staged.steps[1].section?.normal, [0, 1, 0])
        XCTAssertNil(staged.steps[2].section)
        XCTAssertEqual(staged.steps[2].hiddenPartIDs, [], "A highlighted part is never hidden.")
        XCTAssertEqual(staged.steps[2].ghostedPartIDs, ["base"])
    }

    @MainActor
    func testInvalidStepsFailWithTheirIndexAndEmptyStepsClear() async throws {
        let fixture = try DemonstrationToolFixture()
        defer { fixture.remove() }
        let tools = try fixture.tools()
        let invalid: [([String: Any], String)] = [
            (["bogus": 1], "steps[0]"),
            (["hide": ["lid"], "showOnly": ["base"]], "not both"),
            (["caption": String(repeating: "x", count: 201)], "caption"),
            (["caption": "Two\nlines"], "caption"),
            (["camera": ["cameraPosition": [1, 2, 3], "yawDegrees": 3]], "camera"),
            (["camera": ["view": "sideways"]], "isometric"),
            (["jointPositions": ["nope": 1]], "nope"),
            (["jointPositions": ["slide": true]], "jointPositions"),
            (["drivingJoint": "slide"], "drivingJoint"),
            (["transition": 61], "transition"),
            (["hold": -1], "hold"),
            (["highlight": [["label": String(repeating: "L", count: 25), "parts": ["lid"]]]], "label"),
            (["highlight": [["parts": ["lid"], "color": "red"]]], "steps[0]"),
            (["highlight": [["features": [["kind": "face", "solidIndex": 0]]]]], "feature"),
            (["section": "on"], "section"),
            (["section": ["point": [0, 0, 0], "normal": [0, 0, 0]]], "normal")
        ]
        for (step, expected) in invalid {
            do {
                _ = try await tools.handle(name: "lad_demonstrate", arguments: ["title": "Invalid", "steps": [[:], step]])
                XCTFail("Accepted \(step)")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(expected.replacingOccurrences(of: "steps[0]", with: "steps[1]")),
                              "\(step): \(error.localizedDescription)")
            }
        }
        for arguments in [["title": "", "steps": [[:]]], ["title": "Two\nlines", "steps": [[:]]], ["steps": [[:]]],
                          ["title": "Too long", "steps": Array(repeating: [String: Any](), count: 65)]] as [[String: Any]] {
            do { _ = try await tools.handle(name: "lad_demonstrate", arguments: arguments); XCTFail("Accepted \(arguments)") }
            catch {}
        }
        XCTAssertNil(tools.demonstration(for: nil), "Nothing invalid is staged.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("renders").path))

        _ = try await tools.handle(name: "lad_demonstrate", arguments: ["title": "First", "steps": [["caption": "One."]]])
        _ = try await tools.handle(name: "lad_demonstrate", arguments: ["title": "Second", "steps": [["caption": "Two."]]])
        XCTAssertEqual(tools.demonstration(for: nil)?.title, "Second", "A new call replaces the staged demonstration.")
        let cleared = try await tools.handle(name: "lad_demonstrate", arguments: ["steps": [] as [Any]])
        XCTAssertEqual(cleared.metadata["cleared"] as? Bool, true)
        XCTAssertNil(cleared.image)
        XCTAssertNil(tools.demonstration(for: nil))
    }

    @MainActor
    func testResponsesTakeTheDemonstrationStagedOnTheirDesign() async throws {
        let fixture = try DemonstrationToolFixture()
        defer { fixture.remove() }
        let tools = try fixture.tools()
        _ = try await tools.handle(name: "lad_demonstrate", arguments: ["title": "On the current design",
                                                                        "steps": [["highlight": [["parts": ["base"]]]]]])
        let workspace = try CADAgentWorkspace(directory: fixture.directory)
        try workspace.write(Data(fixture.model.script.utf8), path: "candidate.py")
        let built = try await tools.handle(name: "lad_build", arguments: ["programPath": "candidate.py"])
        let candidate = try XCTUnwrap(built.metadata["artifactID"] as? String)
        XCTAssertNotEqual(candidate, "current")
        _ = try await tools.handle(name: "lad_demonstrate", arguments: ["artifactID": candidate, "title": "On the candidate",
                                                                        "steps": [["ghost": ["lid"]]]])
        XCTAssertEqual(tools.demonstration(for: nil)?.title, "On the current design", "An answer takes the one staged on current.")
        XCTAssertEqual(tools.demonstration(for: fixture.model)?.title, "On the candidate",
                       "A design response takes the newest one staged on an artifact matching its program.")
        var other = fixture.model
        other.script = "result = cq.Workplane().box(9, 9, 9)"
        XCTAssertNil(tools.demonstration(for: other))
        tools.cancel()
        XCTAssertNil(tools.demonstration(for: nil), "A canceled task saves nothing.")
        XCTAssertNil(tools.demonstration(for: fixture.model))
    }

    func testOnlyLADsOwnAgentCanDemonstrate() throws {
        let native = try XCTUnwrap(try AgentToolCatalog.native()["lad_demonstrate"])
        XCTAssertTrue(native.host.nativeOnly)
        XCTAssertTrue(native.host.returnsImage)
        XCTAssertNil(try AgentToolCatalog.external()["lad_demonstrate"])
        XCTAssertEqual(try AgentToolCatalog.native().tools.filter(\.host.nativeOnly).map(\.name), ["lad_demonstrate"])
    }
}

/// A successful response saves the demonstration staged during its turn,
/// bound to the version it ended on.
final class AppStateDemonstrationCommitTests: XCTestCase {
    @MainActor
    func testAnAnswerSavesItsDemonstrationOnTheUnchangedVersion() async throws {
        let (state, source, fixture) = try await respond(status: "message")
        defer { fixture.remove() }
        let response = try XCTUnwrap(state.messages.last)
        XCTAssertEqual(response.phase, "response")
        XCTAssertEqual(state.revisions.map(\.id), [source])
        let demonstration = try XCTUnwrap(response.demonstration)
        XCTAssertEqual(demonstration.revisionID, source)
        XCTAssertEqual(demonstration.title, "The lid")
        XCTAssertEqual(demonstration.steps.first?.highlight?.first?.parts.map(\.partID), ["lid"])
        XCTAssertTrue(state.canShowDemonstration(responseMessageID: response.id))
        await state.prepareToQuit()
    }

    @MainActor
    func testADesignResponseSavesItsDemonstrationOnTheNewVersion() async throws {
        let (state, source, fixture) = try await respond(status: "ready")
        defer { fixture.remove() }
        let response = try XCTUnwrap(state.messages.last)
        XCTAssertEqual(response.phase, "final_answer")
        XCTAssertEqual(state.revisions.count, 2)
        let made = try XCTUnwrap(state.revisions.last?.id)
        XCTAssertNotEqual(made, source)
        XCTAssertEqual(response.demonstration?.revisionID, made)
        XCTAssertEqual(state.revisions.last?.responseMessageID, response.id)
        XCTAssertNil(state.messages.first { $0.phase == "commentary" }?.demonstration)
        await state.prepareToQuit()
    }

    @MainActor
    func testAnUnsupportedResponseSavesNoDemonstration() async throws {
        let (state, _, fixture) = try await respond(status: "unsupported")
        defer { fixture.remove() }
        XCTAssertEqual(state.messages.last?.role, "assistant")
        XCTAssertNil(state.messages.last?.demonstration)
        await state.prepareToQuit()
    }

    /// Runs one agent turn that stages a demonstration on the design it
    /// answers about, or on a rebuilt candidate it returns.
    @MainActor
    private func respond(status: String) async throws -> (AppState, UUID, DemonstrationToolFixture) {
        let fixture = try DemonstrationToolFixture()
        let configuration: [String: Any] = ["status": status, "script": fixture.model.script]
        let encoded = try JSONSerialization.data(withJSONObject: configuration).base64EncodedString()
        let codex = try FakeCodex(body: """
        python3 - <<'PY'
        import base64, json, pathlib, time, uuid
        config=json.loads(base64.b64decode('\(encoded)'))
        control=pathlib.Path('.lad-tools')
        def call(name, arguments):
            identity=str(uuid.uuid4())
            pending=control/'requests'/f'{identity}.tmp'
            pending.write_text(json.dumps({'id':identity,'name':name,'arguments':arguments}))
            pending.replace(pending.with_suffix('.json'))
            response=control/'responses'/f'{identity}.json'
            deadline=time.monotonic()+60
            while not response.exists() and time.monotonic()<deadline: time.sleep(0.01)
            value=json.loads(response.read_text())
            assert not value.get('isError'), value
            return json.loads(value['content'][0]['text'])
        artifact='current'
        if config['status']=='ready':
            pathlib.Path('candidate.py').write_text(config['script'])
            artifact=call('lad_build',{'programPath':'candidate.py'})['artifactID']
        call('lad_demonstrate',{'artifactID':artifact,'title':'The lid','steps':[{'highlight':[{'label':'Lid','parts':['lid']}],'caption':'The lid.'}]})
        model=None
        if config['status']=='ready':
            model={'title':'Slider','summary':'Unchanged slider.','units':'mm','script':config['script'],'reorganizePartIDs':[]}
        pathlib.Path('model.json').write_text(json.dumps({'status':config['status'],'message':'Shown.','model':model,'assetIDs':[]}))
        PY
        """)
        let oldCodex = UserDefaults.standard.object(forKey: "codexPath")
        UserDefaults.standard.set(codex.executable.path, forKey: "codexPath")
        defer {
            if let oldCodex { UserDefaults.standard.set(oldCodex, forKey: "codexPath") }
            else { UserDefaults.standard.removeObject(forKey: "codexPath") }
            codex.remove()
        }
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: fixture.directory.appendingPathComponent("autosaves")),
                             thumbnailRenderer: { _, _ in throw CancellationError() })
        state.newProject()
        let revision = ProjectRevision(model: fixture.model, preview: fixture.preview, partLayout: PartLayout(nodes: fixture.parts),
                                       parts: fixture.parts)
        state.revisions = [revision]
        state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        state.prompt = "Show me the lid."
        state.submit()
        let deadline = ContinuousClock.now + .seconds(60)
        while state.isWorking, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(state.isWorking)
        if state.isWorking { state.cancel() }
        XCTAssertNil(state.error)
        return (state, revision.id, fixture)
    }
}

/// Two boxes on a slider joint, with part metadata and a face of the lid.
@MainActor
struct DemonstrationToolFixture {
    let directory: URL
    let model = ModelSpec(title: "Slider", summary: "A lid sliding on a base.", units: "mm",
                          script: "result = cq.Workplane().box(4, 4, 2)")
    let parts = [PartNode(id: "base", name: "Base", solidIndices: [0]), PartNode(id: "lid", name: "Lid", solidIndices: [1])]
    let lidFace = CADFeatureID(kind: .face, solidIndex: 1, localIndex: 0)
    let preview: PreviewMesh

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-demonstration-tool-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let native = directory.appendingPathComponent("model.brep")
        try Data("DBRep_DrawableShape\n".utf8).write(to: native)
        func box(_ x: Double) -> [[Double]] {
            [[x-2,-2,-1],[x,-2,-1],[x,2,-1],[x-2,2,-1],[x-2,-2,1],[x,-2,1],[x,2,1],[x-2,2,1]]
        }
        let faces = [[0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]]
        var mesh = PreviewMesh(vertices: box(-1) + box(3), triangles: faces + faces.map { $0.map { $0 + 8 } },
            edges: [], bounds: [-3,-2,-1,3,2,1], volume: 64, area: 112, solids: 2, faces: 12,
            buildSeconds: 0, threads: 1, stepPath: directory.appendingPathComponent("model.step").path,
            triangleSolids: Array(repeating: 0, count: 12) + Array(repeating: 1, count: 12), parts: parts,
            brepPath: native.path)
        mesh.topology = CADTopology(vertices: [], edges: [],
            faces: [CADFace(id: lidFace, type: "PLANE", area: 8, center: [2, 0, 1], normal: [0, 0, 1])],
            parts: [CADPart(solidIndex: 0, area: 56, volume: 32, bounds: [-3, -2, -1, -1, 2, 1], centroid: [-2, 0, 0]),
                    CADPart(solidIndex: 1, area: 56, volume: 32, bounds: [1, -2, -1, 3, 2, 1], centroid: [2, 0, 0])])
        let motion = AssemblyMotion(grounded: ["base"], connectors: [
            .init(id: "a", part: "base", origin: [0, 0, 0], xAxis: [0, 1, 0], zAxis: [1, 0, 0]),
            .init(id: "b", part: "lid", origin: [0, 0, 0], xAxis: [0, 1, 0], zAxis: [1, 0, 0])], joints: [
                .init(id: "slide", name: "Travel", type: .slider, parent: "a", child: "b", limits: [-5, 5])])
        mesh.assemblyMotion = motion
        mesh.assemblyPose = try motion.solve(parts: parts)
        preview = mesh
    }

    func tools() throws -> CADAgentTools {
        try CADAgentTools(directory: directory, python: "/missing/python", threads: 1, current: model,
                          currentPreview: preview, engine: EngineService(), partLayout: PartLayout(nodes: parts))
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}
