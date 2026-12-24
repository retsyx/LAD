import Foundation
import XCTest
@testable import LAD

/// An external agent's commit is refused after a change to the design since
/// its task began, and only then.
@MainActor
final class ExternalAgentStaleCommitTests: XCTestCase {
    private let parts = [PartNode(id: "base", name: "Base", solidIndices: [0]), PartNode(id: "arm", name: "Arm", solidIndices: [1])]

    private var model: ModelSpec {
        ModelSpec(title: "Moving arm", summary: "A hinged arm", units: "mm", script: """
        result = cq.Assembly(name='Mechanism')
        result.add(cq.Solid.makeBox(2,2,2).translate((-10,0,0)), name='Base', metadata={'lad_id':'base'})
        result.add(cq.Solid.makeBox(2,4,6).translate((10,0,0)), name='Arm', metadata={'lad_id':'arm'})
        result.metadata['lad_motion'] = {'grounded':['base'], 'connectors':[
            {'id':'a','part':'base','origin':[0,0,0]}, {'id':'b','part':'arm','origin':[0,0,0]}],
            'joints':[{'id':'hinge','name':'Arm angle','type':'revolute','parent':'a','child':'b','limits':[-120,120]}]}
        """)
    }

    /// The task begins while LAD prepares the preview of a design that was
    /// just opened, and whose checks have to be repeated.
    func testLADsOwnWorkAndFoldersLeaveACommitValid() async throws {
        let state = try engineState()
        var saved = ProjectRevision(model: model)
        for arranged in [false, true] {
            if arranged {
                saved = state.revisions[0]
                saved.preview = nil
            }
            let stale = String(repeating: "0", count: 64)
            saved.validatedHash = stale
            state.revisions = [saved]; state.selectedRevisionID = saved.id
            XCTAssertTrue(state.loadStoredRevision())
            XCTAssertTrue(state.isWorking)
            let task = try begin(in: state)

            try await wait("the preview shows") { state.mesh != nil && !state.isWorking && !state.isSolvingAssembly }
            XCTAssertEqual(state.assemblyPose?.positions, ["hinge": arranged ? 25 : 0])
            try await wait("the checks are done") { state.revisions[0].validatedHash != stale }
            XCTAssertEqual(state.agentStateToken, task.snapshot.stateToken, "Preparing the preview is no change to the design.")
            state.rebuild()
            try await wait("the same design is built again") { !state.isWorking && !state.isSolvingAssembly }
            XCTAssertEqual(state.agentStateToken, task.snapshot.stateToken, "The same geometry is no change to the design.")
            let folder = try XCTUnwrap(state.partTree.first(where: \.isGroup)?.id)
            for expanded in [false, true, false] {
                state.setPartFolderExpanded(folder, isExpanded: expanded)
                XCTAssertEqual(state.isPartFolderExpanded(folder), expanded)
            }
            let id = try commit(task, in: state)
            XCTAssertEqual(state.revisions.map(\.id), [saved.id, id])
            guard !arranged else { return }

            state.selectRevision(saved.id)
            state.createPartFolder(named: "Moving")
            state.movePartNodes(["arm"], toParent: try XCTUnwrap(state.partTree.first { $0.name == "Moving" }?.id))
            state.hideParts([0])
            state.setPartColor(PartColor(red: 1, green: 0, blue: 0), for: "arm")
            state.setJointPosition("hinge", to: 25)
            try await wait("the arm moves") { state.assemblyPose?.positions["hinge"] == 25 }
        }
    }

    func testEveryChangeOfTheUserRefusesACommitBegunBefore() async throws {
        let state = try shownState()
        let first = try XCTUnwrap(state.selectedRevisionID), steel = PartMaterial(name: "Steel", density: 7.8)
        let folder: () throws -> String = { try XCTUnwrap(state.partTree.first(where: \.isGroup)?.id) }
        let changes: [(String, () throws -> Void)] = [
            ("design name", { try state.renameProject(to: "Renamed") }),
            ("version name", { try state.renameRevision(id: first, to: "Final") }),
            ("part color", { state.setPartColor(PartColor(red: 1, green: 0, blue: 0), for: "arm") }),
            ("part material", { state.setPartMaterial(steel, for: "arm") }),
            ("hidden part", { state.togglePartVisibility([1]) }),
            ("shown parts", { state.showAllParts() }),
            ("part name", { state.renamePartNode("arm", to: "Lever") }),
            ("new folder", { state.createPartFolder(named: "Moving") }),
            ("moved part", { state.movePartNodes(["arm"], toParent: try folder()) }),
            ("folder name", { state.renamePartNode(try folder(), to: "Swinging") }),
            ("removed folder", { state.ungroupPartFolder(try folder()) }),
            ("reset parts", { state.resetPartHierarchy() }),
            ("moved joint", { state.setJointPosition("hinge", to: 40) }),
            ("reset joints", { state.resetAssemblyMotion() }),
            ("another version", { _ = try self.commit(try self.begin(in: state), in: state) }),
            ("shown version", { state.selectRevision(first) }),
        ]
        for (name, change) in changes {
            let task = try begin(in: state)
            let before = state.revisions
            try change()
            try await wait("the joints rest after the change: \(name)") { !state.isSolvingAssembly && !state.isWorking }
            let after = state.revisions.map(\.id)
            XCTAssertThrowsError(try commit(task, in: state), "A stale commit went in after a change: \(name)") {
                guard case ProjectAgentError.conflict = $0 else { return XCTFail("\(name): \($0)") }
            }
            XCTAssertEqual(state.revisions.map(\.id), after, name)
            XCTAssertGreaterThanOrEqual(after.count, before.count)
        }
    }

    /// Showing a pose that is no longer the saved one is a change.
    func testAPoseIsAChangeUnlessItIsTheSavedOne() async throws {
        let state = try shownState(jointPositions: ["hinge": 30])
        let task = try begin(in: state)
        XCTAssertTrue(state.loadStoredRevision())
        try await wait("the saved pose shows") { state.assemblyPose?.positions == ["hinge": 30] }
        XCTAssertEqual(state.agentStateToken, task.snapshot.stateToken)
        state.setJointPosition("hinge", to: 31)
        try await wait("the arm moves") { state.assemblyPose?.positions["hinge"] == 31 }
        state.setJointPosition("hinge", to: 30)
        try await wait("the arm is back") { state.assemblyPose?.positions["hinge"] == 30 }
        XCTAssertThrowsError(try commit(task, in: state))
    }

    func testARequestOfTheUserIsNotWaitedFor() async throws {
        let codex = try FakeCodex(responseJSON: #"{"kind":"answer","message":"Done."}"#, delay: 60)
        defer { codex.remove() }
        let state = try engineState(codex: codex)
        let task = try begin(in: state)
        state.prompt = "Make a bracket"
        state.submit()
        XCTAssertTrue(state.hasRequestInProgress)
        await state.finishOwnWork()
        XCTAssertTrue(state.hasRequestInProgress)
        XCTAssertThrowsError(try commit(task, in: state)) {
            guard case ProjectAgentError.conflict = $0 else { return XCTFail("\($0)") }
        }
        state.cancel()
    }

    // MARK: Fixture

    private typealias AgentTask = (id: UUID, snapshot: ProjectAgentSnapshot)

    private func begin(in state: AppState) throws -> AgentTask {
        let id = UUID()
        try state.beginExternalAgentAudit(id: id, client: ProjectExternalAgentIdentity(clientID: "agent", name: "Agent"), request: "Change the arm")
        return (id, state.agentSnapshot())
    }

    private func commit(_ task: AgentTask, in state: AppState) throws -> UUID {
        defer { state.finishExternalAgentAudit(id: task.id, status: "canceled") }
        var changed = model; changed.title = "Changed arm"
        var preview = preview; preview.stepPath = "changed-\(UUID())"
        return try state.commitExternalAgent(ProjectAgentCandidate(model: changed, preview: preview, colorChanges: []), taskID: task.id,
                                             artifactID: "candidate", expectedStateToken: task.snapshot.stateToken, key: UUID().uuidString, snapshot: task.snapshot)
    }

    private var preview: PreviewMesh {
        var preview = PreviewMesh(vertices: [[0, 0, 0]], triangles: [[0, 0, 0]], edges: [], bounds: [-10, 0, 0, 12, 4, 6],
                                  volume: 56, area: 112, solids: 2, faces: 12, buildSeconds: 0, threads: 1, stepPath: "motion-fixture")
        let motion = AssemblyMotion(grounded: ["base"], connectors: [
            AssemblyConnector(id: "a", part: "base", origin: [0, 0, 0]), AssemblyConnector(id: "b", part: "arm", origin: [0, 0, 0])
        ], joints: [AssemblyJoint(id: "hinge", name: "Arm angle", type: .revolute, parent: "a", child: "b", limits: [-120, 120])])
        preview.parts = parts; preview.assemblyMotion = motion
        preview.assemblyPose = try? motion.solve(parts: parts)
        return preview
    }

    /// A design whose geometry is shown without an engine.
    private func shownState(jointPositions: [String: Double]? = nil) throws -> AppState {
        let state = try state(python: "/nonexistent/python")
        let revision = ProjectRevision(model: model, preview: preview, parts: parts, jointPositions: jointPositions)
        state.revisions = [revision]; state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        return state
    }

    private func engineState(codex: FakeCodex? = nil) throws -> AppState {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to prepare the previews of saved designs.")
        }
        return try state(python: nil, codex: codex)
    }

    private func state(python: String?, codex: FakeCodex? = nil) throws -> AppState {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-stale-commit-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), python: python,
                             thumbnailRenderer: { _, _ in throw CancellationError() }, geometryCache: nil,
                             defaults: TestPreferences(codex: codex?.executable.path ?? directory.appendingPathComponent("missing-codex").path).defaults)
        state.newProject()
        addTeardownBlock { @MainActor in
            await state.prepareToQuit()
            try? FileManager.default.removeItem(at: directory)
            ProjectPackage.clearSessionCache()
        }
        return state
    }

    private func wait(_ what: String, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while !condition() {
            guard ContinuousClock.now < deadline else { XCTFail("Timed out waiting until \(what).", line: line); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
