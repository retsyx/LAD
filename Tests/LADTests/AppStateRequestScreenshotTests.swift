import AppKit
import Foundation
import XCTest
@testable import LAD

/// lad_screenshot shows the viewport when the user made the request, not when
/// the agent asks for it, from the request view saved with the request.
final class AppStateRequestScreenshotTests: XCTestCase {
    @MainActor
    func testScreenshotsShowTheViewWhenEachRequestWasMadeIncludingAQueuedRequest() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-request-screenshot-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let encoded = try JSONSerialization.data(withJSONObject: ["directory": directory.path]).base64EncodedString()
        // Each turn waits for its go signal, then asks for its request view's screenshot.
        let codex = try FakeCodex(body: """
        python3 - <<'PY'
        import base64, json, pathlib, time, uuid
        config=json.loads(base64.b64decode('\(encoded)'))
        counter=pathlib.Path(config['directory'])/'turns'
        turn=int(counter.read_text())+1 if counter.exists() else 1
        counter.write_text(str(turn))
        go=pathlib.Path(config['directory'])/f'go-{turn}'
        deadline=time.monotonic()+20
        while not go.exists() and time.monotonic()<deadline: time.sleep(0.01)
        assert go.exists(), 'No go signal'
        identity=str(uuid.uuid4())
        control=pathlib.Path('.lad-tools')
        pending=control/'requests'/f'{identity}.tmp'
        view=json.loads(pathlib.Path('context/request-view.json').read_text())['requestView']['id']
        pending.write_text(json.dumps({'id':identity,'name':'lad_screenshot','arguments':{'requestView':view}}))
        pending.replace(pending.with_suffix('.json'))
        response=control/'responses'/f'{identity}.json'
        deadline=time.monotonic()+20
        while not response.exists() and time.monotonic()<deadline: time.sleep(0.01)
        assert response.exists(), 'No screenshot response'
        assert not json.loads(response.read_text()).get('isError')
        pathlib.Path('model.json').write_text(json.dumps({'status':'message','message':'Looked.','model':None,'assetIDs':[]}))
        PY
        """)
        defer { codex.remove() }
        let oldCodex = UserDefaults.standard.object(forKey: "codexPath")
        UserDefaults.standard.set(codex.executable.path, forKey: "codexPath")
        defer {
            if let oldCodex { UserDefaults.standard.set(oldCodex, forKey: "codexPath") }
            else { UserDefaults.standard.removeObject(forKey: "codexPath") }
        }

        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory.appendingPathComponent("autosaves")))
        defer { state.cancel() }
        state.newProject()
        let parts = [PartNode(id: "base", name: "Base", solidIndices: [0]), PartNode(id: "lid", name: "Lid", solidIndices: [1])]
        let revision = ProjectRevision(model: .bracket, preview: twoBoxes(directory), partLayout: PartLayout(nodes: parts), parts: parts)
        state.revisions = [revision]
        state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        state.viewportView = view
        func show(hiding hidden: Set<Int>) async throws {
            state.setHiddenSolids(hidden)
            view.update(mesh: state.displayedMesh, mode: .shaded, grid: false, command: nil, selectedSolids: [],
                        hiddenSolids: state.hiddenSolids)
            while view.isPreparingCaptureResources { try await Task.sleep(for: .milliseconds(5)) }
        }
        func wait(_ reason: String, until done: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(20)
            while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(done(), reason)
            if !done() { throw LADError.message(reason) }
        }

        try await show(hiding: [])
        state.prompt = "Look at the design"
        state.submit()
        try await show(hiding: [1])
        state.prompt = "Look at it again"
        state.submit()
        XCTAssertEqual(state.queuedRequests.count, 1)
        try await show(hiding: [0])
        try Data().write(to: directory.appendingPathComponent("go-1"))
        // A message reply pauses the queue until the user resumes it.
        try await wait("The first request did not finish.") { !state.isWorking && state.queuePaused }
        try await show(hiding: [])
        state.resumeQueue()
        try await wait("The queued request did not start.") { state.taskAudits.count == 2 }
        try await show(hiding: [0])
        try Data().write(to: directory.appendingPathComponent("go-2"))
        try await wait("The queued request did not finish.") { !state.isWorking && state.queuedRequests.isEmpty }

        XCTAssertEqual(state.taskAudits.map(\.status), ["completed", "completed"])
        let requests = state.messages.filter { $0.role == "user" }
        let views = try requests.map { try XCTUnwrap($0.requestView) }
        XCTAssertEqual(views.map { $0.hiddenSolids ?? [] }, [[], [1]])
        let hidden = try zip(state.taskAudits, views).map { audit, view -> [Int] in
            let event = try XCTUnwrap(audit.events.first { $0.title == "lad_screenshot" })
            XCTAssertNotNil(event.imageData)
            let output = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(event.output).utf8)) as? [String: Any])
            let text = try XCTUnwrap((output["content"] as? [[String: Any]])?.first?["text"] as? String)
            let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            XCTAssertEqual(metadata["source"] as? String, "The user's viewport when the request was made")
            XCTAssertEqual(metadata["artifactID"] as? String, "current")
            let report = try XCTUnwrap(metadata["requestView"] as? [String: Any])
            XCTAssertEqual(report["id"] as? String, view.id.uuidString)
            XCTAssertEqual(report["revisionID"] as? String, revision.id.uuidString)
            return try XCTUnwrap(metadata["hiddenSolidIndices"] as? [Int])
        }
        XCTAssertEqual(hidden, [[], [1]], "Each screenshot shows the view when its request was made.")
        await state.prepareToQuit()
        let saved = try ProjectStore.read(from: XCTUnwrap(state.projectURL))
        XCTAssertEqual(saved.messages.filter { $0.role == "user" }.map(\.requestView), views,
                       "Each request's view is saved with it in the design file.")
    }

    private func twoBoxes(_ directory: URL) -> PreviewMesh {
        func box(_ x: Double) -> [[Double]] {
            [[x-2,-2,-1],[x,-2,-1],[x,2,-1],[x-2,2,-1],[x-2,-2,1],[x,-2,1],[x,2,1],[x-2,2,1]]
        }
        let faces = [[0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]]
        return PreviewMesh(vertices: box(-1) + box(3), triangles: faces + faces.map { $0.map { $0 + 8 } },
            edges: [], bounds: [-3,-2,-1,3,2,1], volume: 64, area: 112, solids: 2, faces: 12,
            buildSeconds: 0, threads: 1, stepPath: directory.appendingPathComponent("model.step").path,
            triangleSolids: Array(repeating: 0, count: 12) + Array(repeating: 1, count: 12))
    }
}
