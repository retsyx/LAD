import Foundation
import XCTest
@testable import LAD

final class AppStateViewportCaptureContextTests: XCTestCase {
    @MainActor
    func testContextDescribesTheDisplayedVersionPoseAndPrintingViews() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-capture-context-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), python: "/missing/python",
                             thumbnailRenderer: { _, _ in throw CancellationError() })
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

        XCTAssertEqual(state.viewportCaptureContext,
                       ViewportCaptureContext(revisionID: revision.id, jointPositions: ["slide": 2]))

        // The printing version shows the parts as built.
        state.printVersionView = true
        XCTAssertNotNil(state.displayedMesh)
        XCTAssertEqual(state.viewportCaptureContext, ViewportCaptureContext(revisionID: revision.id, printVersion: true))

        // Nothing is displayed while the layout is prepared.
        state.printLayoutView = true
        XCTAssertNil(state.displayedMesh)
        XCTAssertEqual(state.viewportCaptureContext, ViewportCaptureContext(printVersion: true, printLayout: true))
        state.printLayoutView = false
    }
}
