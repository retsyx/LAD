import AppKit
import Foundation
import XCTest
@testable import LAD

final class AppStateRequestViewCaptureTests: XCTestCase {
    @MainActor
    func testRecordDescribesTheDisplayedVersionPoseViewportAndPrintingViews() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-capture-context-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), python: "/missing/python",
                             thumbnailRenderer: { _, _ in throw CancellationError() }, defaults: TestPreferences().defaults)
        defer { state.cancel() }
        let parts = [PartNode(id: "base", name: "Base", solidIndices: [0]), PartNode(id: "arm", name: "Arm", solidIndices: [1])]
        let motion = AssemblyMotion(grounded: ["base"], connectors: [
            .init(id: "a", part: "base", origin: [0, 0, 0], xAxis: [0, 1, 0], zAxis: [1, 0, 0]),
            .init(id: "b", part: "arm", origin: [0, 0, 0], xAxis: [0, 1, 0], zAxis: [1, 0, 0])], joints: [
                .init(id: "slide", name: "Travel", type: .slider, parent: "a", child: "b", limits: [-5, 5])])
        var mesh = PreviewMesh(vertices: [[0,0,0],[0.2,0,0],[0,0.2,0]], triangles: [[0,1,2],[0,1,2]], edges: [],
            bounds: [0,0,0,0.2,0.2,0], volume: 0, area: 0.04, solids: 2, faces: 2, buildSeconds: 0, threads: 1,
            stepPath: directory.appendingPathComponent("model.step").path, triangleSolids: [0, 1], parts: parts)
        mesh.assemblyMotion = motion
        mesh.assemblyPose = try motion.solve(parts: parts, positions: ["slide": 2])
        let model = ModelSpec(title: "Slider", summary: "A slider", units: "mm", script: "result = None")
        let revision = ProjectRevision(model: model, preview: mesh, parts: parts, jointPositions: ["slide": 2])
        state.newProjectWithSubmittedRequest()
        state.revisions = [revision]
        state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())

        state.hideParts([1])
        var view = try XCTUnwrap(state.capturedRequestView())
        XCTAssertEqual(view.revisionID, revision.id)
        XCTAssertEqual(view.jointPositions, ["slide": 2])
        XCTAssertNil(view.printVersion)
        XCTAssertNil(view.printLayout)
        XCTAssertEqual(view.hiddenSolids, [1])
        XCTAssertEqual(view.hiddenPartIDs, ["arm"])
        XCTAssertFalse(view.hasSelection)
        XCTAssertNil(view.viewport, "No viewport showed the design.")
        XCTAssertNoThrow(try view.validate())

        // The viewport supplies its camera, size, display and drawn section.
        let viewport = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        viewport.update(mesh: state.displayedMesh, mode: .shaded, grid: true, command: ViewportCommand(.top),
                        selectedSolids: [], hiddenSolids: state.hiddenSolids, projection: .isometric, sectionEnabled: true)
        while viewport.isPreparingCaptureResources { try await Task.sleep(for: .milliseconds(5)) }
        state.viewportView = viewport
        view = try XCTUnwrap(state.capturedRequestView())
        let recorded = try XCTUnwrap(view.viewport)
        XCTAssertEqual([recorded.width, recorded.height, recorded.scale], [400, 300, 1])
        XCTAssertEqual(recorded.display, .shaded)
        XCTAssertTrue(recorded.grid)
        XCTAssertTrue(recorded.orthographic)
        let section = try XCTUnwrap(recorded.section?.plane)
        XCTAssertEqual(section, viewport.sectionPlane)
        XCTAssertNoThrow(try view.validate())

        // The printing version shows the parts as built.
        state.printVersionView = true
        XCTAssertNotNil(state.displayedMesh)
        view = try XCTUnwrap(state.capturedRequestView())
        XCTAssertEqual(view.printVersion, true)
        XCTAssertNil(view.jointPositions)

        // Nothing is displayed while the layout is prepared.
        state.printLayoutView = true
        XCTAssertNil(state.displayedMesh)
        view = try XCTUnwrap(state.capturedRequestView())
        XCTAssertEqual(view.printLayout, true)
        state.printLayoutView = false
    }
}
