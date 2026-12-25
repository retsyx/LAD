import simd
import XCTest
@testable import LAD

final class ProjectDemonstrationTests: XCTestCase {
    private let revisionID = UUID()
    private let bounds = [-60.0, -40, 0, 60, 40, 36]

    private var hierarchy: [PartNode] {
        [PartNode(id: "case", name: "Case", solidIndices: [], children: [
            PartNode(id: "base", name: "Base", solidIndices: [0]),
            PartNode(id: "lid", name: "Lid", solidIndices: [1]),
            PartNode(id: "latch", name: "Latch", solidIndices: [2])
         ]),
         PartNode(id: "pcb", name: "PCB", solidIndices: [3])]
    }

    private var neutralCamera: ProjectDemonstrationCamera {
        ProjectDemonstrationCamera.fittedIsometric(bounds: bounds)!
    }

    private func version(joints: [String: Double] = ["lid": 35]) -> ProjectDemonstrationVersion {
        ProjectDemonstrationVersion(revisionID: revisionID, parts: hierarchy, bounds: bounds, jointPositions: joints)
    }

    /// An explicit lad_render camera, which keeps its exact meaning whatever a step shows.
    private func camera(yaw: Double, distance: Double = 120, target: [Double] = [0, -40, 30]) -> ProjectDemonstrationCameraRequest {
        .exactly(ProjectDemonstrationCamera(target: target, yaw: yaw, elevation: 0.3, distance: distance))
    }

    private func shown(_ request: ProjectDemonstrationCameraRequest) throws -> ProjectDemonstrationCamera {
        try request.resolved(bounds: bounds)
    }

    private static func posed(_ positions: [String: Double], _ requested: [String: Double], _ driving: String?) -> AssemblyPose {
        AssemblyPose(positions: positions.merging(requested) { $1 }, solidTransforms: [:])
    }

    private func section(x: Double) -> ProjectRequestSection {
        ProjectRequestSection(CADSectionPlane(center: SIMD3(0, 0, 18), origin: SIMD3(x, 0, 18), normal: SIMD3(1, 0, 0),
                                              horizontal: SIMD3(0, 1, 0))!)
    }

    private func part(_ id: String, solid: Int) -> ProjectSelectedPart {
        ProjectSelectedPart(partID: id, name: id.capitalized, path: [id.capitalized], solidIndex: solid)
    }

    private func face(_ partID: String, solid: Int, local: Int, type: String = "PLANE") -> ProjectSelectedFeature {
        ProjectSelectedFeature(id: CADFeatureID(kind: .face, solidIndex: solid, localIndex: local), partID: partID,
                               partName: partID.capitalized, partPath: [partID.capitalized],
                               anchor: ProjectSelectionAnchor(geometryType: type))
    }

    private func resolve(_ steps: [ProjectDemonstrationStepSpec], joints: [String: Double] = ["lid": 35],
                         solve: ([String: Double], [String: Double], String?) throws -> AssemblyPose = ProjectDemonstrationTests.posed)
        throws -> ProjectDemonstration {
        try ProjectDemonstration.resolve(title: "Where the latch binds", steps: steps, version: version(joints: joints), solve: solve)
    }

    // MARK: Resolution

    func testScriptedAspectsCarryForwardAndStartNeutral() throws {
        let latch = ProjectDemonstrationHighlightGroup(label: "A", parts: [part("latch", solid: 2)])
        let demonstration = try resolve([
            ProjectDemonstrationStepSpec(highlight: [latch], caption: "The latch passes the lip."),
            ProjectDemonstrationStepSpec(camera: camera(yaw: 0.4), section: .plane(section(x: 2))),
            ProjectDemonstrationStepSpec(jointPositions: ["lid": 1.6]),
            ProjectDemonstrationStepSpec(section: .off, ghost: ["lid"], highlight: [])
        ])
        XCTAssertEqual(demonstration.revisionID, revisionID)
        XCTAssertEqual(demonstration.scriptedAspects, [.camera, .section, .pose, .visibility, .highlight])
        let steps = demonstration.steps
        let turned = try shown(camera(yaw: 0.4))
        XCTAssertEqual(steps.map(\.camera), [neutralCamera, turned, turned, turned],
                       "A scripted camera starts at the fitted isometric view and carries forward.")
        XCTAssertEqual(steps.map(\.section), [nil, section(x: 2), section(x: 2), nil])
        XCTAssertEqual(steps.map(\.jointPositions), [["lid": 35], ["lid": 35], ["lid": 1.6], ["lid": 1.6]],
                       "A scripted pose starts at the version's pose.")
        XCTAssertEqual(steps.map(\.hiddenPartIDs), [[], [], [], []])
        XCTAssertEqual(steps.map(\.ghostedPartIDs), [[], [], [], ["lid"]])
        XCTAssertEqual(steps.map(\.highlight), [[latch], [latch], [latch], []])
        XCTAssertEqual(steps.map(\.caption), ["The latch passes the lip.", nil, nil, nil], "Captions never carry forward.")
    }

    func testUnscriptedAspectsStayNil() throws {
        let demonstration = try resolve([
            ProjectDemonstrationStepSpec(highlight: [ProjectDemonstrationHighlightGroup(parts: [part("base", solid: 0)])])
        ])
        XCTAssertEqual(demonstration.scriptedAspects, [.highlight])
        let step = try XCTUnwrap(demonstration.steps.first)
        XCTAssertNil(step.camera)
        XCTAssertNil(step.section)
        XCTAssertNil(step.jointPositions)
        XCTAssertNil(step.hiddenPartIDs)
        XCTAssertNil(step.ghostedPartIDs)
        XCTAssertFalse(demonstration.scripts(.camera))
    }

    func testVisibilityExpandsFoldersAndNeverHidesHighlightedParts() throws {
        let lid = ProjectDemonstrationHighlightGroup(features: [face("lid", solid: 1, local: 4)])
        let demonstration = try resolve([
            ProjectDemonstrationStepSpec(hide: ["case"]),
            ProjectDemonstrationStepSpec(highlight: [lid]),
            ProjectDemonstrationStepSpec(showOnly: ["pcb", "latch"], ghost: ["case"]),
            ProjectDemonstrationStepSpec(hide: [])
        ])
        XCTAssertEqual(demonstration.steps.map(\.hiddenPartIDs), [["base", "lid", "latch"], ["base", "latch"], ["base"], []],
                       "Folders hide their parts, and a part owning a highlighted feature stays shown.")
        XCTAssertEqual(demonstration.steps.map(\.ghostedPartIDs), [[], [], ["base", "lid", "latch"], ["base", "lid", "latch"]])
        XCTAssertThrowsError(try resolve([ProjectDemonstrationStepSpec(hide: ["lid"], showOnly: ["pcb"])]))
    }

    func testUnknownPartsAndUnreachablePosesRejectTheWholeDemonstration() {
        let cases: [(ProjectDemonstrationStepSpec, String)] = [
            (ProjectDemonstrationStepSpec(hide: ["case", "unknown"]), "steps[1]: ‘unknown’ in hide is not a part or folder of this design."),
            (ProjectDemonstrationStepSpec(showOnly: ["pcb", "unknown"]), "steps[1]: ‘unknown’ in showOnly"),
            (ProjectDemonstrationStepSpec(ghost: ["lid", "unknown"]), "steps[1]: ‘unknown’ in ghost"),
            (ProjectDemonstrationStepSpec(explode: [ProjectDemonstrationExplode(parts: ["lid"], offset: [0, 0, 1]),
                                                    ProjectDemonstrationExplode(parts: ["unknown"], offset: [0, 0, 1])]),
             "steps[1]: ‘unknown’ in explode[1] is not a part or folder of this design.")
        ]
        for (spec, expected) in cases {
            XCTAssertThrowsError(try resolve([ProjectDemonstrationStepSpec(caption: "First."), spec])) { error in
                XCTAssertTrue(error.localizedDescription.contains(expected), error.localizedDescription)
            }
        }
        var spares = version()
        spares.parts.append(PartNode(id: "spares", name: "Spares", solidIndices: []))
        XCTAssertThrowsError(try ProjectDemonstration.resolve(title: "Spares", steps: [ProjectDemonstrationStepSpec(hide: ["spares"])],
                                                              version: spares, solve: Self.posed)) { error in
            XCTAssertEqual(error.localizedDescription, "steps[0]: ‘spares’ in hide is a part or folder without geometry.")
        }
        let limited: ([String: Double], [String: Double], String?) throws -> AssemblyPose = { positions, requested, _ in
            guard requested["lid"] ?? 0 <= 90 else { throw LADError.message("The position of Lid is outside its motion limits.") }
            return Self.posed(positions, requested, nil)
        }
        XCTAssertThrowsError(try resolve([ProjectDemonstrationStepSpec(caption: "First."),
                                          ProjectDemonstrationStepSpec(jointPositions: ["lid": 120])], solve: limited)) { error in
            XCTAssertEqual(error.localizedDescription,
                           "steps[1]: the assembly cannot reach jointPositions {lid: 120}: The position of Lid is outside its motion limits.")
        }
        XCTAssertNoThrow(try resolve([ProjectDemonstrationStepSpec(jointPositions: ["lid": 80])], solve: limited))
    }

    func testPosesAreSolvedFromThePreviousPoseWithTheDrivingJoint() throws {
        var calls = [([String: Double], [String: Double], String?)]()
        let demonstration = try resolve([
            ProjectDemonstrationStepSpec(jointPositions: ["lid": 10], drivingJoint: "lid"),
            ProjectDemonstrationStepSpec(caption: "Hold."),
            ProjectDemonstrationStepSpec(jointPositions: ["slide": 4])
        ], joints: ["lid": 35, "slide": 0, "latch": 0]) { positions, requested, driving in
            calls.append((positions, requested, driving))
            var solved = requested
            solved["latch"] = (requested["lid"] ?? positions["lid"] ?? 0) / 10
            return Self.posed(positions, solved, driving)
        }
        XCTAssertEqual(calls.map(\.0), [["lid": 35, "slide": 0, "latch": 0], ["lid": 10, "slide": 0, "latch": 1]])
        XCTAssertEqual(calls.map(\.1), [["lid": 10], ["slide": 4]])
        XCTAssertEqual(calls.map(\.2), ["lid", nil])
        XCTAssertEqual(demonstration.steps.map(\.jointPositions),
                       [["lid": 10, "slide": 0, "latch": 1], ["lid": 10, "slide": 0, "latch": 1], ["lid": 10, "slide": 4, "latch": 1]])
    }

    func testTimingDefaultsAndLimits() throws {
        let caption = String(repeating: "x", count: 60)
        let demonstration = try resolve([
            ProjectDemonstrationStepSpec(camera: camera(yaw: 0), caption: caption),
            ProjectDemonstrationStepSpec(highlight: []),
            ProjectDemonstrationStepSpec(camera: camera(yaw: 1), caption: "Short", transition: 0, hold: 0.5)
        ])
        XCTAssertEqual(demonstration.steps.map(\.transition), [1, 0, 0],
                       "Steps that move the camera, section or pose ease by default; others change at once.")
        XCTAssertEqual(demonstration.steps.map(\.hold), [4, 2, 0.5], "Hold follows the caption's reading time, at least two seconds.")
        XCTAssertEqual(ProjectDemonstration.defaultHold(caption: String(repeating: "x", count: 200)), 11)
        XCTAssertThrowsError(try resolve([]))
        XCTAssertThrowsError(try resolve([ProjectDemonstrationStepSpec(caption: String(repeating: "x", count: 201))]))
        XCTAssertThrowsError(try resolve([ProjectDemonstrationStepSpec(caption: "Two\nlines")]))
        XCTAssertThrowsError(try resolve([ProjectDemonstrationStepSpec(hold: -1)]))
        XCTAssertThrowsError(try resolve([ProjectDemonstrationStepSpec(transition: .infinity)]))
        XCTAssertThrowsError(try ProjectDemonstration.resolve(title: " ", steps: [ProjectDemonstrationStepSpec()], version: version(),
                                                              solve: Self.posed))
        XCTAssertThrowsError(try resolve([ProjectDemonstrationStepSpec(highlight: [ProjectDemonstrationHighlightGroup(label: "A")])]),
                             "A highlight group needs a part or a feature.")
    }

    func testOneLineTextKeepsJoinersAndDirectionMarksButNoLineBreaks() throws {
        let persian = "\u{0645}\u{06CC}\u{200C}\u{062E}\u{0648}\u{0627}\u{0647}\u{0645}"
        for text in [persian, "Family \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}", "\u{200F}\u{05E9}\u{05DC}\u{05D5}\u{05DD}", "Soft\u{00AD}hyphen"] {
            XCTAssertTrue(ProjectDemonstration.isOneLine(text), text)
        }
        for text in ["Two\nlines", "Two\u{2028}lines", "Two\u{2029}paragraphs", "Tab\there", "Bell\u{0007}"] {
            XCTAssertFalse(ProjectDemonstration.isOneLine(text), text)
        }
        XCTAssertNoThrow(try ProjectDemonstration.resolve(title: persian, steps: [ProjectDemonstrationStepSpec(caption: persian)],
                                                          version: version(), solve: Self.posed))
        XCTAssertThrowsError(try resolve([ProjectDemonstrationStepSpec(caption: "Two\u{2028}lines")]))
    }

    func testEveryLabelADemonstrationTakesCanBeSentWithARequest() throws {
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"
        func check(_ label: String) -> (staged: Bool, sent: Bool, dimensionStaged: Bool, dimensionSent: Bool) {
            func passes(highlight: [ProjectDemonstrationHighlightGroup]? = nil, dimensions: [ProjectDemonstrationDimension]? = nil) -> (Bool, Bool) {
                let demonstration = ProjectDemonstration(title: "Lid", revisionID: revisionID, scriptedAspects: [.highlight, .dimensions],
                    steps: [ProjectDemonstrationStep(transition: 0, hold: 1, highlight: highlight, dimensions: dimensions)])
                var view = ProjectRequestView(revisionID: revisionID)
                view.demonstration = ProjectRequestDemonstration(responseMessageID: UUID(), step: 0, highlight: highlight, dimensions: dimensions)
                return ((try? demonstration.validate()) != nil, (try? view.validate()) != nil)
            }
            let highlight = passes(highlight: [ProjectDemonstrationHighlightGroup(label: label, parts: [part("lid", solid: 1)])])
            let dimension = passes(dimensions: [ProjectDemonstrationDimension(label: label, from: .init(part: part("lid", solid: 1), point: [0, 0, 0]),
                to: .init(part: part("pcb", solid: 3), point: [1, 0, 0]), value: 1)])
            return (highlight.0, highlight.1, dimension.0, dimension.1)
        }
        for label in ["Lid", "\u{0645}\u{06CC}\u{200C}\u{062E}\u{0648}\u{0627}\u{0647}\u{0645}", "Soft\u{00AD}hyphen",
                      "\u{200F}\u{05E9}\u{05DC}\u{05D5}\u{05DD}", "\u{2067}\u{05E9}\u{05DC}\u{05D5}\u{05DD}\u{2069} (M3)", "M3\u{2060}\u{00D7}8",
                      String(repeating: family, count: 24), String(repeating: "\u{0928}\u{093F}", count: 24)] {
            XCTAssertTrue(check(label) == (true, true, true, true), label.debugDescription)
        }
        for label in ["", "Two\nlines", "Two\r\nlines", "Two\u{0085}lines", "Two\u{2028}lines", "Two\u{2029}paragraphs", "Tab\there", "Bell\u{0007}",
                      "Null\0", String(repeating: "n", count: 25)] {
            XCTAssertTrue(check(label) == (false, false, false, false), label.debugDescription)
        }
    }

    func testAStepsCameraFramesThePartsItShowsWhereItShowsThem() throws {
        let solids: [Int: [Double]] = [0: [-60, -40, 0, 0, 40, 20], 1: [-60, -40, 20, 0, 40, 36], 2: [0, -10, 0, 10, 10, 10],
                                       3: [10, -30, 0, 60, 30, 5]]
        let version = ProjectDemonstrationVersion(revisionID: revisionID, parts: hierarchy, bounds: bounds, solidBounds: solids,
                                                  jointPositions: ["lid": 35])
        let latch = ProjectDemonstrationHighlightGroup(parts: [part("latch", solid: 2)])
        let lifted: [Double] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 50, 0, 0, 0, 1]
        let turned = CADAgentCamera(yawDegrees: 30, target: [5, 0, 50])
        let demonstration = try ProjectDemonstration.resolve(title: "Framed", steps: [
            ProjectDemonstrationStepSpec(caption: "All."),
            ProjectDemonstrationStepSpec(camera: ProjectDemonstrationCameraRequest(), showOnly: ["pcb"], highlight: [latch]),
            ProjectDemonstrationStepSpec(camera: ProjectDemonstrationCameraRequest(view: "front", camera: CADAgentCamera(zoom: 2))),
            ProjectDemonstrationStepSpec(camera: ProjectDemonstrationCameraRequest(camera: turned), showOnly: ["latch"],
                                         explode: [ProjectDemonstrationExplode(parts: ["latch"], offset: [0, 0, 100])], highlight: []),
            ProjectDemonstrationStepSpec(camera: ProjectDemonstrationCameraRequest(), jointPositions: ["lid": 10], showOnly: ["lid"],
                                         explode: []),
            ProjectDemonstrationStepSpec(camera: .exactly(ProjectDemonstrationCamera(target: [0, 0, 0], yaw: 0, elevation: 0,
                                                                                     distance: 100))),
            ProjectDemonstrationStepSpec(showOnly: ["case", "pcb"])
        ], version: version) { positions, requested, _ in
            AssemblyPose(positions: positions.merging(requested) { $1 }, solidTransforms: [1: lifted])
        }
        func fitted(_ bounds: [Double], view: String = "isometric", camera: CADAgentCamera = CADAgentCamera()) throws
            -> ProjectDemonstrationCamera {
            try ProjectDemonstrationCameraRequest(view: view, camera: camera).resolved(bounds: bounds)
        }
        let cameras = demonstration.steps.map(\.camera)
        XCTAssertEqual(cameras[0], try fitted(bounds), "The first step's automatic camera frames everything it shows.")
        XCTAssertEqual(cameras[1], try fitted([0, -30, 0, 60, 30, 10]), "Shown and highlighted parts are framed, hidden ones are not.")
        XCTAssertEqual(cameras[2], try fitted([0, -30, 0, 60, 30, 10], view: "front", camera: CADAgentCamera(zoom: 2)),
                       "Zoom is relative to the fit of what the step shows.")
        XCTAssertEqual(cameras[3], try fitted([0, -10, 100, 10, 10, 110], camera: turned),
                       "The distance fits the part where the explode moves it; an explicit target stays.")
        XCTAssertEqual(cameras[3]?.target, [5, 0, 50])
        XCTAssertEqual(cameras[4], try fitted([-60, -40, 70, 0, 40, 86]), "The fit follows the step's pose.")
        XCTAssertEqual(cameras[5]?.target, [0, 0, 0])
        XCTAssertEqual(cameras[5]?.distance ?? 0, 100, accuracy: 1e-9, "An explicit position keeps its exact meaning.")
        XCTAssertEqual(cameras[6], cameras[5], "A step without a camera keeps the previous view.")

        // The shown parts fill viewports of any shape.
        let corners = (0..<8).map { SIMD3($0 & 1 == 0 ? 0.0 : 60, $0 & 2 == 0 ? -30.0 : 30, $0 & 4 == 0 ? 0.0 : 10) }
        for (width, height) in [(1_024.0, 768.0), (1_600, 900), (300, 600)] {
            let rig = try XCTUnwrap(demonstration.steps[1].camera).rig(width: width, height: height)
            let points = corners.map { rig.project($0, width: width, height: height) }
            let xs = points.map(\.x), ys = points.map(\.y)
            XCTAssertTrue(xs.allSatisfy { (0...width).contains($0) } && ys.allSatisfy { (0...height).contains($0) }, "\(width)×\(height)")
            XCTAssertGreaterThan(max((xs.max()! - xs.min()!) / width, (ys.max()! - ys.min()!) / height), 0.5, "\(width)×\(height)")
        }
    }

    func testAVersionKnowsEachSolidsBoundsAsTheViewportFitsThem() {
        var preview = PreviewMesh(vertices: [[0, 0, 0], [1, 0, 0], [0, 2, 0], [5, 5, 5], [6, 5, 5], [5, 7, 9]],
                                  triangles: [[0, 1, 2], [3, 4, 5]], edges: [], bounds: [0, 0, 0, 6, 7, 9], volume: 1, area: 1,
                                  solids: 2, faces: 2, buildSeconds: 0, threads: 1, stepPath: "/tmp/demonstration-version.step",
                                  triangleSolids: [0, 1])
        preview.topology = CADTopology(vertices: [], edges: [], faces: [],
                                       parts: [CADPart(solidIndex: 1, area: 1, volume: 1, bounds: [4, 4, 4, 7, 8, 10], centroid: [5, 5, 5])])
        let raised: [Double] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 3, 0, 0, 0, 1]
        let version = ProjectDemonstrationVersion(revisionID: revisionID, parts: hierarchy, preview: preview,
                                                  pose: AssemblyPose(positions: ["lid": 3], solidTransforms: [1: raised]))
        XCTAssertEqual(version.solidBounds, [0: [0, 0, 0, 1, 2, 0], 1: [4, 4, 4, 7, 8, 10]],
                       "Exact native bounds, or the triangles' for a solid without them.")
        XCTAssertEqual(version.bounds, preview.bounds)
        XCTAssertEqual(version.jointPositions, ["lid": 3])
        XCTAssertEqual(version.fittingBounds(hidden: [], placements: [:]), preview.bounds)
        XCTAssertEqual(version.fittingBounds(hidden: [], placements: version.solidTransforms), [0, 0, 0, 7, 8, 13])
        XCTAssertEqual(version.fittingBounds(hidden: [1], placements: version.solidTransforms), [0, 0, 0, 1, 2, 0])
        XCTAssertEqual(version.fittingBounds(hidden: [0, 1], placements: [:]), preview.bounds, "Nothing shown frames everything.")
    }

    // MARK: Timing

    func testCamerasMoveBackToFrameTheDesignInANarrowViewport() throws {
        let demonstration = try resolve([ProjectDemonstrationStepSpec(caption: "Fitted."),
                                         ProjectDemonstrationStepSpec(camera: camera(yaw: 1))])
        let cameras = demonstration.steps.compactMap(\.camera)
        XCTAssertEqual(cameras.count, 2)
        for (width, height) in [(1_600.0, 900.0), (600, 600), (0, 0), (0, 600)] {
            XCTAssertEqual(cameras.map { ProjectDemonstrationCamera($0.rig(width: width, height: height)) }, cameras,
                           "A wide view keeps the fitted framing.")
        }
        let narrow = cameras.map { $0.rig(width: 400, height: 800) }
        let tangent = CameraRig().tangent, scale = sin(atan(tangent)) / sin(atan(tangent * 0.5))
        XCTAssertEqual(narrow[0].distance, neutralCamera.distance * scale, accuracy: 1e-9,
                       "The fitted design fills the narrow view's width as it fills a wide view's height.")
        XCTAssertEqual(narrow[1].distance, 120 * scale, accuracy: 1e-9)
        XCTAssertEqual(cameras[1].target, [0, -40, 30], "An explicit camera keeps its exact meaning.")
        XCTAssertEqual(narrow.map(\.yaw), cameras.map(\.yaw))
        let far = ProjectDemonstrationCamera(target: [0, 0, 0], yaw: 0, elevation: 0, distance: 900_000).rig(width: 400, height: 800)
        XCTAssertEqual(far.distance, CameraRig.maximumCoordinate, accuracy: 1, "No further than the viewport's camera goes.")
    }

    func testStepTimesAndDuration() throws {
        let demonstration = try resolve([
            ProjectDemonstrationStepSpec(transition: 1.4, hold: 3.2),
            ProjectDemonstrationStepSpec(transition: 1.6, hold: 3.2),
            ProjectDemonstrationStepSpec(transition: 0, hold: 2)
        ])
        XCTAssertEqual(demonstration.stepStartTimes[0], 0)
        XCTAssertEqual(demonstration.stepStartTimes[1], 4.6, accuracy: 1e-12)
        XCTAssertEqual(demonstration.stepStartTimes[2], 9.4, accuracy: 1e-12)
        XCTAssertEqual(demonstration.duration, 11.4, accuracy: 1e-12)
        XCTAssertEqual(demonstration.moment(at: -1), ProjectDemonstrationMoment(step: 0, elapsed: 0))
        XCTAssertEqual(demonstration.moment(at: .nan), ProjectDemonstrationMoment(step: 0, elapsed: 0))
        XCTAssertEqual(demonstration.moment(at: 4.59), ProjectDemonstrationMoment(step: 0, elapsed: 4.59))
        XCTAssertEqual(demonstration.moment(at: 4.6).step, 1)
        XCTAssertEqual(demonstration.moment(at: 7).elapsed, 2.4, accuracy: 1e-12)
        XCTAssertEqual(demonstration.moment(at: 100), ProjectDemonstrationMoment(step: 2, elapsed: 2), "The last step holds after the end.")
        XCTAssertEqual(demonstration.moment(at: 100), demonstration.end)
        XCTAssertEqual(demonstration.time(ofStep: 1), 6.2, accuracy: 1e-12)
        XCTAssertEqual(demonstration.time(ofStep: 1, transitionProgress: 0.5), 5.4, accuracy: 1e-12)
        XCTAssertEqual(demonstration.time(at: demonstration.end), demonstration.duration, accuracy: 1e-12)
    }

    // MARK: Frames

    func testCameraEasesFromTheUsersViewThenBetweenSteps() throws {
        let near = camera(yaw: -2), far = camera(yaw: -0.4, distance: 60, target: [0, -44, 32])
        let demonstration = try resolve([
            ProjectDemonstrationStepSpec(camera: near, transition: 2, hold: 1),
            ProjectDemonstrationStepSpec(camera: far, transition: 2, hold: 1),
            ProjectDemonstrationStepSpec(camera: near, transition: 0, hold: 1)
        ])
        let first = try shown(near), second = try shown(far)
        var user = CameraRig()
        user.fit(bounds: bounds, width: 800, height: 600)
        user.yaw = 2.5
        user.roll = 0.2
        let entry = ProjectDemonstrationEntry(camera: user)

        XCTAssertEqual(demonstration.frame(at: 0, entry: entry).camera, ProjectDemonstrationCamera(user),
                       "Playback starts from the user's view rather than jumping.")
        let expected = CameraTransition(from: user, to: first.rig(on: user)).rig(at: 0.25)
        XCTAssertEqual(demonstration.frame(at: 0.5, entry: entry).camera, ProjectDemonstrationCamera(expected))
        XCTAssertEqual(demonstration.frame(at: 2.5, entry: entry).camera, first)
        let between = CameraTransition(from: first.rig(on: user), to: second.rig(on: user)).rig(at: 0.5)
        XCTAssertEqual(demonstration.frame(at: 4, entry: entry).camera, ProjectDemonstrationCamera(between))
        XCTAssertEqual(demonstration.frame(at: 6.01, entry: entry).camera, first, "A zero transition cuts.")
        XCTAssertEqual(demonstration.frame(at: 0.5).camera, first, "Without the user's view the first step cuts in.")
    }

    func testJointsEaseBetweenSolvedPoses() throws {
        let demonstration = try resolve([
            ProjectDemonstrationStepSpec(jointPositions: ["lid": 14], transition: 1, hold: 1),
            ProjectDemonstrationStepSpec(jointPositions: ["lid": 2], transition: 2, hold: 1)
        ])
        let entry = ProjectDemonstrationEntry(jointPositions: ["lid": 80])
        XCTAssertEqual(demonstration.frame(at: 0, entry: entry).jointPositions, ["lid": 80])
        XCTAssertEqual(try XCTUnwrap(demonstration.frame(at: 0.5, entry: entry).jointPositions?["lid"]), 47, accuracy: 1e-12)
        XCTAssertEqual(demonstration.frame(at: 1.5, entry: entry).jointPositions, ["lid": 14])
        // Smoothstep at a quarter of the transition: 0.15625 of the way.
        XCTAssertEqual(try XCTUnwrap(demonstration.frame(at: 2.5, entry: entry).jointPositions?["lid"]), 14 - 12 * 0.15625,
                       accuracy: 1e-12)
        XCTAssertEqual(demonstration.frame(at: 99, entry: entry).jointPositions, ["lid": 2])
        XCTAssertNil(try resolve([ProjectDemonstrationStepSpec(caption: "Look.")]).frame(at: 0, entry: entry).jointPositions)
    }

    func testPlaybackPosesAreEveryStepsAndEveryMoveBetweenThem() throws {
        let demonstration = try resolve([
            ProjectDemonstrationStepSpec(jointPositions: ["lid": 10], transition: 1, hold: 1),
            ProjectDemonstrationStepSpec(caption: "Same pose.", transition: 1, hold: 1),
            ProjectDemonstrationStepSpec(jointPositions: ["lid": 30], transition: 0, hold: 1),
            ProjectDemonstrationStepSpec(jointPositions: ["lid": 18], transition: 2, hold: 1)
        ])
        let samples = demonstration.poseSamples(entry: ["lid": 35], count: 4)
        XCTAssertEqual(samples.map(\.step), [0, 0, 0, 0, 2, 3, 3, 3, 3, 0, 0, 0],
                       "Each move is sampled, a cut only arrives, and an unchanged pose is solved once.")
        XCTAssertEqual(samples.map { $0.jointPositions["lid"] }, [28.75, 22.5, 16.25, 10, 30, 27, 24, 21, 18, 16, 14, 12])
        XCTAssertEqual(samples.map(\.playingAgain), Array(repeating: false, count: 9) + [true, true, true],
                       "Playing again eases from the last step into the first.")
        XCTAssertEqual(samples[6].fraction, 0.5)
        XCTAssertEqual(demonstration.frame(at: 6, entry: ProjectDemonstrationEntry(jointPositions: ["lid": 35])).jointPositions,
                       samples[6].jointPositions, "The samples are the poses playback eases through.")
        let reason = "The position of Lid is outside its motion limits."
        XCTAssertEqual(samples[6].unreachable(reason),
                       "steps[3]: easing from the previous step's pose passes through a pose the assembly cannot reach, 50% of the way, at {lid: 24}: \(reason) Choose poses the assembly can move between directly, or add a step between them.")
        XCTAssertTrue(samples[0].unreachable(reason).hasPrefix("steps[0]: easing in from the design's own pose passes through"))
        XCTAssertTrue(samples[9].unreachable(reason).hasPrefix("steps[0]: easing from the last step's pose when the demonstration plays again"))
        XCTAssertTrue(samples[4].unreachable(reason).hasPrefix("steps[2]: the assembly cannot reach this step's pose {lid: 30}: "))
        XCTAssertEqual(try resolve([ProjectDemonstrationStepSpec(caption: "Look.")]).poseSamples(entry: ["lid": 35]), [])
    }

    func testSectionSlidesInFromOutsideTheDesignAndOutAgain() throws {
        let cut = section(x: 2), built = ProjectDemonstrationVersion(revisionID: revisionID, parts: hierarchy, bounds: bounds)
        let demonstration = try resolve([
            ProjectDemonstrationStepSpec(caption: "Start.", transition: 0, hold: 1),
            ProjectDemonstrationStepSpec(section: .plane(cut), transition: 2, hold: 1),
            ProjectDemonstrationStepSpec(section: .plane(section(x: -10)), transition: 2, hold: 1),
            ProjectDemonstrationStepSpec(section: .off, transition: 2, hold: 1)
        ])
        func origin(_ time: Double) throws -> Double {
            try XCTUnwrap(demonstration.frame(at: time, version: built).section?.origin[0])
        }
        XCTAssertNil(demonstration.frame(at: 0.5, version: built).section)
        let outside = 60 + 0.01 * simd_length(SIMD3(120.0, 80, 36))
        XCTAssertEqual(try origin(1), outside, accuracy: 1e-9, "The cut enters from just outside the design.")
        XCTAssertGreaterThan(try origin(2), 2)
        XCTAssertLessThan(try origin(2), outside)
        XCTAssertEqual(demonstration.frame(at: 3.5, version: built).section, cut)
        XCTAssertEqual(try origin(5), -4, accuracy: 1e-12, "A parallel cut slides to its new offset.")
        XCTAssertEqual(try origin(8), -10 + (outside + 10) * 0.5, accuracy: 1e-9)
        XCTAssertNil(demonstration.frame(at: 9.5, version: built).section, "The cut is gone once it has left the design.")
        XCTAssertEqual(demonstration.frame(at: 2).section, cut, "Without bounds the cut appears at once.")

        let entered = try resolve([ProjectDemonstrationStepSpec(section: .off, transition: 2, hold: 1)])
        let user = ProjectDemonstrationEntry(section: cut)
        XCTAssertEqual(entered.frame(at: 0, entry: user, version: built).section, cut, "The user's own cut slides out.")
        XCTAssertNil(entered.frame(at: 2, entry: user, version: built).section)
    }

    func testASectionSlidesPastPartsThePoseAndExplodeMoveAway() throws {
        let cut = section(x: 2), solids = [0: [-60.0, -40, 0, 60, 40, 20], 1: [-60, -40, 20, 60, 40, 36], 2: [40, -5, 5, 50, 5, 9], 3: [-20, -10, 2, 20, 10, 4]]
        let margin = 0.01 * simd_length(SIMD3(120.0, 80, 36)), ordinary = 60 + margin
        /// A quarter turn about +Z, then 200 along +X.
        let turned: [Double] = [0, -1, 0, 200, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
        // Where the cut starts sliding in, arrives, and stops sliding out.
        func slide(explode: [ProjectDemonstrationExplode] = [], hide: [String]? = nil, placements: [Int: [Double]] = [:],
                   normal: Double = 1) throws -> [Double] {
            var plane = cut
            plane.normal = [normal, 0, 0]
            let demonstration = try resolve([
                ProjectDemonstrationStepSpec(hide: hide, explode: explode, transition: 0, hold: 1),
                ProjectDemonstrationStepSpec(section: .plane(plane), transition: 2, hold: 1),
                ProjectDemonstrationStepSpec(section: .off, transition: 2, hold: 1)])
            let version = ProjectDemonstrationVersion(revisionID: revisionID, parts: hierarchy, bounds: bounds, solidBounds: solids,
                                                      solidTransforms: placements)
            return try [1, 3, 6 - 1e-5].map { try XCTUnwrap(demonstration.frame(at: $0, version: version).section?.origin[0]) }
        }
        func assertSlide(_ shown: [Double], _ outside: Double, _ message: String) {
            for (value, expected) in zip(shown, [outside, 2, outside]) { XCTAssertEqual(value, expected, accuracy: 1e-6, message) }
        }
        let lid = ProjectDemonstrationExplode(parts: ["lid"], offset: [150, 0, 0])
        assertSlide(try slide(), ordinary, "The design as built.")
        assertSlide(try slide(placements: [0: AssemblyPose.identityTransform]), ordinary, "A pose that moves nothing.")
        assertSlide(try slide(explode: [lid]), 210 + margin, "The lid ends 150 further along.")
        assertSlide(try slide(placements: [1: turned]), 240 + margin, "The turned lid is 80 wide, about 200.")
        assertSlide(try slide(explode: [lid], placements: [1: turned]), 390 + margin, "An explode applies after the pose.")
        assertSlide(try slide(explode: [lid], hide: ["lid"]), ordinary, "A hidden part leaves the slide alone.")
        assertSlide(try slide(explode: [lid], placements: [1: turned], normal: -1), -ordinary, "It moved away on the side that is kept.")
        assertSlide(try slide(explode: [ProjectDemonstrationExplode(parts: ["lid"], offset: [-150, 0, 0])], normal: -1), -210 - margin,
                    "The other direction.")
    }

    func testVisibilityHighlightAndCaptionFollowTheCurrentStep() throws {
        let lip = ProjectDemonstrationHighlightGroup(label: "B", features: [face("base", solid: 0, local: 7)])
        let demonstration = try resolve([
            ProjectDemonstrationStepSpec(hide: ["pcb"], caption: "One", transition: 1, hold: 1),
            ProjectDemonstrationStepSpec(ghost: ["lid"], highlight: [lip], caption: "Two", transition: 1, hold: 1)
        ])
        let first = demonstration.frame(at: 1.5), second = demonstration.frame(at: 2.1)
        XCTAssertEqual(first.step, 0)
        XCTAssertEqual(first.caption, "One")
        XCTAssertEqual(first.highlight, [])
        XCTAssertEqual(first.hiddenPartIDs, ["pcb"])
        XCTAssertEqual(first.stepProgress, 0.75, accuracy: 1e-12)
        XCTAssertEqual(second.step, 1)
        XCTAssertEqual(second.caption, "Two")
        XCTAssertEqual(second.highlight, [lip], "A step's highlight shows from the start of its transition.")
        XCTAssertEqual(second.ghostedPartIDs, ["lid"])
        XCTAssertEqual(second.transitionProgress, 0.1, accuracy: 1e-12)
        let end = demonstration.frame(at: 40)
        XCTAssertEqual(end.step, 1)
        XCTAssertEqual(end.stepProgress, 1)
    }

    /// Saved contents are not checked when a design opens, so a frame is safe
    /// whatever a step holds.
    func testAFrameLeavesOutWhatStagingWouldHaveRefused() throws {
        let user = CameraRig(), apart = [1.0, 2, 3]
        let good = ProjectDemonstrationCamera(target: [0, 0, 0], yaw: 1, elevation: 0.3, distance: 20)
        func step(camera: ProjectDemonstrationCamera, lid: [Double]) -> ProjectDemonstrationStep {
            ProjectDemonstrationStep(transition: 1, hold: 1, camera: camera, explodeOffsets: ["lid": lid, "base": apart])
        }
        func camera(_ change: (inout ProjectDemonstrationCamera) -> Void) -> ProjectDemonstrationCamera {
            var camera = good
            change(&camera)
            return camera
        }
        for offset in [[], [1], [1, 2], [1, 2, 3, 4], [1e308, -1e308, 1e308], [.nan, 0, 0]] as [[Double]] {
            let demonstration = ProjectDemonstration(title: "Crafted", revisionID: revisionID, scriptedAspects: [.camera, .explode], steps: [
                step(camera: good, lid: offset), step(camera: good, lid: apart), step(camera: good, lid: offset)])
            for time in [0, 0.5, 1.5, 2.5, 3.5, 4.5, 6] {
                let shown = try XCTUnwrap(demonstration.frame(at: time, entry: ProjectDemonstrationEntry(camera: user)).explodeOffsets)
                XCTAssertTrue(shown.values.allSatisfy { $0.count == 3 && $0.allSatisfy(\.isFinite) }, "\(offset) at \(time): \(shown)")
            }
            XCTAssertEqual(demonstration.frame(at: 1.5).explodeOffsets, ["base": apart], "\(offset)")
            XCTAssertEqual(demonstration.frame(at: 3.5).explodeOffsets, ["lid": apart, "base": apart], "\(offset)")
            XCTAssertEqual(demonstration.frame(at: 4.5).explodeOffsets, ["lid": [0.5, 1, 1.5], "base": apart],
                           "It moves back from the last place it had.")
        }
        for broken in [camera { $0.target = [] }, camera { $0.target = [1, 2] }, camera { $0.target = [1e308, 0, 0] }, camera { $0.distance = 0 },
                       camera { $0.distance = -5 }, camera { $0.distance = 1e308 }, camera { $0.yaw = 1e308 }, camera { $0.elevation = .infinity }] {
            let demonstration = ProjectDemonstration(title: "Crafted", revisionID: revisionID, scriptedAspects: [.camera, .explode], steps: [
                step(camera: broken, lid: apart), step(camera: good, lid: apart), step(camera: broken, lid: apart)])
            for (time, expected) in [(0.0, nil), (0.5, nil), (1.5, nil), (2.5, good), (3.5, good), (4.5, nil), (6, nil)] as [(Double, ProjectDemonstrationCamera?)] {
                let moment = demonstration.moment(at: time), entry = ProjectDemonstrationEntry(camera: user)
                let display = ProjectDemonstrationDisplay(responseMessageID: UUID(), index: 0, demonstration: demonstration, moment: moment,
                                                          frame: demonstration.frame(at: moment, entry: entry))
                for reducing in [false, true] { XCTAssertEqual(display.viewportCamera(reducingMotion: reducing), expected, "\(broken) at \(time)") }
            }
        }
    }

    // MARK: Dimensions

    private func gap(_ label: String? = "Gap", from: String = "lid", fromSolid: Int = 1, to: String = "base", toSolid: Int = 0)
        -> ProjectDemonstrationDimension.Request {
        ProjectDemonstrationDimension.Request(label: label, from: .init(part: part(from, solid: fromSolid)),
                                              to: .init(part: part(to, solid: toSolid)))
    }

    private func measured(_ request: ProjectDemonstrationDimension.Request, value: Double) -> ProjectDemonstrationDimension {
        var from = request.from, to = request.to
        from.point = [0, 0, 0]
        to.point = [value, 0, 0]
        return ProjectDemonstrationDimension(label: request.label, from: from, to: to, value: value)
    }

    func testDimensionsCarryForwardKeepTheirPartsShownAndHoldThePose() throws {
        let latch = ProjectDemonstrationDimension.Request(label: "Hook", from: .init(feature: face("latch", solid: 2, local: 1)),
                                                          to: .init(part: part("latch", solid: 2)))
        let specs = [
            ProjectDemonstrationStepSpec(hide: ["case"], dimensions: [gap()]),
            ProjectDemonstrationStepSpec(caption: "Same gap."),
            ProjectDemonstrationStepSpec(dimensions: [latch]),
            ProjectDemonstrationStepSpec(dimensions: [])
        ]
        let demonstration = try resolve(specs)
        XCTAssertEqual(demonstration.scriptedAspects, [.pose, .visibility, .dimensions],
                       "A dimension between two parts of a design with joints holds the pose it is measured at.")
        XCTAssertEqual(demonstration.steps.map(\.dimensions), [[], [], [], []], "Dimensions are measured by the caller.")
        XCTAssertEqual(demonstration.steps.map(\.jointPositions), Array(repeating: ["lid": 35], count: 4))
        XCTAssertEqual(demonstration.steps.map(\.hiddenPartIDs), [["latch"], ["latch"], ["base", "lid"], ["base", "lid", "latch"]],
                       "Dimensioned parts are never hidden.")
        XCTAssertEqual(ProjectDemonstration.dimensionRequests(specs), [[gap()], [gap()], [latch], []])

        let onePart = try resolve([ProjectDemonstrationStepSpec(dimensions: [latch])])
        XCTAssertEqual(onePart.scriptedAspects, [.dimensions], "A dimension on one part holds in any pose.")
        let noJoints = try resolve([ProjectDemonstrationStepSpec(dimensions: [gap()])], joints: [:])
        XCTAssertEqual(noJoints.scriptedAspects, [.dimensions])
    }

    func testDimensionsShowOnceTheirStepArrivesUnlessUnchanged() throws {
        var demonstration = try resolve([
            ProjectDemonstrationStepSpec(dimensions: [gap()], transition: 1, hold: 1),
            ProjectDemonstrationStepSpec(camera: camera(yaw: 1), transition: 1, hold: 1),
            ProjectDemonstrationStepSpec(jointPositions: ["lid": 2], transition: 1, hold: 1)
        ], joints: [:])
        let first = measured(gap(), value: 4), moved = measured(gap(), value: 6)
        demonstration.steps[0].dimensions = [first]
        demonstration.steps[1].dimensions = [first]
        demonstration.steps[2].dimensions = [moved]
        XCTAssertNoThrow(try demonstration.validate())
        XCTAssertEqual(demonstration.frame(at: 0.5).dimensions, [], "None show on the way into the first step.")
        XCTAssertEqual(demonstration.frame(at: 1.5).dimensions, [first])
        XCTAssertEqual(demonstration.frame(at: 2.5).dimensions, [first], "An unchanged dimension stays while the camera moves.")
        XCTAssertEqual(demonstration.frame(at: 4.5).dimensions, [], "A changed dimension waits for its pose.")
        XCTAssertEqual(demonstration.frame(at: 5.5).dimensions, [moved])
        XCTAssertEqual(first.text, "Gap 4 mm")
        XCTAssertEqual(measured(gap(nil), value: 0.126).text, "0.13 mm")

        var unmeasured = demonstration
        unmeasured.steps[0].dimensions = [ProjectDemonstrationDimension(from: gap().from, to: gap().to, value: 4)]
        XCTAssertThrowsError(try unmeasured.validate(), "A dimension LAD has not measured is never saved.")
        var crowded = demonstration
        crowded.steps[0].dimensions = Array(repeating: first, count: ProjectDemonstrationDimension.maximumPerStep + 1)
        XCTAssertThrowsError(try crowded.validate())
        let restored = try JSONDecoder().decode(ProjectDemonstration.self, from: JSONEncoder().encode(demonstration))
        XCTAssertEqual(restored, demonstration)
    }

    // MARK: Explode

    func testExplodeMovesPartsApartForDisplayAndBackAgain() throws {
        let demonstration = try resolve([
            ProjectDemonstrationStepSpec(explode: [ProjectDemonstrationExplode(parts: ["case"], offset: [0, 0, 10]),
                                                   ProjectDemonstrationExplode(parts: ["lid"], offset: [0, 0, 20]),
                                                   ProjectDemonstrationExplode(parts: ["latch", "pcb"], offset: [0, 0, 0])], hold: 1),
            ProjectDemonstrationStepSpec(caption: "Apart.", hold: 1),
            ProjectDemonstrationStepSpec(explode: [], hold: 1)
        ])
        XCTAssertEqual(demonstration.scriptedAspects, [.explode])
        let apart: [String: [Double]] = ["base": [0, 0, 10], "lid": [0, 0, 20]]
        XCTAssertEqual(demonstration.steps.map(\.explodeOffsets), [apart, apart, [:]],
                       "Folders move their parts, a later group wins, and unmoved parts are left out.")
        XCTAssertEqual(demonstration.steps.map(\.transition), [1, 0, 1], "Moving parts apart eases by default.")
        XCTAssertEqual(demonstration.frame(at: 0.5).explodeOffsets, ["base": [0, 0, 5], "lid": [0, 0, 10]],
                       "Parts ease apart from where the pose puts them.")
        XCTAssertEqual(demonstration.frame(at: 2.5).explodeOffsets, apart)
        XCTAssertEqual(demonstration.frame(at: 3.5).explodeOffsets, ["base": [0, 0, 5], "lid": [0, 0, 10]])
        XCTAssertEqual(demonstration.frame(at: 5).explodeOffsets, [:])
        XCTAssertNil(try resolve([ProjectDemonstrationStepSpec(caption: "None.")]).frame(at: 1).explodeOffsets)
        let again = ProjectDemonstrationEntry(explodeOffsets: ["lid": [0, 0, 40]])
        XCTAssertEqual(demonstration.frame(at: 0.5, entry: again).explodeOffsets, ["base": [0, 0, 5], "lid": [0, 0, 30]],
                       "Playing again eases from the explode shown at the end.")

        var invalid = demonstration
        invalid.steps[0].explodeOffsets = ["lid": [0, .nan, 0]]
        XCTAssertThrowsError(try invalid.validate())
        let quarterTurn: [Double] = [0, -1, 0, 5, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
        let exploded = ProjectDemonstrationTargets.exploding([1: quarterTurn], by: [1: SIMD3(1, 2, 3), 2: SIMD3(0, 0, 4)])
        XCTAssertEqual(exploded[1], [0, -1, 0, 6, 1, 0, 0, 2, 0, 0, 1, 3, 0, 0, 0, 1], "An explode applies after the pose.")
        XCTAssertEqual(exploded[2], [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 4, 0, 0, 0, 1])
        XCTAssertEqual(ProjectDemonstrationTargets.solidOffsets(apart, in: hierarchy), [0: SIMD3(0, 0, 10), 1: SIMD3(0, 0, 20)])
    }

    // MARK: Persistence

    private func savedDemonstration() throws -> ProjectDemonstration {
        try resolve([
            ProjectDemonstrationStepSpec(camera: camera(yaw: -0.4), jointPositions: ["lid": -0.0],
                                         highlight: [ProjectDemonstrationHighlightGroup(label: "A", parts: [part("latch", solid: 2)],
                                                                                        features: [face("base", solid: 0, local: 7)])],
                                         caption: "The latch (A) has to pass the catch lip."),
            ProjectDemonstrationStepSpec(section: .plane(section(x: 0.30000000000000004)), ghost: ["lid"])
        ], joints: ["lid": 35])
    }

    func testDemonstrationsRoundTripWithTheirResponse() throws {
        let demonstration = try savedDemonstration()
        let revision = ProjectRevision(model: .bracket, parts: hierarchy)
        let alternative = ProjectDemonstration(id: "lid", title: "The lid instead", revisionID: demonstration.revisionID,
                                               scriptedAspects: [.highlight], steps: [demonstration.steps[1]])
        let response = ChatMessage(role: "assistant", content: "The short wall on the left.", phase: "response",
                                   demonstrations: [demonstration, alternative])
        var project = LADProject(messages: [ChatMessage(role: "user", content: "Which wall?"), response],
                                 revisions: [revision], selectedRevisionID: revision.id, projectID: UUID())
        let restored = try ProjectStore.decode(ProjectStore.encode(project))
        XCTAssertEqual(restored.messages, project.messages)
        XCTAssertEqual(restored.messages[1].demonstrations?.first?.steps[0].jointPositions?["lid"]?.sign, .minus)
        XCTAssertEqual(restored.messages[1].demonstrations?.map(\.id), [nil, "lid"], "A response keeps its demonstrations in order.")

        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-demonstration-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: parent); ProjectPackage.clearSessionCache() }
        let url = parent.appendingPathComponent("Design.lad", isDirectory: true)
        try ProjectStore.write(project, to: url)
        project.showGrid = false
        try ProjectStore.write(project, to: url)
        ProjectPackage.clearSessionCache()
        XCTAssertEqual(try ProjectStore.read(from: url).messages, project.messages)
    }

    func testMessagesWithoutDemonstrationsKeepTheirEncoding() throws {
        let message = ChatMessage(role: "assistant", content: "Ready.", phase: "final_answer")
        var writer = ProjectArchive.AssetWriter()
        let archived = try JSONEncoder().encode(ProjectArchive.ArchivedMessage(message, writer: &writer))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: archived) as? [String: Any])
        XCTAssertNil(json["demonstrations"])
        let legacy = Data(#"{"id":"\#(message.id)","role":"assistant","content":"Ready.","date":0,"phase":"final_answer"}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(ProjectArchive.ArchivedMessage.self, from: legacy).demonstrations)
    }

    func testRequestViewsRecordAShownDemonstrationApartFromTheSelection() throws {
        let demonstration = try savedDemonstration()
        var view = ProjectRequestView(revisionID: revisionID, parts: [part("pcb", solid: 3)], hiddenPartIDs: ["pcb"])
        view.demonstration = ProjectRequestDemonstration(responseMessageID: UUID(), step: 1,
                                                         highlight: demonstration.steps[1].highlight, ghostedPartIDs: ["lid"])
        XCTAssertNoThrow(try view.validate())
        let request = ChatMessage(role: "user", content: "Why does it bind?", requestView: view, originRevisionID: revisionID)
        let restored = try ProjectStore.decode(ProjectStore.encode(LADProject(messages: [request], revisions: [], selectedRevisionID: nil)))
        XCTAssertEqual(restored.messages[0].requestView, view)
        XCTAssertEqual(restored.messages[0].requestView?.parts.map(\.partID), ["pcb"], "The user's selection stays separate.")

        var invalid = view
        invalid.demonstration?.step = -1
        XCTAssertThrowsError(try invalid.validate())
        var named = view
        named.demonstration?.demonstrationID = "lid-only"
        XCTAssertNoThrow(try named.validate())
        named.demonstration?.demonstrationID = "not/an id"
        XCTAssertThrowsError(try named.validate())
        invalid = view
        invalid.demonstration?.highlight?[0].parts[0].path = ["line\nbreak"]
        XCTAssertThrowsError(try invalid.validate())
    }
}

extension ProjectDemonstrationCameraRequest {
    /// The explicit lad_render camera, a position and target, that shows `camera`'s view without roll.
    static func exactly(_ camera: ProjectDemonstrationCamera) -> Self {
        let position = camera.rig().position
        return Self(camera: CADAgentCamera(position: [position.x, position.y, position.z], target: camera.target))
    }
}

extension ProjectDemonstration {
    /// What the viewport shows `time` seconds from the beginning.
    func frame(at time: Double, entry: ProjectDemonstrationEntry = .init(),
               version: ProjectDemonstrationVersion? = nil) -> ProjectDemonstrationFrame {
        frame(at: moment(at: time), entry: entry, version: version)
    }

    /// Seconds from the beginning to the moment `transitionProgress` of the way into the step's transition.
    func time(ofStep index: Int, transitionProgress: Double = 1) -> Double {
        time(at: moment(ofStep: index, transitionProgress: transitionProgress))
    }
}

extension AppState {
    /// Moves the shown demonstration to `time` seconds from the beginning.
    func setDemonstrationTime(_ time: Double) {
        guard let demonstration = demonstrationDisplay?.demonstration else { return }
        setDemonstrationMoment(demonstration.moment(at: time))
    }
}
