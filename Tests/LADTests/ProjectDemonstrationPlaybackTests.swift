import AppKit
import XCTest
@testable import LAD

/// Starting, playing and stopping a response's demonstration from its
/// controls: it never starts by itself, switches to its version like a
/// request's version chip, and Stop gives back the version and view the
/// user had.
final class ProjectDemonstrationPlaybackTests: XCTestCase {
    @MainActor
    func testASingleStepEasesInStaysAndStops() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        XCTAssertNil(state.demonstrationDisplay, "A demonstration never starts by itself.")
        XCTAssertEqual(state.latestResponseDemonstrationID, fixture.singleID)
        XCTAssertTrue(state.canStartDemonstration(responseMessageID: fixture.singleID))

        state.startDemonstration(responseMessageID: fixture.singleID)
        XCTAssertTrue(state.isDemonstrationLive(responseMessageID: fixture.singleID))
        XCTAssertEqual(state.demonstrationDisplay?.isPlaying, true, "A single step eases in over its transition.")
        state.advanceDemonstration(by: 0.5)
        XCTAssertEqual(state.demonstrationDisplay?.time ?? .nan, 0.5, accuracy: 1e-9)
        state.advanceDemonstration(by: 0.6)
        XCTAssertEqual(state.demonstrationDisplay?.isPlaying, false)
        XCTAssertEqual(state.demonstrationDisplay?.isAtEnd, true, "Once arrived, a single step stays.")
        XCTAssertEqual(state.viewportAgentHighlight.solids, [1])

        state.endDemonstrationPlayback()
        XCTAssertNil(state.demonstrationDisplay)
        XCTAssertFalse(state.isDemonstrationLive(responseMessageID: fixture.singleID))
        await state.prepareToQuit()
    }

    @MainActor
    func testStartingSwitchesToItsVersionAndStopReturnsToTheUsers() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        state.selectRevision(fixture.firstID)
        state.selectedSolids = [0]
        XCTAssertFalse(state.canShowDemonstration(responseMessageID: fixture.singleID))
        XCTAssertTrue(state.canStartDemonstration(responseMessageID: fixture.singleID))
        XCTAssertNil(state.latestResponseDemonstrationID.flatMap {
            state.canShowDemonstration(responseMessageID: $0) ? $0 : nil
        }, "The viewport offers only a demonstration whose version is displayed.")

        state.isWorking = true
        XCTAssertFalse(state.canStartDemonstration(responseMessageID: fixture.singleID),
                       "Switching versions waits while the agent works, like the version chip.")
        state.startDemonstration(responseMessageID: fixture.singleID)
        XCTAssertEqual(state.selectedRevisionID, fixture.firstID)
        XCTAssertNil(state.demonstrationDisplay)
        state.isWorking = false

        state.startDemonstration(responseMessageID: fixture.singleID)
        XCTAssertEqual(state.selectedRevisionID, fixture.secondID, "Starting switches to the demonstration's version.")
        XCTAssertEqual(state.demonstrationDisplay?.responseMessageID, fixture.singleID)

        state.endDemonstrationPlayback()
        XCTAssertNil(state.demonstrationDisplay)
        XCTAssertEqual(state.selectedRevisionID, fixture.firstID, "Stop returns to the version the user had.")
        XCTAssertEqual(state.selectedSolids, [0], "Stop gives back the user's selection.")
        XCTAssertFalse(state.returnsToSectionView)

        state.startDemonstration(responseMessageID: fixture.singleID)
        XCTAssertEqual(state.selectedRevisionID, fixture.secondID)
        state.selectRevision(fixture.firstID)
        XCTAssertNil(state.demonstrationDisplay, "A version switch ends it.")
        state.selectRevision(fixture.secondID)
        state.endDemonstrationPlayback()
        XCTAssertEqual(state.selectedRevisionID, fixture.secondID,
                       "Once the user has switched versions, Stop has nothing to return to.")

        state.selectRevision(fixture.firstID)
        state.startDemonstration(responseMessageID: fixture.singleID)
        state.endDemonstrationPlayback(keepingView: true)
        XCTAssertEqual(state.selectedRevisionID, fixture.secondID, "Keeping the view stays on the demonstration's version.")
        await state.prepareToQuit()
    }

    @MainActor
    func testThreeDPrintingViewsShowNoDemonstrations() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        state.printLayoutView = true
        XCTAssertFalse(state.canStartDemonstration(responseMessageID: fixture.singleID))
        state.startDemonstration(responseMessageID: fixture.singleID)
        XCTAssertNil(state.demonstrationDisplay)
        state.printLayoutView = false
        await state.prepareToQuit()
    }

    @MainActor
    func testATimelinePlaysStepsPausesAndPlaysAgain() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        XCTAssertEqual(state.latestResponseDemonstrationID, fixture.singleID)
        state.startDemonstration(responseMessageID: fixture.multipleID)
        XCTAssertEqual(state.demonstrationDisplay?.isPlaying, true)
        state.advanceDemonstration(by: 2.5)
        XCTAssertEqual(state.demonstrationDisplay?.frame.step, 1)
        XCTAssertEqual(state.demonstrationDisplay?.frame.caption, "The other side.")
        state.toggleDemonstrationPlayback()
        XCTAssertEqual(state.demonstrationDisplay?.isPlaying, false)
        state.advanceDemonstration(by: 1)
        XCTAssertEqual(state.demonstrationDisplay?.time ?? .nan, 2.5, accuracy: 1e-9, "A paused timeline holds.")

        state.stepDemonstration(by: 1)
        XCTAssertEqual(state.demonstrationDisplay?.frame.step, 2)
        XCTAssertEqual(state.demonstrationDisplay?.time ?? .nan, fixture.multiple.time(ofStep: 2), accuracy: 1e-9)
        state.stepDemonstration(by: -1)
        XCTAssertEqual(state.demonstrationDisplay?.frame.step, 1, "Going back from a step just shown goes to the previous one.")
        state.toggleDemonstrationPlayback()
        state.advanceDemonstration(by: 0.5)
        state.stepDemonstration(by: -1)
        XCTAssertEqual(state.demonstrationDisplay?.time ?? .nan, fixture.multiple.time(ofStep: 1), accuracy: 1e-9,
                       "Going back from a step shown for a moment returns to its start.")
        state.showDemonstrationStep(99)
        XCTAssertEqual(state.demonstrationDisplay?.frame.step, 2)

        state.advanceDemonstration(by: 10)
        XCTAssertEqual(state.demonstrationDisplay?.isAtEnd, true)
        XCTAssertEqual(state.demonstrationDisplay?.isPlaying, false, "At the end it holds the last frame.")
        XCTAssertEqual(state.viewportAgentHighlight.groups.map(\.label), ["A"])
        state.toggleDemonstrationPlayback()
        XCTAssertEqual(state.demonstrationDisplay?.time, 0, "Play Again starts over.")
        XCTAssertEqual(state.demonstrationDisplay?.isPlaying, true)

        state.revealDemonstrationResponse()
        XCTAssertEqual(state.conversationFocus?.messageID, fixture.multipleID)
        XCTAssertEqual(state.conversationFocus?.reveals, true)
        XCTAssertNil(state.keepDemonstrationView(), "Without a scripted section, Section View stays as it is.")
        XCTAssertNil(state.demonstrationDisplay)
        await state.prepareToQuit()
    }

    @MainActor
    func testCameraInputPausesAndPlayEasesBackToTheScriptedCamera() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        state.viewportView = view
        view.onCameraInput = { state.demonstrationCameraInput() }
        func sync() {
            view.update(mesh: state.displayedMesh, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [],
                        demonstrationHiddenSolids: state.viewportDemonstrationHiddenSolids,
                        demonstrationView: state.viewportDemonstrationView)
        }
        sync()
        state.startDemonstration(responseMessageID: fixture.multipleID)
        state.advanceDemonstration(by: 1.5)
        sync()
        let scripted = try XCTUnwrap(state.viewportDemonstrationView?.camera)
        XCTAssertEqual(ProjectDemonstrationCamera(view.cameraRig), scripted)

        let scroll = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 40, wheel2: 0,
                                           wheel3: 0).flatMap(NSEvent.init(cgEvent:)))
        view.scrollWheel(with: scroll)
        XCTAssertEqual(state.demonstrationDisplay?.isPlaying, false, "Camera input pauses a demonstration scripting the camera.")
        XCTAssertEqual(state.demonstrationDisplay?.leftScriptedCamera, true)
        let moved = view.cameraRig
        XCTAssertNotEqual(moved.distance, scripted.distance, accuracy: 1e-9)
        state.advanceDemonstration(by: 0.5)
        sync()
        XCTAssertEqual(state.demonstrationDisplay?.time ?? .nan, 1.5, accuracy: 1e-9)
        XCTAssertEqual(view.cameraRig.distance, moved.distance, accuracy: 1e-9, "The camera stays the user's while paused.")

        state.playDemonstration()
        if let cameraReturn = state.demonstrationDisplay?.cameraReturn {
            XCTAssertEqual(cameraReturn.duration, 0.32, accuracy: 1e-9)
            state.advanceDemonstration(by: 0.16)
            sync()
            XCTAssertEqual(state.demonstrationDisplay?.time ?? .nan, 1.5, accuracy: 1e-9, "The timeline holds while the camera eases back.")
            XCTAssertGreaterThan(view.cameraRig.distance, min(moved.distance, scripted.distance))
            XCTAssertLessThan(view.cameraRig.distance, max(moved.distance, scripted.distance))
            state.advanceDemonstration(by: 0.2)
        }
        XCTAssertNil(state.demonstrationDisplay?.cameraReturn)
        sync()
        XCTAssertEqual(ProjectDemonstrationCamera(view.cameraRig), scripted, "Play eases back to the scripted camera.")
        state.advanceDemonstration(by: 0.1)
        XCTAssertEqual(state.demonstrationDisplay?.time ?? .nan, 1.6, accuracy: 1e-9, "Then the timeline continues.")

        state.endDemonstrationPlayback()
        state.startDemonstration(responseMessageID: fixture.singleID)
        state.advanceDemonstration(by: 2)
        view.scrollWheel(with: scroll)
        XCTAssertNotNil(state.demonstrationDisplay, "Camera input never stops a demonstration.")
        await state.prepareToQuit()
    }

    // MARK: Viewport

    @MainActor
    func testAScriptedCameraStandsOverANewDisplaysFitAndOtherCommandsAreCameraInput() throws {
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        var inputs = 0
        view.onCameraInput = { inputs += 1 }
        let scripted = ProjectDemonstrationCamera(target: [0.5, 0, 0], yaw: 0.4, elevation: 0.2, distance: 9)
        let shown = CADViewportDemonstrationView(camera: scripted)
        view.update(mesh: plate(path: "/tmp/demonstration-playback-a.step"), mode: .edges, grid: false, command: nil,
                    selectedSolids: [], hiddenSolids: [])
        view.update(mesh: plate(path: "/tmp/demonstration-playback-b.step"), mode: .edges, grid: false,
                    command: ViewportCommand(.fit), selectedSolids: [], hiddenSolids: [], demonstrationView: shown)
        XCTAssertEqual(ProjectDemonstrationCamera(view.cameraRig), scripted,
                       "A version displayed for a demonstration keeps its scripted camera.")
        XCTAssertEqual(inputs, 0)

        view.update(mesh: plate(path: "/tmp/demonstration-playback-b.step"), mode: .edges, grid: false,
                    command: ViewportCommand(.front), selectedSolids: [], hiddenSolids: [], demonstrationView: shown)
        XCTAssertEqual(view.cameraRig.yaw, -.pi / 2, accuracy: 1e-9, "The user's command moves the camera.")
        RunLoop.current.run(mode: .default, before: Date())
        XCTAssertEqual(inputs, 1, "A command under a scripted camera is the user's camera input.")
    }

    @MainActor
    func testTheViewCommandGivesBackACameraAndTheCutSectionViewOpens() throws {
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let cut = try XCTUnwrap(CADSectionPlane(point: SIMD3(0, 0.5, 0), normal: SIMD3(0, 1, 0), cameraRight: SIMD3(1, 0, 0)))
        var camera = CameraRig()
        camera.target = SIMD3(0.3, 0.2, 0.1)
        camera.yaw = 0.7
        camera.elevation = 0.25
        camera.distance = 12
        view.update(mesh: plate(path: "/tmp/demonstration-playback-a.step"), mode: .edges, grid: false,
                    command: ViewportCommand(.view(camera, section: cut)), selectedSolids: [], hiddenSolids: [])
        XCTAssertEqual(ProjectDemonstrationCamera(view.cameraRig), ProjectDemonstrationCamera(camera))
        XCTAssertNil(view.sectionPlane)
        view.update(mesh: plate(path: "/tmp/demonstration-playback-a.step"), mode: .edges, grid: false, command: nil,
                    selectedSolids: [], hiddenSolids: [], sectionEnabled: true)
        XCTAssertEqual(view.sectionPlane, cut)
    }

    // MARK: Support

    private func plate(path: String) -> PreviewMesh {
        PreviewMesh(vertices: [[-2, -2, 0], [2, -2, 0], [2, 2, 0], [-2, 2, 0]], triangles: [[0, 1, 2], [0, 2, 3]], edges: [],
                    bounds: [-2, -2, 0, 2, 2, 0.5], volume: 1, area: 16, solids: 1, faces: 1, buildSeconds: 0, threads: 1,
                    stepPath: path, triangleSolids: [0, 0])
    }

    @MainActor
    final class Fixture {
        let directory: URL
        let state: AppState
        let parts = [PartNode(id: "base", name: "Base", solidIndices: [0]),
                     PartNode(id: "lid", name: "Lid", solidIndices: [1])]
        let model = ModelSpec(title: "Box", summary: "A lidded box", units: "mm", script: "result = None")
        let firstID: UUID, secondID: UUID
        let singleID = UUID(), multipleID = UUID()
        let single: ProjectDemonstration
        let multiple: ProjectDemonstration

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-demonstration-playback-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), python: "/missing/python",
                             thumbnailRenderer: { _, _ in throw CancellationError() })
            state.newProjectWithSubmittedRequest()
            let parts = parts, directory = directory
            func preview(_ name: String) -> PreviewMesh {
                PreviewMesh(vertices: [[0, 0, 0], [1, 0, 0], [0, 1, 0]], triangles: [[0, 1, 2], [0, 1, 2]], edges: [],
                            bounds: [0, 0, 0, 1, 1, 1], volume: 0.1, area: 1, solids: 2, faces: 2, buildSeconds: 0, threads: 1,
                            stepPath: directory.appendingPathComponent("\(name).step").path, triangleSolids: [0, 1],
                            parts: parts)
            }
            let first = ProjectRevision(model: model, preview: preview("first"), parts: parts)
            let second = ProjectRevision(model: model, preview: preview("second"), parts: parts)
            firstID = first.id
            secondID = second.id
            state.revisions = [first, second]
            state.selectedRevisionID = second.id
            XCTAssertTrue(state.loadStoredRevision())

            let version = ProjectDemonstrationVersion(revisionID: second.id, parts: parts,
                camera: try XCTUnwrap(ProjectDemonstrationCamera.fittedIsometric(bounds: [0, 0, 0, 1, 1, 1])))
            let lid = ProjectSelectedPart(partID: "lid", name: "Lid", path: ["Lid"], solidIndex: 1)
            single = try ProjectDemonstration.resolve(title: "The lid", steps: [
                ProjectDemonstrationStepSpec(camera: ProjectDemonstrationCamera(target: [0.5, 0.5, 0.5], yaw: 1, elevation: 0.3,
                                                                                distance: 5),
                                             highlight: [ProjectDemonstrationHighlightGroup(parts: [lid])], transition: 1)
            ], version: version) { positions, _ in positions }
            multiple = try ProjectDemonstration.resolve(title: "Around the box", steps: [
                ProjectDemonstrationStepSpec(camera: ProjectDemonstrationCamera(target: [0.5, 0.5, 0.5], yaw: 1, elevation: 0.3,
                                                                                distance: 5),
                                             caption: "One side.", transition: 1, hold: 1),
                ProjectDemonstrationStepSpec(camera: ProjectDemonstrationCamera(target: [0.5, 0.5, 0.5], yaw: 2, elevation: 0.3,
                                                                                distance: 5),
                                             hide: ["base"], caption: "The other side.", transition: 1, hold: 1),
                ProjectDemonstrationStepSpec(highlight: [ProjectDemonstrationHighlightGroup(label: "A", parts: [lid])],
                                             caption: "The lid.", transition: 0, hold: 2)
            ], version: version) { positions, _ in positions }
            state.messages += [ChatMessage(role: "user", content: "Show me the box."),
                               ChatMessage(id: multipleID, role: "assistant", content: "Here it is.", phase: "response",
                                           demonstration: multiple),
                               ChatMessage(role: "user", content: "Which is the lid?"),
                               ChatMessage(id: singleID, role: "assistant", content: "This one.", phase: "response",
                                           demonstration: single)]
        }

        func cleanUp() {
            state.cancel()
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
