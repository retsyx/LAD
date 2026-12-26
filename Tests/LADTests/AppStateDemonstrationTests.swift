import AppKit
import XCTest
@testable import LAD

/// A shown demonstration is a display layer: the viewport takes its scripted
/// aspects while the user's own state, saved design, autosaves, thumbnails
/// and undo log stay untouched, and stopping gives the view back.
final class AppStateDemonstrationTests: XCTestCase {
    private let camera = ProjectDemonstrationCamera(target: [0.1, 0.1, 0.1], yaw: -2, elevation: 0.3, distance: 4)
    private let lidFace = CADFeatureID(kind: .face, solidIndex: 2, localIndex: 0)

    @MainActor
    func testShowingAndStoppingNeverChangeTheUsersState() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        state.selectedSolids = [0]
        state.hiddenSolids = [1]
        state.selectFeatures([lidFace])
        XCTAssertEqual(state.selectedFeatures, [lidFace])
        try await waitUntilSaved(state)
        let saves = state.startedSaves, thumbnails = state.projectThumbnailWork.scheduledRenders
        let revisions = try ProjectArchive.split(LADProject(messages: [], revisions: state.revisions, selectedRevisionID: nil)).metadata
        let pose = state.assemblyPose, transforms = state.displayedSolidTransforms

        XCTAssertTrue(state.showDemonstration(responseMessageID: fixture.responseID, at: 1.5))
        XCTAssertEqual(state.demonstrationDisplay?.frame.step, 0)
        XCTAssertEqual(state.viewportDemonstrationHiddenSolids, [2],
                       "The scripted visibility replaces the user's, and the highlighted part is never hidden.")
        XCTAssertEqual(state.viewportAgentHighlight.solids, [1])
        XCTAssertEqual(state.viewportAgentHighlight.groups.map(\.label), ["A"])
        XCTAssertEqual(state.viewportDemonstrationView,
                       CADViewportDemonstrationView(camera: fixture.demonstration.steps[0].camera, scriptsSection: true))
        XCTAssertEqual(fixture.demonstration.steps[0].camera?.target, camera.target)
        XCTAssertEqual(state.viewportSolidTransforms, transforms, "The first step leaves the pose at the user's.")
        XCTAssertFalse(state.canManipulateAssembly, "Parts are not grabbed while a demonstration scripts the pose.")

        state.setDemonstrationTime(3)
        XCTAssertEqual(state.demonstrationDisplay?.frame.step, 1)
        XCTAssertEqual(state.viewportGhostedSolids, [0])
        let sliding = try XCTUnwrap(state.viewportDemonstrationView?.section)
        XCTAssertEqual(sliding.normal, SIMD3(0, 1, 0))
        XCTAssertGreaterThan(sliding.origin.y, 0.4, "The cut slides in from outside the design.")
        try await waitUntil { state.demonstrationDisplay?.pose != nil }
        let shownSlide = try XCTUnwrap(state.demonstrationDisplay?.frame.jointPositions?["slide"])
        XCTAssertGreaterThan(shownSlide, 0)
        XCTAssertLessThan(shownSlide, 3)
        XCTAssertEqual(state.demonstrationDisplay?.pose?.positions["slide"] ?? .nan, shownSlide, accuracy: 1e-9)
        XCTAssertNotEqual(state.viewportSolidTransforms, transforms, "The viewport shows the frame's pose.")
        state.setDemonstrationTime(100)
        XCTAssertEqual(state.demonstrationDisplay?.time, fixture.demonstration.duration)
        XCTAssertEqual(state.demonstrationDisplay?.isAtEnd, true)
        XCTAssertEqual(state.viewportDemonstrationView?.section, fixture.section.plane)

        func assertUserStateUnchanged(_ moment: String) {
            XCTAssertEqual(state.selectedSolids, [0], moment)
            XCTAssertEqual(state.selectedFeatures, [lidFace], moment)
            XCTAssertEqual(state.hiddenSolids, [1], moment)
            XCTAssertEqual(state.assemblyPose, pose, moment)
            XCTAssertEqual(state.displayedSolidTransforms, transforms, moment)
            XCTAssertEqual(try? ProjectArchive.split(LADProject(messages: [], revisions: state.revisions, selectedRevisionID: nil)).metadata,
                           revisions, moment)
            XCTAssertFalse(state.hasUnsavedChanges, moment)
        }
        assertUserStateUnchanged("While shown")
        state.stopDemonstration()
        XCTAssertNil(state.demonstrationDisplay)
        XCTAssertNil(state.viewportDemonstrationHiddenSolids)
        XCTAssertNil(state.viewportDemonstrationView)
        XCTAssertTrue(state.viewportAgentHighlight.isEmpty)
        XCTAssertTrue(state.viewportGhostedSolids.isEmpty)
        XCTAssertEqual(state.viewportSolidTransforms, transforms)
        XCTAssertTrue(state.canManipulateAssembly)
        assertUserStateUnchanged("After stopping")
        // Outlast the autosave debounce.
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(state.startedSaves, saves, "A demonstration must never autosave.")
        XCTAssertEqual(state.projectThumbnailWork.scheduledRenders, thumbnails, "A demonstration must never render a thumbnail.")
        await state.prepareToQuit()
    }

    @MainActor
    func testADemonstrationShowsOnlyWithItsVersionAndEndsWhenItLeaves() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        XCTAssertFalse(state.showDemonstration(responseMessageID: UUID()))
        XCTAssertFalse(state.showDemonstration(responseMessageID: fixture.requestID), "Only responses carry demonstrations.")
        let other = ProjectRevision(model: fixture.model, preview: fixture.preview, parts: fixture.parts)
        state.revisions.append(other)
        state.selectRevision(other.id)
        XCTAssertFalse(state.canShowDemonstration(responseMessageID: fixture.responseID))
        XCTAssertFalse(state.showDemonstration(responseMessageID: fixture.responseID),
                       "Another version must be switched to first.")
        state.selectRevision(fixture.revisionID)
        XCTAssertTrue(state.canShowDemonstration(responseMessageID: fixture.responseID))

        XCTAssertTrue(state.showDemonstration(responseMessageID: fixture.responseID))
        let first = try XCTUnwrap(state.demonstrationDisplay?.id)
        XCTAssertTrue(state.showDemonstration(responseMessageID: fixture.responseID, at: 2))
        XCTAssertNotEqual(state.demonstrationDisplay?.id, first, "Showing again replaces the shown demonstration.")
        state.selectRevision(other.id)
        XCTAssertNil(state.demonstrationDisplay, "A version switch ends it.")

        state.selectRevision(fixture.revisionID)
        XCTAssertTrue(state.showDemonstration(responseMessageID: fixture.responseID))
        state.printLayoutView = true
        XCTAssertNil(state.demonstrationDisplay, "A 3D printing view ends it.")
        XCTAssertFalse(state.canShowDemonstration(responseMessageID: fixture.responseID))
        state.printLayoutView = false
        await state.prepareToQuit()
    }

    @MainActor
    func testDimensionsShowOverTheUsersViewAndAreRecordedWithARequest() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        state.hiddenSolids = [0]
        let base = ProjectSelectedPart(partID: "base", name: "Base", path: ["Base"], solidIndex: 0)
        let loose = ProjectSelectedPart(partID: "loose", name: "Loose", path: ["Loose"], solidIndex: 2)
        let dimension = ProjectDemonstrationDimension(label: "Gap", from: .init(part: base, point: [0.2, 0.1, 0.1]),
                                                      to: .init(part: loose, point: [0, 0.1, 0.1]), value: 0.4)
        let response = try XCTUnwrap(state.messages.firstIndex { $0.id == fixture.responseID })
        state.messages[response].demonstrations = [ProjectDemonstration(title: "The gap", revisionID: fixture.revisionID,
            scriptedAspects: [.dimensions], steps: [ProjectDemonstrationStep(transition: 0, hold: 2, dimensions: [dimension])])]
        XCTAssertTrue(state.showDemonstration(responseMessageID: fixture.responseID))
        XCTAssertEqual(state.viewportAgentHighlight.dimensions, [CADAgentHighlight.Dimension(text: "Gap 0.4 mm",
            fromSolid: 0, from: SIMD3(0.2, 0.1, 0.1), toSolid: 2, to: SIMD3(0, 0.1, 0.1))])
        XCTAssertEqual(state.viewportDemonstrationHiddenSolids, [], "A dimensioned part is shown, the user's other choices kept.")
        XCTAssertEqual(state.demonstrationScriptedAspects, [.dimensions])
        XCTAssertNil(state.scriptedHiddenSolids, "Dimensions leave the parts list to the user.")
        let view = try XCTUnwrap(state.capturedRequestView())
        XCTAssertEqual(view.demonstration?.dimensions, [dimension])
        XCTAssertNoThrow(try view.validate())
        state.stopDemonstration()
        XCTAssertTrue(state.viewportAgentHighlight.dimensions.isEmpty)
        XCTAssertEqual(state.hiddenSolids, [0])
        await state.prepareToQuit()
    }

    @MainActor
    func testAnExplodeDisplacesPartsForDisplayOnly() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        let transforms = state.displayedSolidTransforms
        let response = try XCTUnwrap(state.messages.firstIndex { $0.id == fixture.responseID })
        state.messages[response].demonstrations = [ProjectDemonstration(title: "Apart", revisionID: fixture.revisionID,
            scriptedAspects: [.explode], steps: [ProjectDemonstrationStep(transition: 0, hold: 2, explodeOffsets: ["arm": [0, 0, 5]])])]
        XCTAssertTrue(state.showDemonstration(responseMessageID: fixture.responseID))
        let arm = try XCTUnwrap(state.viewportSolidTransforms[1])
        XCTAssertEqual(arm[11], (transforms[1] ?? AssemblyPose.identityTransform)[11] + 5, accuracy: 1e-12,
                       "The viewport shows the part displaced after its pose.")
        XCTAssertEqual(state.viewportSolidTransforms[0], transforms[0])
        XCTAssertEqual(state.measuredSolidTransforms, transforms, "Measurements never follow an explode.")
        XCTAssertEqual(state.displayedSolidTransforms, transforms)
        XCTAssertFalse(state.canManipulateAssembly, "Parts are not grabbed while a demonstration displaces them.")
        XCTAssertEqual(state.capturedRequestView()?.demonstration?.explodeOffsets, ["arm": [0, 0, 5]])
        XCTAssertEqual(state.capturedRequestView()?.jointPositions, state.assemblyPose.map { fixture.preview.assemblyMotion!
            .independentPositions($0.positions) }, "A request records the pose apart from the explode.")
        state.stopDemonstration()
        XCTAssertEqual(state.viewportSolidTransforms, transforms)
        XCTAssertTrue(state.canManipulateAssembly)
        await state.prepareToQuit()
    }

    @MainActor
    func testACutSlidesInAndOutFromOutsideEveryPartWhereItIsShown() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state, identity = AssemblyPose.identityTransform
        let cut = ProjectRequestSection(CADSectionPlane(center: SIMD3(0.1, 0, 0), origin: SIMD3(0.1, 0, 0), normal: SIMD3(1, 0, 0),
                                                        horizontal: SIMD3(0, 1, 0))!)
        let response = try XCTUnwrap(state.messages.firstIndex { $0.id == fixture.responseID })
        func step(_ slide: Double, _ loose: Double, _ section: ProjectRequestSection?) -> ProjectDemonstrationStep {
            ProjectDemonstrationStep(transition: 1, hold: 1, section: section, jointPositions: ["slide": slide],
                                     explodeOffsets: ["loose": [loose, 0, 0]])
        }
        state.messages[response].demonstrations = [ProjectDemonstration(title: "Cut", revisionID: fixture.revisionID,
            scriptedAspects: [.section, .pose, .explode], steps: [step(3, 0, nil), step(3, 0, cut), step(5, 1, nil), step(1, 9, cut), step(5, 1, nil)])]
        XCTAssertTrue(state.showDemonstration(responseMessageID: fixture.responseID))
        for (index, progress, farthest) in [(1, 0.0, 3.2), (2, 1 - 1e-6, 5.2), (3, 0, 5.2), (4, 1e-6, nil), (4, 1 - 1e-6, 5.2)] as [(Int, Double, Double?)] {
            state.setDemonstrationMoment(ProjectDemonstrationMoment(step: index, elapsed: progress))
            try await waitUntil { state.demonstrationDisplay?.poseRequest == state.demonstrationDisplay?.frame.jointPositions }
            let plane = try XCTUnwrap(state.viewportDemonstrationView?.section), shown = state.viewportSolidTransforms
            guard let farthest else {
                XCTAssertEqual(plane.origin.x, 0.1, accuracy: 1e-3, "It leaves from the cut.")
                continue
            }
            // Each part is a 0.2 mm cube at the origin that only moves along X.
            let ends = (0..<3).map { (shown[$0] ?? identity)[3] + 0.2 }
            XCTAssertEqual(try XCTUnwrap(ends.max()), farthest, accuracy: 1e-4)
            XCTAssertEqual(plane.origin.x, farthest + 0.01 * 1.456021977856104, accuracy: 1e-4, "Step \(index) at \(progress)")
        }
        state.stopDemonstration()
        await state.prepareToQuit()
    }

    @MainActor
    func testKeepingTheViewAdoptsTheShownPose() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        XCTAssertTrue(state.showDemonstration(responseMessageID: fixture.responseID, at: 100))
        try await waitUntil { state.demonstrationDisplay?.pose != nil }
        XCTAssertNil(state.revisions[0].jointPositions)
        state.stopDemonstration(keepingView: true)
        XCTAssertNil(state.demonstrationDisplay)
        XCTAssertEqual(state.assemblyPose?.positions["slide"], 3)
        XCTAssertEqual(state.revisions[0].jointPositions, ["slide": 3], "A kept pose is the user's, recorded in the version.")
        await state.prepareToQuit()
    }

    @MainActor
    func testAPoseThatFailsToSolveHoldsTheLastGoodPoseSilently() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        // Staging never saves such a pose; playback still never shows a failed one.
        let held = ProjectDemonstration(title: "Out of reach", revisionID: fixture.revisionID, scriptedAspects: [.pose], steps: [
            ProjectDemonstrationStep(transition: 0, hold: 1, jointPositions: ["slide": 3]),
            ProjectDemonstrationStep(transition: 1, hold: 1, jointPositions: ["slide": 9])])
        let responseID = UUID()
        state.messages.append(ChatMessage(id: responseID, role: "assistant", content: "Too far.", phase: "response",
                                          demonstrations: [held]))
        XCTAssertTrue(state.showDemonstration(responseMessageID: responseID, at: 0.5))
        try await waitUntil { state.demonstrationDisplay?.pose?.positions["slide"] == 3 }
        let good = state.viewportSolidTransforms
        state.setDemonstrationTime(1.9)
        let reaching = try XCTUnwrap(state.demonstrationDisplay?.frame.jointPositions?["slide"])
        XCTAssertGreaterThan(reaching, 5, "The frame asks for a pose beyond the joint's limit.")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(state.demonstrationDisplay?.pose?.positions["slide"], 3, "The last good pose holds.")
        XCTAssertEqual(state.viewportSolidTransforms, good)
        XCTAssertNil(state.error, "A failed solve is never reported to the user.")
        state.setDemonstrationTime(1.1)
        try await waitUntil { (state.demonstrationDisplay?.pose?.positions["slide"] ?? 0) > 3 }
        XCTAssertNotEqual(state.viewportSolidTransforms, good, "Poses that solve show again.")
        XCTAssertNil(state.error)
        await state.prepareToQuit()
    }

    @MainActor
    func testTheShownHighlightAddsToTheUsersSelection() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state
        let version = ProjectDemonstrationVersion(revisionID: fixture.revisionID, parts: fixture.parts, preview: fixture.preview,
                                                  pose: fixture.preview.assemblyPose)
        let arm = ProjectSelectedPart(partID: "arm", name: "Arm", path: ["Arm"], solidIndex: 1)
        let face = ProjectSelectedFeature(id: lidFace, partID: "loose", partName: "Loose", partPath: ["Loose"],
                                          anchor: ProjectSelectionAnchor(geometryType: "PLANE"))
        let demonstration = try ProjectDemonstration.resolve(title: "This face", steps: [
            ProjectDemonstrationStepSpec(highlight: [ProjectDemonstrationHighlightGroup(parts: [arm], features: [face])], transition: 0)
        ], version: version) { positions, _, _ in AssemblyPose(positions: positions, solidTransforms: [:]) }
        let responseID = UUID()
        state.messages.append(ChatMessage(id: responseID, role: "assistant", content: "This one.", phase: "response",
                                          demonstrations: [demonstration]))
        state.selectedSolids = [0]
        XCTAssertFalse(state.canAddDemonstrationHighlightToSelection)

        XCTAssertTrue(state.showDemonstration(responseMessageID: responseID, at: demonstration.duration))
        XCTAssertTrue(state.canAddDemonstrationHighlightToSelection)
        state.addDemonstrationHighlightToSelection()
        XCTAssertEqual(state.selectedSolids, [0, 1], "The highlighted part joins the user's selection.")
        XCTAssertEqual(state.selectedFeatures, [lidFace], "So does the highlighted face.")
        XCTAssertFalse(state.canAddDemonstrationHighlightToSelection, "Nothing is left to add.")
        state.stopDemonstration()
        XCTAssertEqual(state.selectedSolids, [0, 1], "The selection is the user's once the demonstration ends.")
        XCTAssertEqual(state.selectedFeatures, [lidFace])

        state.clearSelections()
        state.hiddenSolids = [1]
        XCTAssertTrue(state.showDemonstration(responseMessageID: responseID, at: demonstration.duration))
        state.addDemonstrationHighlightToSelection()
        XCTAssertEqual(state.selectedSolids, [], "A part the user hid stays out of the selection while a demonstration shows it.")
        XCTAssertEqual(state.selectedFeatures, [lidFace])
        state.clearSelections()
        state.hiddenSolids = [1, 2]
        XCTAssertFalse(state.canAddDemonstrationHighlightToSelection)
        await state.prepareToQuit()
    }

    func testHighlightTargetsFollowPartsAcrossAReplay() {
        let nodes = [PartNode(id: "base", name: "Base", solidIndices: [2]), PartNode(id: "lid", name: "Lid", solidIndices: [0]),
                     PartNode(id: "pair", name: "Pair", solidIndices: [1, 3])]
        let face = CADFace(id: CADFeatureID(kind: .face, solidIndex: 0, localIndex: 4), type: "PLANE", area: 1, center: [0, 0, 0])
        let topology = CADTopology(vertices: [], edges: [], faces: [face], parts: [])
        let group = ProjectDemonstrationHighlightGroup(label: "A", parts: [
            ProjectSelectedPart(partID: "base", name: "Base", path: ["Base"], solidIndex: 0),
            ProjectSelectedPart(partID: "pair", name: "Pair", path: ["Pair"], solidIndex: 7),
            ProjectSelectedPart(partID: "gone", name: "Gone", path: ["Gone"], solidIndex: 3)
        ], features: [
            ProjectSelectedFeature(id: CADFeatureID(kind: .face, solidIndex: 1, localIndex: 4), partID: "lid", partName: "Lid",
                                   partPath: ["Lid"], anchor: ProjectSelectionAnchor(geometryType: "PLANE")),
            ProjectSelectedFeature(id: CADFeatureID(kind: .face, solidIndex: 0, localIndex: 4), partID: "lid", partName: "Lid",
                                   partPath: ["Lid"], anchor: ProjectSelectionAnchor(geometryType: "CYLINDER"))
        ])
        let highlight = ProjectDemonstrationTargets.highlight([group], nodes: nodes, topology: topology, solidCount: 4)
        XCTAssertEqual(highlight.groups.first?.solids, [2, 3],
                       "Part IDs find reordered solids; a part that no longer exists keeps its recorded solid.")
        XCTAssertEqual(highlight.groups.first?.features, [face.id],
                       "A feature follows its part; one whose surface type changed is left out.")
        XCTAssertEqual(highlight.shownSolids, [0, 2, 3])
    }

    // MARK: Viewport

    @MainActor
    func testViewHoldsTheUsersCameraAndSectionAndGivesThemBack() throws {
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let preview = plate()
        let user = try XCTUnwrap(CADSectionPlane(point: SIMD3(0, 0, 0), normal: SIMD3(1, 0, 0), cameraRight: SIMD3(0, 1, 0)))
        let scripted = try XCTUnwrap(CADSectionPlane(point: SIMD3(0, 0.5, 0), normal: SIMD3(0, 1, 0), cameraRight: SIMD3(1, 0, 0)))
        func show(_ demonstration: CADViewportDemonstrationView?, section: Bool = true, command: ViewportCommand? = nil) {
            view.update(mesh: preview, mode: .edges, grid: false, command: command, selectedSolids: [], hiddenSolids: [],
                        demonstrationView: demonstration, sectionEnabled: section)
        }
        show(nil, command: ViewportCommand(.front))
        view.configureAgentSection(user)
        let userCamera = ProjectDemonstrationCamera(view.cameraRig)
        let shown = ProjectDemonstrationCamera(target: [0.5, 0, 0], yaw: 0.4, elevation: 0.2, roll: 0.1, distance: 9)

        show(CADViewportDemonstrationView(camera: shown, scriptsSection: true, section: scripted))
        XCTAssertEqual(ProjectDemonstrationCamera(view.cameraRig), shown)
        XCTAssertEqual(view.sectionPlane, scripted)
        XCTAssertEqual(ProjectDemonstrationCamera(view.userCameraRig), userCamera)
        XCTAssertEqual(view.userSectionPlane, user)
        show(CADViewportDemonstrationView(camera: shown, scriptsSection: true, section: nil))
        XCTAssertNil(view.sectionPlane, "A scripted section can show no cut.")
        show(CADViewportDemonstrationView(camera: shown, scriptsSection: true, section: scripted))

        show(nil)
        XCTAssertEqual(ProjectDemonstrationCamera(view.cameraRig), userCamera, "Stopping gives back the user's camera.")
        XCTAssertEqual(view.sectionPlane, user, "Stopping gives back the user's cut.")
        show(nil, section: false)
        show(nil)
        XCTAssertEqual(view.sectionPlane, user, "A scripted cut never becomes the one Section View reopens.")

        show(CADViewportDemonstrationView(camera: shown))
        XCTAssertEqual(view.sectionPlane, user, "An unscripted section stays the user's.")
        show(nil, section: false)
        show(CADViewportDemonstrationView(camera: shown, scriptsSection: true, section: scripted), section: false)
        XCTAssertEqual(view.sectionPlane, scripted, "A scripted cut shows without Section View.")
        view.adoptDemonstrationView()
        show(nil, section: false)
        XCTAssertEqual(ProjectDemonstrationCamera(view.cameraRig), shown, "A kept view stays.")
        XCTAssertNil(view.sectionPlane)
        show(nil)
        XCTAssertEqual(view.sectionPlane, scripted, "Section View opens the kept cut.")
    }

    @MainActor
    func testDemonstrationVisibilityStaysOutOfTheUndoLog() throws {
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.contentView = nil; window.close() }
        let manager = try XCTUnwrap(window.undoManager)
        func show(_ hidden: Set<Int>?) {
            view.update(mesh: plate(), mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [],
                        demonstrationHiddenSolids: hidden)
            RunLoop.current.run(mode: .default, before: Date())
        }
        show(nil)
        show([0])
        XCTAssertEqual(view.agentCaptureMetadata["hiddenSolidIndices"] as? [Int], [0])
        show(nil)
        XCTAssertEqual(view.agentCaptureMetadata["hiddenSolidIndices"] as? [Int], [])
        XCTAssertFalse(manager.canUndo, "A demonstration's visibility is not the user's change.")
    }

    // MARK: Support

    @MainActor
    private func waitUntilSaved(_ state: AppState) async throws {
        try await waitUntil { !state.hasUnsavedChanges }
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(condition())
    }

    private func plate() -> PreviewMesh {
        PreviewMesh(vertices: [[-2, -2, 0], [2, -2, 0], [2, 2, 0], [-2, 2, 0]], triangles: [[0, 1, 2], [0, 2, 3]], edges: [],
                    bounds: [-2, -2, 0, 2, 2, 0.5], volume: 1, area: 16, solids: 1, faces: 1, buildSeconds: 0, threads: 1,
                    stepPath: "/tmp/app-state-demonstration-plate.step", triangleSolids: [0, 0])
    }

    @MainActor
    private final class Fixture {
        let directory: URL
        let state: AppState
        let parts = [PartNode(id: "base", name: "Base", solidIndices: [0]),
                     PartNode(id: "arm", name: "Arm", solidIndices: [1]),
                     PartNode(id: "loose", name: "Loose", solidIndices: [2])]
        let model = ModelSpec(title: "Sliding assembly", summary: "A constrained slider", units: "mm", script: "result = None")
        let section = ProjectRequestSection(CADSectionPlane(center: SIMD3(0, 0.4, 0.1), origin: SIMD3(0, 0.4, 0.1),
                                                            normal: SIMD3(0, 1, 0), horizontal: SIMD3(1, 0, 0))!)
        let preview: PreviewMesh
        let revisionID: UUID
        let requestID = UUID(), responseID = UUID()
        let demonstration: ProjectDemonstration

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-AppState-demonstration-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), python: "/missing/python",
                             thumbnailRenderer: { _, _ in throw CancellationError() }, defaults: TestPreferences().defaults)
            let motion = AssemblyMotion(grounded: ["base"], connectors: [
                .init(id: "a", part: "base", origin: [0, 0, 0], xAxis: [0, 1, 0], zAxis: [1, 0, 0]),
                .init(id: "b", part: "arm", origin: [0, 0, 0], xAxis: [0, 1, 0], zAxis: [1, 0, 0])], joints: [
                    .init(id: "slide", name: "Travel", type: .slider, parent: "a", child: "b", limits: [-5, 5])])
            let partFacts = (0..<3).map { index in CADPart(solidIndex: index, area: 0.24, volume: 0.008,
                bounds: [0, 0, 0, 0.2, 0.2, 0.2], centroid: [0.1, 0.1, 0.1]) }
            let face = CADFace(id: CADFeatureID(kind: .face, solidIndex: 2, localIndex: 0), type: "PLANE", area: 0.04,
                               center: [0.1, 0.6, 0.2], normal: [0, 0, 1])
            var mesh = PreviewMesh(vertices: [[0, 0, 0], [0.2, 0, 0], [0, 0.2, 0]], triangles: [[0, 1, 2], [0, 1, 2], [0, 1, 2]],
                edges: [], bounds: [-0.6, 0, 0, 0.6, 0.8, 0.2], volume: 0.024, area: 0.72, solids: 3, faces: 3,
                buildSeconds: 0, threads: 1, stepPath: directory.appendingPathComponent("model.step").path,
                triangleSolids: [0, 1, 2], edgeSolids: [], parts: parts,
                topology: CADTopology(vertices: [], edges: [], faces: [face], parts: partFacts))
            mesh.assemblyMotion = motion
            mesh.assemblyPose = try motion.solve(parts: parts)
            preview = mesh
            state.newProjectWithSubmittedRequest()
            let revision = ProjectRevision(model: model, preview: mesh, parts: parts)
            revisionID = revision.id
            state.revisions = [revision]
            state.selectedRevisionID = revision.id
            XCTAssertTrue(state.loadStoredRevision())

            let version = ProjectDemonstrationVersion(revisionID: revision.id, parts: parts, preview: mesh, pose: mesh.assemblyPose)
            let arm = ProjectSelectedPart(partID: "arm", name: "Arm", path: ["Arm"], solidIndex: 1)
            demonstration = try ProjectDemonstration.resolve(title: "How the arm slides", steps: [
                ProjectDemonstrationStepSpec(camera: .exactly(ProjectDemonstrationCamera(target: [0.1, 0.1, 0.1], yaw: -2, elevation: 0.3,
                                                                                          distance: 4)),
                                             hide: ["loose", "arm"], highlight: [ProjectDemonstrationHighlightGroup(label: "A", parts: [arm])],
                                             caption: "The arm.", transition: 1, hold: 1),
                ProjectDemonstrationStepSpec(section: .plane(section), jointPositions: ["slide": 3], ghost: ["base"],
                                             transition: 2, hold: 1)
            ], version: version) { positions, requested, driving in
                try motion.move(parts: mesh.parts ?? [], from: positions, to: requested, driving: driving)
            }
            state.messages += [ChatMessage(id: requestID, role: "user", content: "How does it move?"),
                               ChatMessage(id: responseID, role: "assistant", content: "It slides.", phase: "response",
                                           demonstrations: [demonstration])]
        }

        func cleanUp() {
            state.cancel()
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
