import AppKit
import XCTest
@testable import LAD

/// Which step a demonstration shows and whether it has arrived.
final class ProjectDemonstrationSteppingTests: XCTestCase {
    @MainActor
    func testASingleStepArrivesAfterTheUserTakesTheCamera() async throws {
        let fixture = try ProjectDemonstrationPlaybackTests.Fixture(motion: true)
        defer { fixture.cleanUp() }
        let state = fixture.state
        let cut = ProjectRequestSection(try XCTUnwrap(CADSectionPlane(point: SIMD3(0.5, 0.5, 0.5), normal: SIMD3(0, 0, 1),
                                                                      cameraRight: SIMD3(1, 0, 0))))
        let gap = Self.dimension("Gap", 3)
        var step = ProjectDemonstrationStep(caption: "The lid comes off.", transition: 1, hold: 2)
        step.camera = ProjectDemonstrationCamera(target: [0.5, 0.5, 0.5], yaw: 1, elevation: 0.3, distance: 5)
        step.section = cut
        step.jointPositions = ["slide": 3]
        step.explodeOffsets = ["lid": [0, 0, 8]]
        step.dimensions = [gap]
        let id = Self.respond(with: [step], scripting: [.camera, .section, .pose, .explode, .dimensions], in: fixture)
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        state.viewportView = view
        view.onCameraInput = { state.demonstrationCameraInput() }
        func sync() {
            view.update(mesh: state.displayedMesh, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [],
                        demonstrationHiddenSolids: state.viewportDemonstrationHiddenSolids,
                        demonstrationView: state.viewportDemonstrationView)
        }
        sync()
        let user = ProjectDemonstrationCamera(view.cameraRig)
        state.startDemonstration(responseMessageID: id)
        state.advanceDemonstration(by: 0.5)
        sync()
        XCTAssertEqual(state.demonstrationDisplay?.frame.explodeOffsets, ["lid": [0, 0, 4]])
        XCTAssertEqual(state.demonstrationDisplay?.frame.dimensions, [])

        let scroll = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 40, wheel2: 0,
                                           wheel3: 0).flatMap(NSEvent.init(cgEvent:)))
        view.scrollWheel(with: scroll)
        let moved = view.cameraRig
        XCTAssertEqual(state.demonstrationDisplay?.leftScriptedCamera, true)
        for _ in 0..<4 {
            state.advanceDemonstration(by: 0.2)
            sync()
            XCTAssertEqual(view.cameraRig, moved, "The camera is the user's for the rest of the demonstration.")
        }
        let shown = try XCTUnwrap(state.demonstrationDisplay)
        XCTAssertTrue(shown.isAtEnd)
        XCTAssertFalse(shown.isPlaying)
        XCTAssertEqual(shown.frame.explodeOffsets, ["lid": [0, 0, 8]], "The exploded parts arrive.")
        XCTAssertEqual(shown.frame.section, cut, "So does the cut.")
        XCTAssertEqual(shown.frame.jointPositions, ["slide": 3], "So does the pose.")
        XCTAssertEqual(state.viewportAgentHighlight.dimensions.map(\.text), ["Gap 3 mm"], "The dimensions show once it arrives.")

        view.scrollWheel(with: scroll)
        XCTAssertNotEqual(view.cameraRig, moved, "The user can still move the camera.")
        state.endDemonstrationPlayback()
        sync()
        XCTAssertEqual(ProjectDemonstrationCamera(view.userCameraRig), user, "Stop gives back the camera the user had before.")
        await state.prepareToQuit()
    }

    // MARK: Support

    private static func dimension(_ label: String, _ value: Double) -> ProjectDemonstrationDimension {
        let base = ProjectSelectedPart(partID: "base", name: "Base", path: ["Base"], solidIndex: 0)
        let lid = ProjectSelectedPart(partID: "lid", name: "Lid", path: ["Lid"], solidIndex: 1)
        return ProjectDemonstrationDimension(label: label, from: .init(part: base, point: [0, 0, 0]),
                                             to: .init(part: lid, point: [0, 0, 1]), value: value)
    }

    /// Adds a response with a demonstration of `steps` on the shown version.
    @MainActor
    private static func respond(with steps: [ProjectDemonstrationStep], scripting aspects: [ProjectDemonstrationAspect],
                                in fixture: ProjectDemonstrationPlaybackTests.Fixture) -> UUID {
        let id = UUID()
        fixture.state.messages.append(ChatMessage(id: id, role: "assistant", content: "Look.", phase: "response", demonstrations: [
            ProjectDemonstration(title: "Steps", revisionID: fixture.secondID, scriptedAspects: aspects, steps: steps)]))
        return id
    }
}
