import AppKit
import simd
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

    /// The camera Stop gives back stands over the fit for the version's saved
    /// pose, not over the fit of the version when it is built again later.
    @MainActor
    func testTheCameraStopGivesBackDoesNotComeBackWithALaterBuild() async throws {
        let fixture = try Fixture(motion: true)
        defer { fixture.cleanUp() }
        let state = fixture.state
        state.revisions[0].jointPositions = ["slide": 3]
        func solve() async throws {
            XCTAssertTrue(state.isSolvingAssembly)
            for _ in 0..<1_000 where state.isSolvingAssembly { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(try XCTUnwrap(state.assemblyPose?.positions["slide"]), 3, accuracy: 1e-9)
        }
        state.selectRevision(fixture.firstID)
        try await solve()
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.update(mesh: state.mesh, mode: .edges, grid: false, command: ViewportCommand(.left), selectedSolids: [], hiddenSolids: [])
        state.viewportView = view
        let camera = view.userCameraRig
        state.startDemonstration(responseMessageID: fixture.singleID)
        state.endDemonstrationPlayback()
        XCTAssertEqual(state.selectedRevisionID, fixture.firstID)
        try await solve()
        XCTAssertEqual(state.viewportCommand?.action, .view(camera, section: nil))

        XCTAssertTrue(state.loadStoredRevision())
        try await solve()
        XCTAssertEqual(state.viewportCommand?.action, .fit)
        await state.prepareToQuit()
    }

    /// Playing switches to a version whose saved pose is still being solved.
    /// The first motion starts from that pose, not from the built one, also
    /// when another demonstration replaces the first meanwhile.
    @MainActor
    func testTheFirstMotionStartsFromTheVersionsSavedPose() async throws {
        for replaces in [false, true] {
            let fixture = try Fixture(motion: true)
            defer { fixture.cleanUp() }
            let state = fixture.state
            state.revisions[1].jointPositions = ["slide": -2]
            let slides = ProjectDemonstration(title: "Travel", revisionID: fixture.secondID, scriptedAspects: [.pose],
                                              steps: [ProjectDemonstrationStep(transition: 1, hold: 1, jointPositions: ["slide": 3]),
                                                      ProjectDemonstrationStep(transition: 0, hold: 1, jointPositions: ["slide": 3])])
            let slidesID = UUID()
            state.messages.append(ChatMessage(id: slidesID, role: "assistant", content: "It slides.", phase: "response",
                                              demonstrations: [slides]))
            state.selectRevision(fixture.firstID)
            if replaces { state.startDemonstration(responseMessageID: fixture.singleID) }
            state.startDemonstration(responseMessageID: slidesID)
            XCTAssertEqual(state.selectedRevisionID, fixture.secondID)
            XCTAssertTrue(state.isSolvingAssembly, "The saved pose is not shown yet.")
            func position() throws -> Double {
                try XCTUnwrap(state.demonstrationDisplay?.frame.jointPositions?["slide"])
            }
            XCTAssertEqual(try position(), -2, accuracy: 1e-12)
            // Halfway through an ease in and out.
            state.setDemonstrationTime(0.5)
            XCTAssertEqual(try position(), 0.5, accuracy: 1e-12)
            state.setDemonstrationTime(1)
            XCTAssertEqual(try position(), 3, accuracy: 1e-12)
            await state.prepareToQuit()
        }
    }

    @MainActor
    func testDoubleClickingEmptySpaceEndsAShownDemonstrationAndReturnsWithNothingSelected() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        state.selectRevision(fixture.firstID)
        state.selectedSolids = [0]
        state.startDemonstration(responseMessageID: fixture.singleID)
        XCTAssertEqual(state.selectedRevisionID, fixture.secondID)
        // The viewport deselects all, then ends the demonstration.
        state.clearSelections()
        state.endDemonstrationFromEmptySpace()
        XCTAssertNil(state.demonstrationDisplay)
        XCTAssertEqual(state.selectedRevisionID, fixture.firstID, "It returns to the version the user had.")
        XCTAssertEqual(state.selectedSolids, [], "The user's earlier selection stays deselected.")

        state.selectedSolids = [0]
        state.startDemonstration(responseMessageID: fixture.singleID)
        state.beginPartColorEdit(for: "base")
        XCTAssertFalse(state.allowsSelectionChanges)
        state.clearSelections()
        state.endDemonstrationFromEmptySpace()
        XCTAssertNil(state.demonstrationDisplay)
        XCTAssertEqual(state.selectedRevisionID, fixture.firstID)
        XCTAssertEqual(state.selectedSolids, [0], "An open editor held the selection, so it comes back as with Stop.")

        let second = try XCTUnwrap(state.revisions.firstIndex { $0.id == fixture.secondID })
        state.revisions[second].preview = nil
        state.startDemonstration(responseMessageID: fixture.singleID)
        XCTAssertNil(state.demonstrationDisplay)
        XCTAssertTrue(state.isDemonstrationLive(responseMessageID: fixture.singleID))
        state.endDemonstrationFromEmptySpace()
        XCTAssertTrue(state.isDemonstrationLive(responseMessageID: fixture.singleID),
                      "A demonstration still waiting for its version keeps waiting.")
        XCTAssertEqual(state.selectedRevisionID, fixture.secondID)
        await state.prepareToQuit()
    }

    @MainActor
    func testASiblingStartsDirectlyAndStopReturnsToWhatTheUserHad() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        try fixture.giveSingleResponseASibling()
        state.selectRevision(fixture.firstID)
        state.selectedSolids = [0]
        XCTAssertEqual(state.demonstrations(forResponse: fixture.singleID).map(\.title), ["The lid", "Around again"])
        XCTAssertTrue(state.canStartDemonstration(responseMessageID: fixture.singleID, index: 1))
        XCTAssertFalse(state.canStartDemonstration(responseMessageID: fixture.singleID, index: 2))

        state.startDemonstration(responseMessageID: fixture.singleID, index: 1)
        XCTAssertEqual(state.selectedRevisionID, fixture.secondID, "Starting switches to the demonstrations' version.")
        XCTAssertEqual(state.demonstrationDisplay?.index, 1)
        XCTAssertEqual(state.demonstrationDisplay?.demonstration.title, "Around again")
        XCTAssertTrue(state.isDemonstrationLive(responseMessageID: fixture.singleID, index: 1))
        XCTAssertFalse(state.isDemonstrationLive(responseMessageID: fixture.singleID), "Only one demonstration is live.")
        XCTAssertEqual(state.capturedRequestView()?.demonstration?.demonstrationID, "around",
                       "A request records which of the response's demonstrations shows.")

        state.advanceDemonstration(by: 1.5)
        state.startDemonstration(responseMessageID: fixture.singleID, index: 0)
        XCTAssertEqual(state.demonstrationDisplay?.index, 0, "A sibling replaces the shown demonstration directly.")
        XCTAssertEqual(state.demonstrationDisplay?.time, 0)
        XCTAssertEqual(state.selectedRevisionID, fixture.secondID)
        XCTAssertFalse(state.isDemonstrationLive(responseMessageID: fixture.singleID, index: 1))
        let request = try XCTUnwrap(state.capturedRequestView()?.demonstration)
        XCTAssertNil(request.demonstrationID, "The default demonstration has no ID.")
        XCTAssertEqual(request.responseMessageID, fixture.singleID)

        state.endDemonstrationPlayback()
        XCTAssertNil(state.demonstrationDisplay)
        XCTAssertEqual(state.selectedRevisionID, fixture.firstID, "Stop returns to the version the user had before the first.")
        XCTAssertEqual(state.selectedSolids, [0], "Stop gives back the user's selection.")
        await state.prepareToQuit()
    }

    @MainActor
    func testASiblingEasesInFromWhatIsShownAndTheViewportKeepsTheUsersCamera() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        try fixture.giveSingleResponseASibling()
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        state.viewportView = view
        func sync() {
            view.update(mesh: state.displayedMesh, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [],
                        demonstrationHiddenSolids: state.viewportDemonstrationHiddenSolids,
                        demonstrationView: state.viewportDemonstrationView)
        }
        sync()
        let user = ProjectDemonstrationCamera(view.cameraRig)
        state.startDemonstration(responseMessageID: fixture.singleID, index: 1)
        state.advanceDemonstration(by: 1.5)
        sync()
        let shown = ProjectDemonstrationCamera(view.cameraRig)
        XCTAssertNotEqual(shown, user)

        state.startDemonstration(responseMessageID: fixture.singleID, index: 0)
        let start = try XCTUnwrap(state.demonstrationDisplay?.frame.camera)
        for axis in 0..<3 { XCTAssertEqual(start.target[axis], shown.target[axis], accuracy: 1e-9) }
        XCTAssertEqual(start.yaw, shown.yaw, accuracy: 1e-9, "The sibling eases in from the camera shown, not the user's.")
        XCTAssertEqual(start.distance, shown.distance, accuracy: 1e-9)
        sync()
        XCTAssertEqual(ProjectDemonstrationCamera(view.userCameraRig), user, "The viewport still holds the user's camera for Stop.")
        state.advanceDemonstration(by: 1.1)
        sync()
        XCTAssertEqual(ProjectDemonstrationCamera(view.cameraRig), fixture.single.steps[0].camera)

        state.endDemonstrationPlayback()
        sync()
        XCTAssertNil(state.demonstrationDisplay)
        XCTAssertEqual(ProjectDemonstrationCamera(view.userCameraRig), user, "Stop gives back the user's camera.")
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

    /// The viewport hides a design while it prepares it, so the timeline of
    /// one it shows for the first time waits until it is done, and only then.
    @MainActor
    func testTheTimelineWaitsWhileTheViewportPreparesTheDesign() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        // Large enough to be prepared over many of the clock's ticks.
        let side = 300
        let line = (0...side).map { Double($0) / Double(side) }
        state.revisions[1].preview = PreviewMesh(
            vertices: line.flatMap { y in line.map { [$0, y, 0] } },
            triangles: (0..<side * side).flatMap { cell in
                let corner = cell / side * (side + 1) + cell % side
                return [[corner, corner + 1, corner + side + 1], [corner + 1, corner + side + 2, corner + side + 1]]
            },
            edges: [], bounds: [0, 0, 0, 1, 1, 1], volume: 0.1, area: 1, solids: 2, faces: 2, buildSeconds: 0, threads: 1,
            stepPath: fixture.directory.appendingPathComponent("large.step").path,
            triangleSolids: (0..<2 * side * side).map { $0 % 2 }, parts: fixture.parts)
        state.selectRevision(fixture.firstID)
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        state.viewportView = view
        func show() {
            view.update(mesh: state.displayedMesh, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [])
        }
        show()
        try await wait("The first design was not prepared.") { !view.isPreparingResources }

        state.startDemonstration(responseMessageID: fixture.multipleID)
        show()
        XCTAssertTrue(view.isPreparingResources)
        let start = ContinuousClock.now
        try await wait("The design was not prepared.") {
            if view.isPreparingResources { XCTAssertEqual(state.demonstrationDisplay?.time, 0) }
            return !view.isPreparingResources
        }
        XCTAssertGreaterThan(ContinuousClock.now - start, .milliseconds(50), "Too short a wait to show anything.")
        XCTAssertEqual(state.demonstrationDisplay?.isPlaying, true)
        try await wait("The timeline does not move.") { (state.demonstrationDisplay?.time ?? 0) > 0 }
        await state.prepareToQuit()
    }

    /// Nothing holds the timeline without a viewport, or when the viewport has
    /// nothing to prepare.
    @MainActor
    func testTheTimelineMovesWithoutADesignToPrepare() async throws {
        for (name, shows, empty) in [("no viewport", false, false), ("a prepared design", true, false), ("an empty design", true, true)] {
            let fixture = try Fixture()
            defer { fixture.cleanUp() }
            let state = fixture.state
            if empty {
                state.revisions[1].preview = PreviewMesh(
                    vertices: [], triangles: [], edges: [], bounds: [0, 0, 0, 1, 1, 1], volume: 0.1, area: 1, solids: 2, faces: 2, buildSeconds: 0,
                    threads: 1, stepPath: fixture.directory.appendingPathComponent("empty.step").path, parts: fixture.parts)
            }
            XCTAssertTrue(state.loadStoredRevision())
            let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            if shows {
                state.viewportView = view
                view.update(mesh: state.displayedMesh, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [])
                try await wait("\(name) was not prepared.") { !view.isPreparingResources }
            }
            state.startDemonstration(responseMessageID: fixture.multipleID)
            try await wait("The timeline does not move with \(name).") { (state.demonstrationDisplay?.time ?? 0) > 0 }
            await state.prepareToQuit()
        }
    }

    @MainActor
    private func wait(_ failure: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw LADError.message(failure) }
            try await Task.sleep(for: .milliseconds(1))
        }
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

    /// The viewport can change shape at any time: with its window, full
    /// screen or a pane beside it.
    @MainActor
    func testAScriptedCameraFitsTheViewportThroughoutADemonstration() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state, moves = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 600, height: 450))
        state.viewportView = view
        view.onCameraInput = { state.demonstrationCameraInput() }
        func sync() {
            view.update(mesh: state.displayedMesh, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [],
                        demonstrationView: state.viewportDemonstrationView)
        }
        /// Shows the state in a viewport `width` wide.
        func show(_ width: Double = 0) {
            if width > 0 { view.setFrameSize(NSSize(width: width, height: 450)); view.layout() }
            sync()
        }
        /// Every step's camera is scripted 5 from the box.
        func assertFits(_ message: String, line: UInt = #line) {
            for width in [600.0, 225, 900, 150] {
                show(width)
                let half = 19 * Double.pi / 180, narrower = atan(tan(half) * min(width / 450, 1))
                XCTAssertEqual(view.cameraRig.distance, 5 * sin(half) / sin(narrower), accuracy: 1e-9, "\(message), \(width) wide", line: line)
            }
        }
        func assertStays(_ before: CameraRig, _ message: String, line: UInt = #line) {
            guard moves else { return }
            show()
            let shown = view.cameraRig
            XCTAssertEqual(simd_distance(shown.target, before.target), 0, accuracy: 1e-9, message, line: line)
            for (value, other) in [(shown.distance, before.distance), (shown.yaw, before.yaw), (shown.elevation, before.elevation)] {
                XCTAssertEqual(value, other, accuracy: 1e-9, message, line: line)
            }
        }
        for width in [600.0, 225] {
            show(width)
            let user = view.cameraRig
            state.startDemonstration(responseMessageID: fixture.multipleID)
            assertStays(user, "It starts from the user's camera.")
            XCTAssertEqual(state.demonstrationDisplay?.demonstration, fixture.multiple)
            state.advanceDemonstration(by: 1.5)
            assertFits("The first step")
            state.pauseDemonstration()
            assertFits("Paused")

            show(width)
            var before = view.cameraRig
            state.showDemonstrationStep(1)
            assertStays(before, "The next step starts from the camera shown.")
            state.advanceDemonstration(by: 0.4)
            assertFits("The next step")
            state.playDemonstration()
            state.advanceDemonstration(by: 20)
            XCTAssertEqual(state.demonstrationDisplay?.isAtEnd, true)
            assertFits("The end")

            show(width)
            before = view.cameraRig
            state.playDemonstration()
            assertStays(before, "Play Again starts from the camera shown.")
            state.advanceDemonstration(by: 1.5)
            assertFits("Played again")

            show(width)
            view.scrollWheel(with: try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 40, wheel2: 0,
                                                         wheel3: 0).flatMap(NSEvent.init(cgEvent:))))
            let moved = view.cameraRig
            // At once, and once the state has told the viewport that the user has the camera.
            for size in [width == 600 ? 225 : 600, width] {
                view.setFrameSize(NSSize(width: size, height: 450)); view.layout()
                XCTAssertEqual(view.cameraRig, moved, "The user moved it.")
                show(size)
                XCTAssertEqual(view.cameraRig, moved, "The user moved it.")
            }
            state.playDemonstration()
            assertStays(moved, "Play starts from the user's camera.")
            state.advanceDemonstration(by: 0.4)
            assertFits("Back from the user's camera")

            state.endDemonstrationPlayback()
            show(width)
            XCTAssertEqual(ProjectDemonstrationCamera(view.userCameraRig), ProjectDemonstrationCamera(user), "Stop gives back the user's camera.")
        }
        await state.prepareToQuit()
    }

    @MainActor
    func testControlsForScriptedAspectsShowTheDemonstrationReadOnly() async throws {
        let fixture = try Fixture(motion: true)
        defer { fixture.cleanUp() }
        let state = fixture.state
        let slide = try XCTUnwrap(state.mesh?.assemblyMotion?.joints.first)
        XCTAssertEqual(state.jointPosition(slide), 0)
        state.startDemonstration(responseMessageID: fixture.multipleID)
        XCTAssertEqual(state.demonstrationScriptedAspects, [.camera, .pose, .visibility, .highlight])
        XCTAssertEqual(state.scriptedHiddenSolids, [], "The first step shows every part.")
        state.advanceDemonstration(by: 2.5)
        XCTAssertEqual(state.scriptedHiddenSolids, [0])
        try await waitForPose(state)
        let shown = state.jointPosition(slide)
        XCTAssertGreaterThan(shown, 0, "Motion shows the demonstration's pose.")
        XCTAssertLessThan(shown, 2)

        state.hideParts([1]); state.togglePartVisibility([1]); state.showAllParts(); state.setHiddenSolids([1])
        state.selectedSolids = [1]
        state.hideSelectedParts()
        XCTAssertEqual(state.hiddenSolids, [], "Part visibility is read-only while scripted.")
        state.setJointPosition(slide.id, to: 4)
        state.resetAssemblyMotion()
        XCTAssertEqual(state.revisions.first { $0.id == fixture.secondID }?.jointPositions, nil,
                       "Motion is read-only while scripted.")

        state.endDemonstrationPlayback()
        XCTAssertEqual(state.demonstrationScriptedAspects, [])
        XCTAssertNil(state.scriptedHiddenSolids)
        XCTAssertEqual(state.jointPosition(slide), 0, "Stopping gives back the user's pose.")
        state.hideParts([1])
        XCTAssertEqual(state.hiddenSolids, [1])
        await state.prepareToQuit()
    }

    /// A follower a table indexes, as a Geneva wheel is, and the joints of a
    /// closed mechanism are not halfway between two steps when their driver is.
    @MainActor
    func testMotionShowsFollowersAndClosedMechanismsWhereTheViewportDoes() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        let geneva = AssemblyMotion(grounded: ["base"], connectors: [
            .init(id: "a", part: "base", origin: [0, 0, 0]), .init(id: "b", part: "crank", origin: [0, 0, 0]),
            .init(id: "c", part: "base", origin: [10, 0, 0]), .init(id: "d", part: "wheel", origin: [10, 0, 0])
        ], joints: [.init(id: "turn", name: "Crank", type: .revolute, parent: "a", child: "b"),
                    .init(id: "index", name: "Wheel", type: .revolute, parent: "c", child: "d")],
           couplings: [.table(id: "geneva", driver: "turn", follower: "index", samples: [[0, 0], [240, 0]], period: 360, advance: 90)])
        let parts = ["base", "crank", "wheel"].enumerated().map { PartNode(id: $1, name: $1, solidIndices: [$0]) }
        try show([0, 360], of: "turn", geneva, parts: parts, in: fixture)
        for (progress, crank, wheel) in [(0.25, 56.25, 0.0), (0.5, 180, 0), (0.75, 303.75, 47.8125), (1, 360, 90)] {
            state.setDemonstrationMoment(ProjectDemonstrationMoment(step: 1, elapsed: progress))
            try await waitForPose(state)
            XCTAssertEqual(state.jointPosition(geneva.joints[0]), crank, accuracy: 1e-9)
            XCTAssertEqual(state.jointPosition(geneva.joints[1]), wheel, accuracy: 1e-9, "The wheel rests until the crank has turned 240°.")
            let matrix = state.viewportSolidTransforms[2] ?? AssemblyPose.identityTransform
            XCTAssertEqual(atan2(matrix[4], matrix[0]) * 180 / .pi, wheel, accuracy: 1e-9, "The viewport's wheel.")
        }

        let linkage = PlanarLinkage.sliderCrank(at: 30), crank = linkage.motion.joints[0]
        let slide = try XCTUnwrap(linkage.motion.joints.first { $0.id == "slide" })
        let piston = try XCTUnwrap(linkage.parts.first { $0.id == "piston" }?.solidIndices.first)
        try show([0, 90], of: "crank", linkage.motion, parts: linkage.parts, in: fixture)
        for progress in [0.2, 0.5, 0.7] {
            state.setDemonstrationMoment(ProjectDemonstrationMoment(step: 1, elapsed: progress))
            try await waitForPose(state)
            let travel = PlanarLinkage.pistonX(30 + state.jointPosition(crank)) - PlanarLinkage.pistonX(30)
            XCTAssertEqual(state.jointPosition(slide), travel, accuracy: 1e-5, "The piston where the shown crank puts it.")
            XCTAssertEqual((state.viewportSolidTransforms[piston] ?? AssemblyPose.identityTransform)[3], travel, accuracy: 1e-5, "The viewport's piston.")
        }
        state.endDemonstrationPlayback()
        XCTAssertEqual(state.jointPosition(crank), 0, "Stopping gives back the user's pose.")
        await state.prepareToQuit()
    }

    /// A cam's follower stands where it did after a full turn, so both steps
    /// measure the same. On the way its dimension shows only while it holds.
    @MainActor
    func testADimensionLeavesWhileItsPartsStandElsewhere() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        let cam = AssemblyMotion(grounded: ["base"], connectors: [
            .init(id: "a", part: "base", origin: [0, 0, 0]), .init(id: "b", part: "cam", origin: [0, 0, 0]),
            .init(id: "c", part: "base", origin: [0, 0, 0]), .init(id: "d", part: "follower", origin: [0, 0, 0])
        ], joints: [.init(id: "turn", name: "Cam", type: .revolute, parent: "a", child: "b"),
                    .init(id: "lift", name: "Lift", type: .slider, parent: "c", child: "d")],
           couplings: [.table(id: "profile", driver: "turn", follower: "lift", samples: [[0, 0], [90, 0], [180, 10], [270, 0]], period: 360)])
        let parts = ["base", "cam", "follower"].enumerated().map { PartNode(id: $1, name: $1, solidIndices: [$0]) }
        func end(_ solid: Int, _ point: [Double]) -> ProjectDemonstrationDimension.End {
            .init(part: ProjectSelectedPart(partID: parts[solid].id, name: parts[solid].name, path: [parts[solid].name], solidIndex: solid), point: point)
        }
        let gap = ProjectDemonstrationDimension(label: "Gap", from: end(0, [0, 0, 1]), to: end(2, [0, 0, 3]), value: 2)
        let still = ProjectDemonstrationDimension(from: end(0, [5, 0, 1]), to: end(1, [0, 0, 1]), value: 5)
        try show([0, 360], of: "turn", cam, parts: parts, in: fixture, dimensions: [gap, still])
        XCTAssertEqual(state.demonstrationDisplay?.frame.dimensions, [gap, still])
        // The cam turns to 56.25°, 180°, 303.75° and 360°.
        for (progress, shown) in [(0.25, [gap, still]), (0.5, [still]), (0.75, [gap, still]), (1, [gap, still])] {
            state.setDemonstrationMoment(ProjectDemonstrationMoment(step: 1, elapsed: progress))
            try await waitForPose(state)
            XCTAssertEqual(state.demonstrationDisplay?.frame.dimensions, shown, "\(progress)")
            XCTAssertEqual(state.viewportAgentHighlight.dimensions.map(\.text), shown.map(\.text), "\(progress)")
        }
        state.endDemonstrationPlayback()
        await state.prepareToQuit()
    }

    @MainActor
    func testKeysControlAShownDemonstration() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        XCTAssertFalse(state.handleDemonstrationKey(.stop), "Without a demonstration the keys keep their usual meaning.")
        state.startDemonstration(responseMessageID: fixture.singleID)
        XCTAssertFalse(state.handleDemonstrationKey(.playPause), "A single step has no timeline.")
        XCTAssertFalse(state.handleDemonstrationKey(.next))
        XCTAssertTrue(state.handleDemonstrationKey(.stop))
        XCTAssertNil(state.demonstrationDisplay)

        state.startDemonstration(responseMessageID: fixture.multipleID)
        XCTAssertTrue(state.handleDemonstrationKey(.playPause))
        XCTAssertEqual(state.demonstrationDisplay?.isPlaying, false)
        XCTAssertTrue(state.handleDemonstrationKey(.next))
        XCTAssertEqual(state.demonstrationDisplay?.frame.step, 1)
        XCTAssertTrue(state.handleDemonstrationKey(.previous))
        XCTAssertEqual(state.demonstrationDisplay?.frame.step, 0)

        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        var keys = [ViewportDemonstrationKey]()
        view.onDemonstrationKey = { keys.append($0); return state.handleDemonstrationKey($0) }
        for (code, character) in [(UInt16(49), " "), (124, "\u{F703}"), (53, "\u{1B}")] {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                       windowNumber: 0, context: nil, characters: character,
                                                       charactersIgnoringModifiers: character, isARepeat: false, keyCode: code))
            view.keyDown(with: event)
        }
        XCTAssertEqual(keys, [.playPause, .next, .stop])
        XCTAssertNil(state.demonstrationDisplay, "Escape stops it.")

        state.startDemonstration(responseMessageID: fixture.multipleID)
        state.newProject()
        XCTAssertNil(state.demonstrationDisplay, "Closing the design ends it.")
        await state.prepareToQuit()
    }

    @MainActor
    func testReduceMotionCutsBetweenScriptedCameras() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let demonstration = fixture.multiple
        let moment = demonstration.moment(ofStep: 1, transitionProgress: 0.5)
        let display = ProjectDemonstrationDisplay(responseMessageID: UUID(), index: 0, demonstration: demonstration, moment: moment,
            frame: demonstration.frame(at: moment, entry: ProjectDemonstrationEntry(camera: CameraRig())))
        XCTAssertEqual(display.viewportCamera(reducingMotion: true), demonstration.steps[1].camera)
        XCTAssertNotEqual(display.viewportCamera(reducingMotion: false), demonstration.steps[1].camera,
                          "Without Reduce Motion the camera flies between steps.")
    }

    @MainActor
    func testARequestRecordsTheShownDemonstrationApartFromTheSelection() async throws {
        let fixture = try Fixture(motion: true)
        defer { fixture.cleanUp() }
        let state = fixture.state
        state.selectedSolids = [1]
        XCTAssertNil(state.capturedRequestView()?.demonstration)

        state.startDemonstration(responseMessageID: fixture.multipleID)
        state.pauseDemonstration()
        state.showDemonstrationStep(1)
        let deadline = ContinuousClock.now + .seconds(5)
        while state.demonstrationDisplay?.pose == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let shown = try XCTUnwrap(state.capturedRequestView())
        XCTAssertNoThrow(try shown.validate())
        XCTAssertEqual(shown.demonstration, ProjectRequestDemonstration(responseMessageID: fixture.multipleID, step: 1))
        XCTAssertEqual(shown.hiddenSolids, [0], "The request records the parts the demonstration hides.")
        XCTAssertEqual(shown.hiddenPartIDs, ["base"])
        XCTAssertEqual(shown.jointPositions?["slide"] ?? .nan, 3, accuracy: 1e-9, "The request records the shown pose.")
        XCTAssertEqual(shown.parts.map(\.partID), ["lid"], "The user's selection stays the user's.")
        XCTAssertEqual(state.hiddenSolids, [])

        state.showDemonstrationStep(2)
        let highlighted = try XCTUnwrap(state.capturedRequestView())
        XCTAssertNoThrow(try highlighted.validate())
        XCTAssertEqual(highlighted.demonstration?.step, 2)
        XCTAssertEqual(highlighted.demonstration?.highlight?.map(\.label), ["A"])
        XCTAssertEqual(highlighted.demonstration?.highlight?.first?.parts.map(\.partID), ["lid"])
        XCTAssertEqual(highlighted.parts.map(\.partID), ["lid"], "The agent highlight is kept apart from the selection.")

        state.prompt = "Why is the lid there?"
        state.isWorking = true
        state.submit()
        XCTAssertEqual(state.queuedRequests.last?.requestView?.demonstration?.responseMessageID, fixture.multipleID,
                       "A request sent while a demonstration shows records it.")
        state.cancel()
        await state.prepareToQuit()
    }

    /// Characters that show nothing themselves belong to the labels of many languages.
    @MainActor
    func testARequestIsSentWhateverTheShownLabelsRead() async throws {
        for label in ["\u{0645}\u{06CC}\u{200C}\u{062E}\u{0648}\u{0627}\u{0647}\u{0645}", "Soft\u{00AD}hyphen", "\u{2067}\u{05E9}\u{05DC}\u{05D5}\u{05DD}\u{2069}",
                      String(repeating: "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}", count: 12)] {
            let fixture = try Fixture()
            defer { fixture.cleanUp() }
            let state = fixture.state
            let index = try XCTUnwrap(state.messages.firstIndex { $0.id == fixture.singleID })
            state.messages[index].demonstrations?[0].steps[0].highlight?[0].label = label
            try state.messages[index].demonstrations?[0].validate()
            state.startDemonstration(responseMessageID: fixture.singleID)
            XCTAssertEqual(state.viewportAgentHighlight.groups.map(\.label), [label])
            state.prompt = "What is that?"
            state.isWorking = true
            state.submit()
            XCTAssertNil(state.error, label.debugDescription)
            XCTAssertEqual(state.queuedRequests.last?.requestView?.demonstration?.highlight?.map(\.label), [label])
            let saved = try ProjectStore.decode(ProjectStore.encode(LADProject(messages: [], revisions: [], selectedRevisionID: nil,
                                                                               queuedRequests: state.queuedRequests)))
            XCTAssertEqual(saved.queuedRequests?.last?.requestView, state.queuedRequests.last?.requestView)
            state.cancel()
            await state.prepareToQuit()
        }
    }

    // MARK: Viewport

    @MainActor
    func testAScriptedCameraStandsOverANewDisplaysFitAndOtherCommandsAreCameraInput() async throws {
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
        let deadline = ContinuousClock.now + .seconds(2)
        while inputs == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(inputs, 1, "A command under a scripted camera is the user's camera input.")
    }

    @MainActor
    func testAnUnchangedScriptedCameraComesBackOnceTheUserNoLongerHasTheCamera() throws {
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let mesh = plate(path: "/tmp/demonstration-playback-a.step")
        let scripted = ProjectDemonstrationCamera(target: [0.5, 0, 0], yaw: 0.4, elevation: 0.2, distance: 9)
        func show(_ demonstration: CADViewportDemonstrationView) {
            view.update(mesh: mesh, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [],
                        demonstrationView: demonstration)
        }
        show(CADViewportDemonstrationView(camera: scripted))
        XCTAssertEqual(ProjectDemonstrationCamera(view.cameraRig), scripted)
        let scroll = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 40, wheel2: 0,
                                           wheel3: 0).flatMap(NSEvent.init(cgEvent:)))
        view.scrollWheel(with: scroll)
        let moved = ProjectDemonstrationCamera(view.cameraRig)
        XCTAssertNotEqual(moved, scripted)

        show(CADViewportDemonstrationView(camera: scripted, leftScriptedCamera: true))
        XCTAssertEqual(ProjectDemonstrationCamera(view.cameraRig), moved, "The user's camera stays while they have it.")
        show(CADViewportDemonstrationView(camera: scripted))
        XCTAssertEqual(ProjectDemonstrationCamera(view.cameraRig), scripted, "Playing again shows the scripted camera.")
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

    /// Waits until the viewport shows the demonstration's pose at its moment.
    @MainActor
    private func waitForPose(_ state: AppState) async throws {
        func solved() -> Bool { state.demonstrationDisplay.map { $0.poseRequest == $0.frame.jointPositions } ?? false }
        let deadline = ContinuousClock.now + .seconds(5)
        while !solved(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(solved())
    }

    /// Shows a demonstration on an assembly moving like `motion`: a step at each of the driver's `positions`.
    @MainActor
    private func show(_ positions: [Double], of driver: String, _ motion: AssemblyMotion, parts: [PartNode], in fixture: Fixture,
                      dimensions: [ProjectDemonstrationDimension] = []) throws {
        let state = fixture.state
        let revision = try XCTUnwrap(state.revisions.firstIndex { $0.id == fixture.secondID })
        let message = try XCTUnwrap(state.messages.firstIndex { $0.id == fixture.singleID })
        state.stopDemonstration()
        var mesh = try XCTUnwrap(state.revisions[revision].preview)
        mesh.solids = parts.count
        mesh.parts = parts
        mesh.assemblyMotion = motion
        mesh.assemblyPose = try motion.solve(parts: parts)
        state.revisions[revision].preview = mesh
        state.revisions[revision].parts = parts
        XCTAssertTrue(state.loadStoredRevision())
        var demonstration = try ProjectDemonstration.resolve(title: "Turning", steps: positions.map {
            ProjectDemonstrationStepSpec(jointPositions: [driver: $0], transition: $0 == positions[0] ? 0 : 1, hold: 1)
        }, version: ProjectDemonstrationVersion(revisionID: fixture.secondID, parts: parts, preview: mesh, pose: mesh.assemblyPose)) {
            try motion.move(parts: parts, from: $0, to: $1, driving: $2)
        }
        if !dimensions.isEmpty {
            demonstration.scriptedAspects.append(.dimensions)
            for index in demonstration.steps.indices { demonstration.steps[index].dimensions = dimensions }
        }
        state.messages[message].demonstrations = [demonstration]
        XCTAssertTrue(state.showDemonstration(responseMessageID: fixture.singleID))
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

        init(motion: Bool = false) throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-demonstration-playback-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), python: "/missing/python",
                             thumbnailRenderer: { _, _ in throw CancellationError() }, defaults: TestPreferences().defaults)
            state.newProjectWithSubmittedRequest()
            let parts = parts, directory = directory
            let assembly = motion ? AssemblyMotion(grounded: ["base"], connectors: [
                .init(id: "a", part: "base", origin: [0, 0, 0], xAxis: [0, 1, 0], zAxis: [1, 0, 0]),
                .init(id: "b", part: "lid", origin: [0, 0, 0], xAxis: [0, 1, 0], zAxis: [1, 0, 0])], joints: [
                    .init(id: "slide", name: "Travel", type: .slider, parent: "a", child: "b", limits: [-5, 5])]) : nil
            func preview(_ name: String) throws -> PreviewMesh {
                var mesh = PreviewMesh(vertices: [[0, 0, 0], [1, 0, 0], [0, 1, 0]], triangles: [[0, 1, 2], [0, 1, 2]], edges: [],
                                       bounds: [0, 0, 0, 1, 1, 1], volume: 0.1, area: 1, solids: 2, faces: 2, buildSeconds: 0,
                                       threads: 1, stepPath: directory.appendingPathComponent("\(name).step").path,
                                       triangleSolids: [0, 1], parts: parts)
                mesh.assemblyMotion = assembly
                mesh.assemblyPose = try assembly?.solve(parts: parts)
                return mesh
            }
            let first = ProjectRevision(model: model, preview: try preview("first"), parts: parts)
            let second = ProjectRevision(model: model, preview: try preview("second"), parts: parts)
            firstID = first.id
            secondID = second.id
            state.revisions = [first, second]
            state.selectedRevisionID = second.id
            XCTAssertTrue(state.loadStoredRevision())

            let version = ProjectDemonstrationVersion(revisionID: second.id, parts: parts, bounds: [0, 0, 0, 1, 1, 1],
                jointPositions: motion ? ["slide": 0] : [:])
            let lid = ProjectSelectedPart(partID: "lid", name: "Lid", path: ["Lid"], solidIndex: 1)
            single = try ProjectDemonstration.resolve(title: "The lid", steps: [
                ProjectDemonstrationStepSpec(camera: .exactly(ProjectDemonstrationCamera(target: [0.5, 0.5, 0.5], yaw: 1, elevation: 0.3,
                                                                                         distance: 5)),
                                             highlight: [ProjectDemonstrationHighlightGroup(parts: [lid])], transition: 1)
            ], version: version) { positions, requested, _ in AssemblyPose(positions: positions.merging(requested) { $1 }, solidTransforms: [:]) }
            multiple = try ProjectDemonstration.resolve(title: "Around the box", steps: [
                ProjectDemonstrationStepSpec(camera: .exactly(ProjectDemonstrationCamera(target: [0.5, 0.5, 0.5], yaw: 1, elevation: 0.3,
                                                                                         distance: 5)),
                                             caption: "One side.", transition: 1, hold: 1),
                ProjectDemonstrationStepSpec(camera: .exactly(ProjectDemonstrationCamera(target: [0.5, 0.5, 0.5], yaw: 2, elevation: 0.3,
                                                                                         distance: 5)),
                                             jointPositions: motion ? ["slide": 3] : nil,
                                             hide: ["base"], caption: "The other side.", transition: 1, hold: 1),
                ProjectDemonstrationStepSpec(highlight: [ProjectDemonstrationHighlightGroup(label: "A", parts: [lid])],
                                             caption: "The lid.", transition: 0, hold: 2)
            ], version: version) { positions, requested, driving in
                try assembly?.move(parts: parts, from: positions, to: requested, driving: driving)
                    ?? AssemblyPose(positions: positions.merging(requested) { $1 }, solidTransforms: [:])
            }
            state.messages += [ChatMessage(role: "user", content: "Show me the box."),
                               ChatMessage(id: multipleID, role: "assistant", content: "Here it is.", phase: "response",
                                           demonstrations: [multiple]),
                               ChatMessage(role: "user", content: "Which is the lid?"),
                               ChatMessage(id: singleID, role: "assistant", content: "This one.", phase: "response",
                                           demonstrations: [single])]
        }

        /// The latest response carries a second demonstration, the timeline under its own ID and title.
        func giveSingleResponseASibling() throws {
            var sibling = multiple
            sibling.id = "around"
            sibling.title = "Around again"
            let index = try XCTUnwrap(state.messages.firstIndex { $0.id == singleID })
            state.messages[index].demonstrations = [single, sibling]
        }

        func cleanUp() {
            state.cancel()
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
