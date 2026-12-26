import Foundation
import XCTest
@testable import LAD

final class AssemblyMotionIntegrationTests: XCTestCase {
    private let parts = [PartNode(id: "base", name: "Base", solidIndices: [0]),
                         PartNode(id: "arm", name: "Arm", solidIndices: [1])]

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

    private var motion: AssemblyMotion {
        AssemblyMotion(grounded: ["base"], connectors: [
            AssemblyConnector(id: "a", part: "base", origin: [0, 0, 0]),
            AssemblyConnector(id: "b", part: "arm", origin: [0, 0, 0])], joints: [
                AssemblyJoint(id: "hinge", name: "Arm angle", type: .revolute, parent: "a", child: "b", limits: [-120, 120])])
    }

    func testPoseRoundtripsAndChangesOnlyThePartsSection() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root); ProjectPackage.clearSessionCache() }
        let url = root.appendingPathComponent("Moving arm.lad")
        let revision = ProjectRevision(model: model, parts: parts, jointPositions: ["hinge": 25])
        var project = LADProject(messages: [], revisions: [revision], selectedRevisionID: revision.id, projectID: UUID())
        try ProjectStore.write(project, to: url)
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil))
        var immutable: [URL: (Data, NSNumber?, Date?)] = [:]
        for case let file as URL in enumerator where file.path.contains("/assets/") || file.lastPathComponent.hasPrefix("recipe-") {
            guard !file.hasDirectoryPath else { continue }
            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            if attrs[.type] as? FileAttributeType == .typeRegular {
                immutable[file] = (try Data(contentsOf: file), attrs[.systemFileNumber] as? NSNumber, attrs[.modificationDate] as? Date)
            }
        }
        project.revisions[0].jointPositions = ["hinge": 90]
        var metrics = ProjectPackage.WriteMetrics()
        try ProjectPackage.write(project, to: url, didFinish: { metrics = $0 })
        XCTAssertEqual(metrics.encodedRevisionRecipes, 0)
        XCTAssertEqual(metrics.encodedRevisionParts, 1)
        for (file, old) in immutable {
            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            XCTAssertEqual(try Data(contentsOf: file), old.0)
            XCTAssertEqual(attrs[.systemFileNumber] as? NSNumber, old.1)
            XCTAssertEqual(attrs[.modificationDate] as? Date, old.2)
        }
        ProjectPackage.clearSessionCache()
        let loaded = try ProjectStore.read(from: url)
        XCTAssertEqual(loaded.revisions[0].jointPositions, ["hinge": 90])
        XCTAssertNil(loaded.revisions[0].preview)
        XCTAssertEqual(loaded.revisions[0].model.script, model.script)
        let fresh = try SaveNewProject.snapshot(from: loaded)
        XCTAssertEqual(fresh.revisions[0].jointPositions, ["hinge": 90])
        let zipped = try ProjectStore.decode(ProjectStore.encode(project))
        XCTAssertEqual(zipped.revisions[0].jointPositions, ["hinge": 90])
    }

    @MainActor
    func testLatestPoseWinsAndCannotLeakAcrossRevisionsOrNewDesigns() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root), defaults: TestPreferences().defaults)
        state.newProjectWithSubmittedRequest()
        var preview = PreviewMesh(vertices: [[0,0,0]], triangles: [[0,0,0]], edges: [], bounds: [-10,0,0,12,4,6],
                                  volume: 56, area: 112, solids: 2, faces: 12, buildSeconds: 0, threads: 1, stepPath: "motion-fixture")
        preview.parts = parts; preview.assemblyMotion = motion
        preview.assemblyPose = try motion.solve(parts: parts)
        let revision = ProjectRevision(model: model, preview: preview, parts: parts)
        state.revisions = [revision]; state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        state.setJointPosition("hinge", to: 30)
        state.setJointPosition("hinge", to: 90)
        try await waitForPose(state)
        XCTAssertEqual(try XCTUnwrap(state.assemblyPose?.positions["hinge"]), 90, accuracy: 1e-9)
        XCTAssertEqual(state.revisions[0].jointPositions, ["hinge": 90])
        let original = state.assemblyPose
        state.setJointPosition("hinge", to: 180)
        try await waitForPose(state)
        XCTAssertEqual(state.assemblyPose, original)
        XCTAssertNotNil(state.assemblyMotionError)
        state.resetAssemblyMotion()
        try await waitForPose(state)
        XCTAssertEqual(state.assemblyPose?.positions, ["hinge": 0])
        // An in-flight solve cannot install into the replacement window state.
        state.setJointPosition("hinge", to: 45)
        state.newProject()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(state.assemblyPose)
        XCTAssertNil(state.mesh)
        XCTAssertTrue(state.revisions.isEmpty)
        await state.prepareToQuit()
    }

    @MainActor
    func testSavedPositionThatRoundsPastALimitOpensAtTheLimitUnlikeOneBeyondIt() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        for (saved, shown) in [(120.00000000000001, 120.0), (120.01, 0)] {
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root), defaults: TestPreferences().defaults)
            state.newProjectWithSubmittedRequest()
            var limited = motion
            limited.joints[0].limits = [0, 120]
            var preview = PreviewMesh(vertices: [[0,0,0]], triangles: [[0,0,0]], edges: [], bounds: [-10,0,0,12,4,6],
                                      volume: 56, area: 112, solids: 2, faces: 12, buildSeconds: 0, threads: 1, stepPath: "motion-fixture")
            preview.parts = parts; preview.assemblyMotion = limited
            preview.assemblyPose = try limited.solve(parts: parts)
            let revision = ProjectRevision(model: model, preview: preview, parts: parts, jointPositions: ["hinge": saved])
            state.revisions = [revision]; state.selectedRevisionID = revision.id
            XCTAssertTrue(state.loadStoredRevision())
            try await waitForPose(state)
            XCTAssertEqual(state.assemblyPose?.positions, ["hinge": shown])
            XCTAssertEqual(state.assemblyMotionError == nil, shown == 120)
            // The joint is where it is shown, also when asked just past it.
            state.setJointPosition("hinge", to: 120)
            try await waitForPose(state)
            state.setJointPosition("hinge", to: 120.0000001)
            try await waitForPose(state)
            XCTAssertEqual(state.jointPosition(limited.joints[0]), 120)
            XCTAssertNil(state.assemblyMotionError)
            state.setJointPosition("hinge", to: 120.0001)
            try await waitForPose(state)
            XCTAssertEqual(state.jointPosition(limited.joints[0]), 120)
            XCTAssertEqual(state.assemblyMotionError, "The position of Arm angle is outside its motion limits.")
            await state.prepareToQuit()
        }
    }

    @MainActor
    func testJointControlsKeepAClosedMechanismInItsConfiguration() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root), defaults: TestPreferences().defaults)
        state.newProjectWithSubmittedRequest()
        let linkage = PlanarLinkage.sliderCrank(at: 30)
        var preview = PreviewMesh(vertices: [[0,0,0]], triangles: [[0,0,0]], edges: [], bounds: [-20,-20,0,80,20,1],
                                  volume: 1, area: 1, solids: 4, faces: 4, buildSeconds: 0, threads: 1, stepPath: "motion-fixture")
        preview.parts = linkage.parts; preview.assemblyMotion = linkage.motion
        preview.assemblyPose = try linkage.motion.solve(parts: linkage.parts)
        var revision = ProjectRevision(model: model, preview: preview, parts: linkage.parts)
        // Saved with the crank straight down.
        revision.jointPositions = try linkage.motion.move(parts: linkage.parts, to: ["crank": -120]).positions
        state.revisions = [revision]; state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        func assertCrank(_ crank: Double, line: UInt = #line) throws {
            let positions = try XCTUnwrap(state.assemblyPose?.positions, line: line)
            XCTAssertEqual(try XCTUnwrap(positions["crank"]), crank, accuracy: 1e-6, line: line)
            XCTAssertEqual(try XCTUnwrap(positions["slide"]), PlanarLinkage.pistonX(30 + crank) - PlanarLinkage.pistonX(30), accuracy: 1e-6, line: line)
            XCTAssertNil(state.assemblyMotionError, line: line)
        }
        // A joint set before the saved pose shows moves from that pose.
        state.setJointPosition("crank", to: 60)
        try await waitForPose(state)
        try assertCrank(60)
        for crank in [-120.0, 150, 330] {
            state.setJointPosition("crank", to: crank)
            try await waitForPose(state)
            try assertCrank(crank)
        }
        // The last of several positions set at once wins.
        state.setJointPosition("crank", to: 200)
        state.setJointPosition("crank", to: 90)
        try await waitForPose(state)
        try assertCrank(90)
        state.resetAssemblyMotion()
        try await waitForPose(state)
        try assertCrank(0)
        await state.prepareToQuit()
    }

    @MainActor
    func testMeasurementsFollowThePoseAndExportsDoNot() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for native assembly integration.")
        }
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = EngineService(temporaryDirectory: root)
        let python = EngineService.defaultPython
        var preview = try await engine.buildPreview(model, python: python, threads: 1)
        let native = URL(fileURLWithPath: try XCTUnwrap(preview.brepPath))
        let originalBytes = try Data(contentsOf: native)
        let motion = try XCTUnwrap(preview.assemblyMotion)
        preview.assemblyPose = try motion.move(parts: try XCTUnwrap(preview.parts), to: ["hinge": 90], driving: "hinge")
        let arm = try XCTUnwrap(preview.parts?.flatMap(\.flattened).first { $0.id == "arm" }?.solidIndices.first)
        let report = try await engine.measure(preview, features: [], solids: [arm], python: python, threads: 1)
        let centroid = try XCTUnwrap(report.metrics.first { $0.id == "parts:centroid" }?.values)
        for (actual, expected) in zip(centroid, [-2.0,11,3]) { XCTAssertEqual(actual, expected, accuracy: 1e-9) }
        let bounds = try XCTUnwrap(report.metrics.first { $0.id == "parts:minimum" }?.values)
        for (actual, expected) in zip(bounds, [-4.0,10,0]) { XCTAssertEqual(actual, expected, accuracy: 1e-6) }
        let step = try await engine.exportSTEP(preview, solidIndices: [arm], python: python, threads: 1)
        let restored = try await engine.previewSTEP(step, parts: nil, python: python, threads: 1)
        for (actual, expected) in zip(restored.bounds, [10.0,0,0,12,4,6]) { XCTAssertEqual(actual, expected, accuracy: 1e-6) }
        preview.assemblyPose = try motion.solve(parts: preview.parts!, positions: ["hinge": 0])
        let rest = try await engine.exportSTEP(preview, solidIndices: [arm], python: "/missing/python", threads: 1)
        XCTAssertEqual(step, rest, "The same export serves every pose")
        XCTAssertEqual(try Data(contentsOf: native), originalBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: preview.stepPath), "Motion never exports over the validated build")
    }

    @MainActor
    func testEveryExportHasThePartsWhereTheProgramBuiltThem() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for native assembly integration.")
        }
        let root = try directory(), preferences = TestPreferences()
        defer { try? FileManager.default.removeItem(at: root) }
        preferences.defaults.set(2, forKey: "workerThreads")
        let engine = EngineService(temporaryDirectory: root), python = EngineService.defaultPython
        // The joint starts turned, which is not where the program builds the arm.
        var started = model
        started.script = model.script.replacingOccurrences(of: "'limits'", with: "'position':30,'limits'")
        let preview = try await engine.buildPreview(started, python: python, threads: 2)
        let nodes = try XCTUnwrap(preview.parts)
        let revision = ProjectRevision(model: started, preview: preview, partLayout: PartLayout(nodes: nodes), parts: nodes)
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root.appendingPathComponent("autosaves")), defaults: preferences.defaults)
        defer { state.cancel() }
        state.newProjectWithSubmittedRequest()
        state.revisions = [revision]; state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        try await waitForPose(state)
        let arm = try XCTUnwrap(nodes.flatMap(\.flattened).first { $0.id == "arm" }?.solidIndices.first)
        let top = try XCTUnwrap(state.mesh?.topology?.faces.first { $0.id.solidIndex == arm && $0.normal == [0, 0, 1] }).id
        let baseBounds = [-10.0, 0, 0, -8, 2, 2], armBounds = [10.0, 0, 0, 12, 4, 6]
        var drawings = [[String]](), layouts = [[[Double]]]()
        func export(_ name: String, _ start: (URL) -> Void) async throws -> URL {
            let url = root.appendingPathComponent(name)
            state.error = nil
            start(url)
            let deadline = ContinuousClock.now + .seconds(60)
            while state.isWorking, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNil(state.error, name)
            return url
        }
        func bounds(_ url: URL) async throws -> [[Double]] {
            let parts = try await engine.previewSTEP(Data(contentsOf: url), parts: nil, python: python, threads: 2).topology?.parts
            return try XCTUnwrap(parts).map(\.bounds).sorted { $0[0] < $1[0] }
        }
        func check(_ actual: [[Double]], _ expected: [[Double]], _ context: String, line: UInt = #line) {
            XCTAssertEqual(actual.count, expected.count, context, line: line)
            for (actual, expected) in zip(actual.joined(), expected.joined()) { XCTAssertEqual(actual, expected, accuracy: 1e-6, context, line: line) }
        }
        for angle in [30.0, 90] {
            if angle != 30 { state.setJointPosition("hinge", to: angle); try await waitForPose(state) }
            XCTAssertEqual(state.assemblyPose?.positions["hinge"], angle)
            XCTAssertNotNil(state.displayedSolidTransforms[arm], "The arm is shown turned")
            let name = "at \(Int(angle))"
            try await check(bounds(export("design \(name).step") { state.exportSTEP(to: $0) }), [baseBounds, armBounds], "design \(name)")
            try await check(bounds(export("arm \(name).step") { state.exportSTEP(to: $0, solidIndices: [arm]) }), [armBounds], "arm \(name)")
            let folder = try await export("parts \(name)") { state.exportSTEP(to: $0, exportIndividualParts: true) }
            try await check(bounds(folder.appendingPathComponent("Base.step")), [baseBounds], "base file \(name)")
            try await check(bounds(folder.appendingPathComponent("Arm.step")), [armBounds], "arm file \(name)")
            layouts.append(try await bounds(export("printing \(name).step") { state.exportSTEP(to: $0, for3DPrinting: true) }))
            let drawing = try await export("top \(name).dxf") { state.exportFaceDXF(top, to: $0) }
            let lines = try String(contentsOf: drawing, encoding: .utf8).split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            drawings.append(Array(lines[(try XCTUnwrap(lines.firstIndex(of: "ENTITIES")) + 1)...].prefix { $0 != "ENDSEC" }))
        }
        // The top of the arm is 2 wide and 4 high. Turned with the hinge, it would be 4 wide.
        let drawing = drawings[0], across = stride(from: 0, to: drawing.count - 1, by: 2).filter { ["10", "11"].contains(drawing[$0]) }.compactMap { Double(drawing[$0 + 1]) }
        XCTAssertEqual(across.count, 8, "Four lines, each with a start and an end")
        XCTAssertEqual(across.max() ?? .nan, 1, accuracy: 1e-9)
        XCTAssertEqual(across.min() ?? .nan, -1, accuracy: 1e-9)
        XCTAssertEqual(drawings[0], drawings[1])
        XCTAssertEqual(layouts[0], layouts[1], "The layout for 3D printing does not depend on the pose either")
        await state.prepareToQuit()
    }

    func testCapturedSelectionKeepsWorldAnchorsAndJointCoordinates() throws {
        var preview = PreviewMesh(vertices: [], triangles: [], edges: [], bounds: [0,0,0,1,1,1], volume: 1,
                                  area: 6, solids: 2, faces: 12, buildSeconds: 0, threads: 1, stepPath: "fixture")
        let vertex = CADFeatureID(kind: .vertex, solidIndex: 1, localIndex: 0)
        preview.topology = CADTopology(vertices: [CADVertex(id: vertex, position: [10,0,0])], edges: [], faces: [],
            parts: [CADPart(solidIndex: 1, area: 88, volume: 48, bounds: [10,0,0,12,4,6], centroid: [11,2,3])])
        let pose = try motion.solve(parts: parts, positions: ["hinge": 90])
        let context = try XCTUnwrap(ProjectRequestView.capture(revisionID: UUID(), preview: preview, nodes: parts,
            selectedSolids: [1], selectedNodeIDs: [], selectedFeatures: [vertex], assemblyPose: pose,
            jointPositions: motion.independentPositions(pose.positions)))
        XCTAssertEqual(context.jointPositions, ["hinge": 90])
        let position = try XCTUnwrap(context.features.first?.anchor?.position)
        XCTAssertEqual(position[0], 0, accuracy: 1e-9); XCTAssertEqual(position[1], 10, accuracy: 1e-9)
        XCTAssertNil(context.parts.first?.anchor?.bounds, "A rotated AABB is not an exact CAD bound")
        XCTAssertNoThrow(try context.validate())
    }

    @MainActor
    func testReopenedProgramRestoresItsPoseAndQuitFlushesTheLatestMovement() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for native assembly integration.")
        }
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Saved mechanism.lad")
        let revision = ProjectRevision(model: model, parts: parts, jointPositions: ["hinge": 90])
        try ProjectStore.write(LADProject(messages: [], revisions: [revision], selectedRevisionID: revision.id,
                                         projectID: UUID(), projectName: "Saved mechanism"), to: url)
        ProjectPackage.clearSessionCache()
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root), python: EngineService.defaultPython, defaults: TestPreferences().defaults)
        state.loadProject(try ProjectStore.read(from: url), from: url)
        let deadline = ContinuousClock.now + .seconds(45)
        while (state.isWorking || state.isSolvingAssembly), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(state.isWorking); XCTAssertFalse(state.isSolvingAssembly)
        XCTAssertNil(state.error); XCTAssertNil(state.assemblyMotionError)
        XCTAssertEqual(state.assemblyPose?.positions, ["hinge": 90])
        XCTAssertFalse(try XCTUnwrap(state.assemblyPose).solidTransforms.isEmpty)
        let coordinator = ProjectWindowCoordinator(defaults: TestPreferences().defaults)
        let windowID = UUID()
        coordinator.register(state, id: windowID, sourceURL: url)
        state.setJointPosition("hinge", to: 35)
        coordinator.windowClosed(windowID)
        let quit = await coordinator.prepareToQuit()
        XCTAssertTrue(quit)
        ProjectPackage.clearSessionCache()
        XCTAssertEqual(try ProjectStore.read(from: url).revisions[0].jointPositions, ["hinge": 35])
    }

    /// Keep This View makes the shown pose the user's while other work runs,
    /// too: an export still writes the design as built, and the design built
    /// again shows the kept pose.
    @MainActor
    func testADemonstratedPoseIsKeptDuringAnExportAndARebuild() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to export and rebuild a design.")
        }
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root.appendingPathComponent("LAD")),
                             thumbnailRenderer: { _, _ in throw CancellationError() }, geometryCache: nil,
                             defaults: TestPreferences().defaults)
        defer { state.cancel() }
        func wait(_ failure: String, until condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(60)
            while !condition() {
                guard ContinuousClock.now < deadline else { throw LADError.message(failure) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        state.newProjectWithSubmittedRequest()
        let revision = ProjectRevision(model: model), responseID = UUID()
        state.revisions = [revision]
        state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        try await wait("The design was not built.") { !state.isWorking && !state.isSolvingAssembly }
        XCTAssertNil(state.error)
        state.messages.append(ChatMessage(id: responseID, role: "assistant", content: "It swings.", phase: "response"))

        let file = root.appendingPathComponent("Moving arm.step")
        let work: [(String, Double, () -> Void)] = [("export", 90, { state.exportSTEP(to: file) }), ("rebuild", 45, { state.rebuild() })]
        for (name, angle, start) in work {
            state.messages[state.messages.count - 1].demonstrations = [
                ProjectDemonstration(title: "Swing", revisionID: revision.id, scriptedAspects: [.pose],
                                     steps: [ProjectDemonstrationStep(transition: 0, hold: 1, jointPositions: ["hinge": angle])]),
            ]
            XCTAssertTrue(state.showDemonstration(responseMessageID: responseID), name)
            try await wait("The pose was not shown.") { state.demonstrationDisplay?.pose?.positions["hinge"] == angle }
            start()
            XCTAssertTrue(state.isWorking, name)
            state.keepDemonstrationView()
            XCTAssertNil(state.demonstrationDisplay, name)
            XCTAssertEqual(state.assemblyPose?.positions, ["hinge": angle], name)
            XCTAssertEqual(state.revisions[0].jointPositions, ["hinge": angle], name)
            XCTAssertTrue(state.isWorking, "The \(name) goes on.")
            try await wait("The \(name) did not end.") { !state.isWorking && !state.isSolvingAssembly }
            XCTAssertNil(state.error, name)
            XCTAssertEqual(state.assemblyPose?.positions, ["hinge": angle], name)
            XCTAssertEqual(state.revisions[0].jointPositions, ["hinge": angle], name)
        }
        let exported = try await EngineService().previewSTEP(Data(contentsOf: file), parts: nil, python: EngineService.defaultPython, threads: 2)
        for (bound, expected) in zip(exported.bounds, [-10.0, 0, 0, 12, 4, 6]) { XCTAssertEqual(bound, expected, accuracy: 1e-6) }
        await state.prepareToQuit()
    }

    @MainActor
    private func waitForPose(_ state: AppState) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while state.isSolvingAssembly, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(state.isSolvingAssembly)
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-assembly-integration-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
}
