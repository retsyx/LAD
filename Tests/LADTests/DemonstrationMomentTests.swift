import AppKit
import XCTest
@testable import LAD

/// lad_render shows the agent the moments of a staged demonstration that
/// playing it shows the user.
final class DemonstrationMomentTests: XCTestCase {
    @MainActor
    func testRenderFramesEveryMomentAsPlaybackDoes() async throws {
        for travel in [0.0, 5] {
            // Away from the world's origin, with the lid where the design's own pose puts it.
            let fixture = try DemonstrationToolFixture(at: [400, -250, 90], travel: travel)
            defer { fixture.remove() }
            let tools = try fixture.tools()
            _ = try await tools.handle(name: "lad_demonstrate", arguments: ["title": "Around", "steps": [
                ["camera": ["view": "front", "zoom": 1.5], "transition": 2, "hold": 1],
                ["camera": ["view": "back", "zoom": 0.5], "transition": 0.6, "hold": 0],
                ["camera": ["cameraPosition": [430, -230, 120], "cameraTarget": [403, -249, 91]], "transition": 1.2]
            ] as [[String: Any]]])
            let staged = try XCTUnwrap(tools.demonstrations().first)
            for projection in ViewportProjectionMode.allCases {
                for switching in [false, true] {
                    let player = try DemonstrationPlayer(staged, on: fixture, projection: projection, switching: switching)
                    defer { player.cleanUp() }
                    for step in staged.steps.indices {
                        for progress in [0, 0.2, 0.5, 0.85, 1] {
                            // Playback eases into the first step from whatever view the
                            // user has, here the fitted one that lad_render starts from
                            // unless another version showed before.
                            if step == 0, switching, progress < 1 { continue }
                            let shown = try player.camera(step: step, progress: progress)
                            let metadata = try await tools.handle(name: "lad_render", arguments: [
                                "demonstration": ["step": step, "progress": progress], "projection": projection.rawValue,
                                "width": 320, "height": 256]).metadata
                            let position = try XCTUnwrap(metadata["cameraPosition"] as? [Double])
                            let target = try XCTUnwrap(metadata["cameraTarget"] as? [Double])
                            let distance = try XCTUnwrap(metadata["cameraDistance"] as? Double)
                            let moment = "\(projection), travel \(travel), \(switching ? "from another version, " : "")step \(step), \(progress) of the way"
                            for axis in 0..<3 {
                                XCTAssertEqual(target[axis], shown.target[axis], accuracy: 1e-6, "Target, " + moment)
                                XCTAssertEqual(position[axis], shown.eye[axis], accuracy: 1e-3, "Position, " + moment)
                            }
                            XCTAssertEqual(distance, shown.distance, accuracy: 1e-6, "Distance, " + moment)
                            // A move between two views of the design's center never leaves it.
                            guard step == 1 else { continue }
                            for (axis, center) in [400 + travel / 2, -250, 90].enumerated() {
                                XCTAssertEqual(target[axis], center, accuracy: 1e-6, "Center, " + moment)
                            }
                        }
                    }
                    await player.state.prepareToQuit()
                }
            }
        }
    }
}

/// Plays a staged demonstration in a design whose viewport shows it.
@MainActor
private final class DemonstrationPlayer {
    let state: AppState
    private let directory: URL
    private let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
    private let projection: ViewportProjectionMode
    private let demonstration: ProjectDemonstration

    /// `switching` starts it from another version, elsewhere, that the viewport showed before.
    init(_ staged: ProjectDemonstration, on fixture: DemonstrationToolFixture, projection: ViewportProjectionMode, switching: Bool) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-demonstration-moment-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        self.projection = projection
        state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), python: "/missing/python",
                         thumbnailRenderer: { _, _ in throw CancellationError() }, defaults: TestPreferences().defaults)
        state.newProjectWithSubmittedRequest()
        let elsewhere = try DemonstrationToolFixture()
        defer { elsewhere.remove() }
        let other = ProjectRevision(model: fixture.model, preview: elsewhere.preview, parts: fixture.parts)
        let version = ProjectRevision(model: fixture.model, preview: fixture.preview, parts: fixture.parts)
        var bound = staged
        bound.revisionID = version.id
        demonstration = bound
        state.revisions = [other, version]
        state.selectedRevisionID = switching ? other.id : version.id
        XCTAssertTrue(state.loadStoredRevision())
        let response = ChatMessage(role: "assistant", content: "Look.", phase: "response", demonstrations: [bound])
        state.messages.append(response)
        state.viewportView = view
        sync()
        state.startDemonstration(responseMessageID: response.id)
        state.pauseDemonstration()
        XCTAssertEqual(state.demonstrationDisplay?.demonstration, bound)
        XCTAssertEqual(state.selectedRevisionID, version.id)
        sync()
    }

    func camera(step: Int, progress: Double) throws -> (target: SIMD3<Double>, eye: SIMD3<Double>, distance: Double) {
        state.setDemonstrationMoment(demonstration.moment(ofStep: step, transitionProgress: progress))
        XCTAssertEqual(state.demonstrationDisplay?.frame.step, step)
        sync()
        return (view.cameraRig.target, view.cameraRig.eye, view.cameraRig.distance)
    }

    private func sync() {
        // The moments of a camera on the move, which a Mac that reduces motion doesn't play.
        var demonstrationView = state.viewportDemonstrationView
        demonstrationView?.camera = state.demonstrationDisplay?.viewportCamera(reducingMotion: false)
        view.update(mesh: state.displayedMesh, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [],
                    projection: projection, demonstrationHiddenSolids: state.viewportDemonstrationHiddenSolids,
                    demonstrationView: demonstrationView, solidTransforms: state.viewportSolidTransforms)
    }

    func cleanUp() {
        state.cancel()
        try? FileManager.default.removeItem(at: directory)
    }
}
