import AppKit
import XCTest
@testable import LAD

/// Which step a demonstration shows and whether it has arrived, for every
/// way to get to a step: playing, pausing, the previous and next steps, a
/// step's segment, the end, playing again, and the user's camera input.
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

    @MainActor
    func testStepsThatHoldForNoTimeAreShownArrivedAndLeftInOrder() async throws {
        let fixture = try ProjectDemonstrationPlaybackTests.Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        // First, middle, several in a row and last steps with a hold of 0,
        // two of them without a transition either.
        let timing: [(transition: Double, hold: Double)] = [(0, 0), (1, 0), (0, 0), (0.7, 0), (1, 2), (0.6, 0)]
        let steps = timing.enumerated().map { index, times in
            Self.step(index, transition: times.transition, hold: times.hold)
        }
        let id = Self.respond(with: steps, scripting: [.camera, .explode, .dimensions], in: fixture)

        /// Whether the shown step is `index`, exactly as `lad_render` draws it arrived.
        func assertArrived(_ index: Int, _ message: String, line: UInt = #line) {
            guard let display = state.demonstrationDisplay else { return XCTFail("Nothing shows. \(message)", line: line) }
            XCTAssertEqual(display.frame.step, index, message, line: line)
            XCTAssertEqual(display.frame.caption, "Step \(index)", message, line: line)
            XCTAssertEqual(display.frame.transitionProgress, 1, message, line: line)
            XCTAssertEqual(display.frame.camera, steps[index].camera, message, line: line)
            XCTAssertEqual(display.frame.explodeOffsets, steps[index].explodeOffsets, message, line: line)
            XCTAssertEqual(display.frame.dimensions, steps[index].dimensions, message, line: line)
            let recorded = state.capturedRequestView()?.demonstration
            XCTAssertEqual(recorded?.step, index, message, line: line)
            XCTAssertEqual(recorded?.dimensions, steps[index].dimensions, message, line: line)
        }
        for pausing in [true, false] {
            state.startDemonstration(responseMessageID: id)
            if pausing { state.pauseDemonstration() }
            let mode = pausing ? "Paused" : "Playing"
            for index in steps.indices.reversed() {
                state.showDemonstrationStep(index)
                assertArrived(index, "\(mode): a click on segment \(index)")
            }
            for index in steps.indices.dropFirst() {
                state.stepDemonstration(by: 1)
                assertArrived(index, "\(mode): Next to step \(index)")
            }
            state.stepDemonstration(by: 1)
            assertArrived(steps.count - 1, "\(mode): Next stays on the last step")
            for index in steps.indices.dropLast().reversed() {
                state.stepDemonstration(by: -1)
                assertArrived(index, "\(mode): Previous to step \(index)")
            }
            state.stepDemonstration(by: -1)
            assertArrived(0, "\(mode): Previous stays on the first step")
            state.endDemonstrationPlayback()
        }
        await state.prepareToQuit()
    }

    @MainActor
    func testPlayingGoesOnFromAStepThatHoldsForNoTime() async throws {
        let fixture = try ProjectDemonstrationPlaybackTests.Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        let steps = [Self.step(0, transition: 1, hold: 0), Self.step(1, transition: 0.7, hold: 0), Self.step(2, transition: 1, hold: 0)]
        let id = Self.respond(with: steps, scripting: [.camera, .explode, .dimensions], in: fixture)
        /// Lets a camera ease finish, during which the timeline holds.
        func finishCameraReturn() {
            if state.demonstrationDisplay?.cameraReturn != nil { state.advanceDemonstration(by: 0.4) }
            XCTAssertNil(state.demonstrationDisplay?.cameraReturn)
        }
        state.startDemonstration(responseMessageID: id)
        state.advanceDemonstration(by: 0.5)
        XCTAssertEqual(state.demonstrationDisplay?.frame.explodeOffsets, ["lid": [0, 0, 0.5]])
        state.advanceDemonstration(by: 0.75)
        XCTAssertEqual(state.demonstrationDisplay?.frame.step, 1, "Playing passes through a step without stopping.")
        XCTAssertEqual(state.demonstrationDisplay?.time ?? .nan, 1.25, accuracy: 1e-9)

        // Stepping while playing goes on from that step.
        state.stepDemonstration(by: -1)
        XCTAssertEqual(state.demonstrationDisplay?.isPlaying, true)
        finishCameraReturn()
        XCTAssertEqual(state.demonstrationDisplay?.frame.step, 0)
        state.advanceDemonstration(by: 0.35)
        XCTAssertEqual(state.demonstrationDisplay?.frame.step, 1)
        XCTAssertEqual(state.demonstrationDisplay?.frame.transitionProgress ?? .nan, 0.5, accuracy: 1e-9)

        // So does Play after stepping while paused.
        XCTAssertTrue(state.handleDemonstrationKey(.playPause))
        XCTAssertEqual(state.demonstrationDisplay?.isPlaying, false)
        XCTAssertTrue(state.handleDemonstrationKey(.next))
        XCTAssertEqual(state.demonstrationDisplay?.frame.step, 2)
        XCTAssertTrue(state.handleDemonstrationKey(.previous))
        XCTAssertEqual(state.demonstrationDisplay?.frame.step, 1)
        XCTAssertEqual(state.demonstrationDisplay?.isAtEnd, false)
        finishCameraReturn()
        state.advanceDemonstration(by: 5)
        XCTAssertEqual(state.demonstrationDisplay?.frame.step, 1, "A paused demonstration holds the step.")
        XCTAssertEqual(state.demonstrationDisplay?.frame.dimensions, steps[1].dimensions)
        XCTAssertTrue(state.handleDemonstrationKey(.playPause))
        finishCameraReturn()
        state.advanceDemonstration(by: 0.25)
        XCTAssertEqual(state.demonstrationDisplay?.frame.step, 2)
        XCTAssertEqual(state.demonstrationDisplay?.frame.transitionProgress ?? .nan, 0.25, accuracy: 1e-9)

        // The last step is the end as soon as it arrives.
        state.advanceDemonstration(by: 10)
        XCTAssertEqual(state.demonstrationDisplay?.isAtEnd, true)
        XCTAssertEqual(state.demonstrationDisplay?.isPlaying, false)
        XCTAssertEqual(state.demonstrationDisplay?.frame.dimensions, steps[2].dimensions, "The end shows the last step arrived.")
        state.stepDemonstration(by: -1)
        XCTAssertEqual(state.demonstrationDisplay?.isAtEnd, false)
        XCTAssertEqual(state.demonstrationDisplay?.frame.step, 1)
        state.stepDemonstration(by: 1)
        XCTAssertEqual(state.demonstrationDisplay?.isAtEnd, true)
        state.toggleDemonstrationPlayback()
        XCTAssertEqual(state.demonstrationDisplay?.time, 0, "Play Again starts over.")
        XCTAssertEqual(state.demonstrationDisplay?.frame.step, 0)
        XCTAssertEqual(state.demonstrationDisplay?.isPlaying, true)
        await state.prepareToQuit()
    }

    /// No rounding of times decides whether a step has arrived: over 40
    /// steps, each transition is a value whose sums and quotients round.
    @MainActor
    func testEveryStepArrivesWhateverItsTimes() async throws {
        let fixture = try ProjectDemonstrationPlaybackTests.Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        for transition in [0, 0.1, 0.3, 0.6, 0.7, 0.8, 1, 1.2, 2.3] {
            for hold in [0, 0.1, 2.15, 3.7] {
                let steps = (0..<40).map { Self.step($0, transition: transition, hold: hold) }
                let id = Self.respond(with: steps, scripting: [.dimensions, .explode], in: fixture)
                state.startDemonstration(responseMessageID: id)
                state.pauseDemonstration()
                var missing = [Int]()
                for index in steps.indices {
                    state.showDemonstrationStep(index)
                    let frame = state.demonstrationDisplay?.frame
                    if frame?.step != index || frame?.dimensions != steps[index].dimensions
                        || frame?.explodeOffsets != steps[index].explodeOffsets { missing.append(index) }
                }
                XCTAssertEqual(missing, [], "Paused, transition \(transition), hold \(hold)")

                state.showDemonstrationStep(0)
                state.playDemonstration()
                for _ in 0..<(40 * Int(transition + hold + 1)) { state.advanceDemonstration(by: 1) }
                XCTAssertEqual(state.demonstrationDisplay?.isAtEnd, true)
                XCTAssertEqual(state.demonstrationDisplay?.isPlaying, false)
                XCTAssertEqual(state.demonstrationDisplay?.frame.dimensions, steps[39].dimensions,
                               "At the end, transition \(transition), hold \(hold)")
                state.endDemonstrationPlayback()
            }
        }
        await state.prepareToQuit()
    }

    // MARK: Support

    /// A step with its own camera, explode and dimension.
    private static func step(_ index: Int, transition: Double, hold: Double) -> ProjectDemonstrationStep {
        ProjectDemonstrationStep(caption: "Step \(index)", transition: transition, hold: hold,
            camera: ProjectDemonstrationCamera(target: [0.5, 0.5, 0.5], yaw: Double(index) * 0.5, elevation: 0.3, distance: 5),
            explodeOffsets: ["lid": [0, 0, Double(index + 1)]], dimensions: [dimension("D\(index)", Double(index + 1))])
    }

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
