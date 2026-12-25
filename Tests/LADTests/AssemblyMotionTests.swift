import XCTest
@testable import LAD

final class AssemblyMotionTests: XCTestCase {
    func testOffsetMateFramesAlignAndRotateAroundTheirOwnOrigins() throws {
        let motion = AssemblyMotion(grounded: ["base"], connectors: [
            .init(id: "base-axis", part: "base", origin: [1, 2, 3]),
            .init(id: "arm-axis", part: "arm", origin: [10, 0, 0])
        ], joints: [.init(id: "hinge", name: "Hinge", type: .revolute, parent: "base-axis", child: "arm-axis")])
        let pose = try motion.move(parts: pair, to: ["hinge": 90], driving: "hinge")
        XCTAssertNil(pose.solidTransforms[0])
        assertPoint(transform([10, 0, 0], pose.solidTransforms[1]), [1, 2, 3])
        assertPoint(transform([11, 0, 0], pose.solidTransforms[1]), [1, 3, 3])
        XCTAssertEqual(pose.positions["hinge"], 90)
    }

    func testSweptPositionsAreEvenlySpacedFromEndToEndAndNeverBeyond() {
        var roundedBeyond = 0
        for from in stride(from: -30, through: 30, by: 7) {
            for to in stride(from: -29, through: 31, by: 3) {
                for steps in [2, 3, 7, 73, 360, 361] {
                    // In tenths, whose sums and fractions round. Each exact
                    // position is one fraction of whole numbers.
                    let start = Double(from) / 10, end = Double(to) / 10, last = steps - 1
                    let positions = AssemblyMotion.sweep(from: start, to: end, steps: steps)
                    XCTAssertEqual(positions.count, steps)
                    XCTAssertEqual(positions.first, start)
                    XCTAssertEqual(positions.last, end)
                    XCTAssertTrue(positions.allSatisfy((min(start, end)...max(start, end)).contains), "\(start) to \(end) in \(steps)")
                    for (step, position) in positions.enumerated() {
                        XCTAssertEqual(position, Double(from * (last - step) + to * step) / Double(10 * last), accuracy: 1e-14)
                    }
                    if start + (end - start) != end { roundedBeyond += 1 }
                }
            }
        }
        XCTAssertGreaterThan(roundedBeyond, 0, "The cases must include ends that rounding misses")
        XCTAssertEqual(AssemblyMotion.sweep(from: 0.8, to: 0.8, steps: 3), [0.8, 0.8, 0.8])
    }

    func testSliderUsesConnectorAxisRatherThanWorldZ() throws {
        let motion = AssemblyMotion(grounded: ["base"], connectors: [
            .init(id: "base-axis", part: "base", origin: [0, 0, 0], xAxis: [0, 1, 0], zAxis: [1, 0, 0]),
            .init(id: "arm-axis", part: "arm", origin: [0, 0, 0], xAxis: [0, 1, 0], zAxis: [1, 0, 0])
        ], joints: [.init(id: "slide", type: .slider, parent: "base-axis", child: "arm-axis", limits: [-20, 20])])
        let pose = try motion.move(parts: pair, to: ["slide": 12.5], driving: "slide")
        assertPoint(transform([1, 2, 3], pose.solidTransforms[1]), [13.5, 2, 3])
    }

    func testGroundingChildTraversesJointInReverse() throws {
        var motion = hinge()
        motion.grounded = ["arm"]
        let pose = try motion.move(parts: pair, to: ["hinge": 90], driving: "hinge")
        XCTAssertNil(pose.solidTransforms[1])
        assertPoint(transform([1, 0, 0], pose.solidTransforms[0]), [0, -1, 0])
    }

    func testFixedJointCarriesAChildThroughAChainWithoutMovingAnUnrelatedPart() throws {
        let parts = pair + [.init(id: "tool", name: "Tool", solidIndices: [2]),
                            .init(id: "other", name: "Other", solidIndices: [3])]
        var motion = hinge()
        motion.connectors += [.init(id: "arm-tip", part: "arm", origin: [2, 0, 0]),
                              .init(id: "tool-mount", part: "tool", origin: [2, 0, 0])]
        motion.joints += [.init(id: "mount", type: .fixed, parent: "arm-tip", child: "tool-mount")]
        let pose = try motion.move(parts: parts, to: ["hinge": 90], driving: "hinge")
        assertPoint(transform([3, 0, 0], pose.solidTransforms[2]), [0, 3, 0])
        XCTAssertNil(pose.solidTransforms[3])
        XCTAssertEqual(pose.positions["mount"], 0)
    }

    func testIdentityPoseOmitsNativeTransformWorkAndDefaultsRoundTrip() throws {
        let data = Data("""
        {"grounded":["base"],"connectors":[{"id":"base-axis","part":"base","origin":[0,0,0]},
                       {"id":"arm-axis","part":"arm","origin":[0,0,0]}],
         "joints":[{"id":"hinge","type":"revolute","parent":"base-axis","child":"arm-axis"}]}
        """.utf8)
        let motion = try JSONDecoder().decode(AssemblyMotion.self, from: data)
        XCTAssertEqual(motion.joints[0].position, 0)
        XCTAssertEqual(motion.joints[0].name, "hinge")
        XCTAssertEqual(try motion.solve(parts: pair).solidTransforms, [:])
        XCTAssertEqual(try JSONDecoder().decode(AssemblyMotion.self, from: JSONEncoder().encode(motion)), motion)
    }

    func testInvalidReferencesAxesLimitsAndAmbiguousPartOwnershipAreRejected() {
        var candidates = [AssemblyMotion]()
        var value = hinge(); value.connectors[1].part = "missing"; candidates.append(value)
        value = hinge(); value.connectors[1].xAxis = [0, 0, 2]; candidates.append(value)
        value = hinge(); value.connectors[1].xAxis = [2, 0, 0]; candidates.append(value)
        value = hinge(); value.connectors[1].origin = [.nan, 0, 0]; candidates.append(value)
        value = hinge(); value.connectors[1].id = value.connectors[0].id; candidates.append(value)
        value = hinge(); value.joints[0].child = "missing"; candidates.append(value)
        value = hinge(); value.joints[0].limits = [10, -10]; candidates.append(value)
        value = hinge(); value.joints[0].limits = [10, 20]; candidates.append(value)
        value = hinge(); value.joints[0].type = .fixed; value.joints[0].position = 1; candidates.append(value)
        value = hinge(); value.grounded = ["base", "base"]; candidates.append(value)
        for candidate in candidates { XCTAssertThrowsError(try candidate.solve(parts: pair)) }
        XCTAssertThrowsError(try hinge().solve(parts: [pair[0], .init(id: "arm", name: "Arm", solidIndices: [0])]))
        XCTAssertThrowsError(try hinge().solve(parts: [pair[0], .init(id: "arm", name: "Arm", solidIndices: [], children: [pair[1]])]))
        XCTAssertThrowsError(try hinge().solve(parts: pair, positions: ["missing": 0]))
        XCTAssertThrowsError(try hinge().solve(parts: pair, positions: ["hinge": .infinity]))
    }

    func testRequestedPositionOutsideLimitsIsRejectedWithoutClamping() {
        var motion = hinge()
        motion.joints[0].limits = [-45, 45]
        XCTAssertThrowsError(try motion.move(parts: pair, to: ["hinge": 46], driving: "hinge"))
        XCTAssertNoThrow(try motion.move(parts: pair, to: ["hinge": -45], driving: "hinge"))
    }

    func testPositionThatRoundsPastALimitIsAtItAndOthersAreRejected() throws {
        for type in [AssemblyJoint.Kind.revolute, .slider] {
            for limit in [0, 0.001, 1.1, 110, 28274.333882308138, 1e8] {
                for side in [1.0, -1] {
                    var motion = hinge()
                    motion.joints[0].type = type; motion.joints[0].limits = [side * limit, -side * 7].sorted()
                    for driving in ["hinge", nil] {
                        func reached(_ position: Double) throws -> Double? {
                            try motion.move(parts: pair, to: ["hinge": side * position], driving: driving).positions["hinge"]
                        }
                        let message = "\(type) \(side * limit)"
                        XCTAssertEqual(try reached(limit), side * limit, message)
                        XCTAssertEqual(try reached(limit.nextUp), side * limit, message)
                        XCTAssertEqual(try reached(limit - 0.0005), side * (limit - 0.0005), message)
                        XCTAssertThrowsError(try reached(limit + 1e-5), message) {
                            XCTAssertEqual($0.localizedDescription, "The position of Hinge is outside its motion limits.")
                        }
                    }
                    motion.joints[0].position = side * limit.nextUp
                    XCTAssertEqual(try motion.solve(parts: pair).positions["hinge"], side * limit)
                    motion.joints[0].position = side * (limit + 1e-5)
                    XCTAssertThrowsError(try motion.solve(parts: pair))
                }
            }
        }
    }

    func testClosedMechanismRestingOnALimitIsAtItAndCanBeSolvedAgain() throws {
        for step in 1...400 {
            // Turning the crank halfway back pushes the piston to its limit.
            let crank = 5 + Double(step) * 0.4, limit = PlanarLinkage.pistonX(crank / 2) - PlanarLinkage.pistonX(crank)
            var linkage = PlanarLinkage.sliderCrank(at: crank)
            linkage.motion.joints[3].limits = [-200, limit]
            let pose = try linkage.motion.move(parts: linkage.parts, to: ["crank": -crank / 2], driving: "crank")
            XCTAssertLessThanOrEqual(try XCTUnwrap(pose.positions["slide"]), limit)
            XCTAssertEqual(try XCTUnwrap(pose.positions["slide"]), limit, accuracy: 1e-6)
            let again = try linkage.motion.solve(parts: linkage.parts, positions: pose.positions)
            for (id, position) in pose.positions { XCTAssertEqual(try XCTUnwrap(again.positions[id]), position, accuracy: 1e-9, id) }
            XCTAssertNoThrow(try linkage.motion.move(parts: linkage.parts, from: pose.positions, to: ["crank": 0], driving: "crank"))
            XCTAssertThrowsError(try linkage.motion.move(parts: linkage.parts, from: pose.positions,
                                                         to: ["crank": -crank / 2 - 0.1], driving: "crank"))
        }
    }

    func testClosedFourBarUpdatesPassiveJointsAndPreservesBranchContinuity() throws {
        let (motion, parts) = fourBar()
        let pose = try motion.move(parts: parts, to: ["a": 30], driving: "a")
        XCTAssertEqual(pose.positions["a"]!, 30, accuracy: 1e-8)
        XCTAssertEqual(pose.positions["b"]!, -30, accuracy: 1e-5)
        XCTAssertEqual(pose.positions["c"]!, 30, accuracy: 1e-5)
        XCTAssertEqual(pose.positions["d"]!, 30, accuracy: 1e-5)
        let dx = -0.5, dy = sqrt(3) / 2 - 1
        assertPoint(transform([0, 1, 0], pose.solidTransforms[2]), [dx, 1 + dy, 0], accuracy: 1e-6)
        assertPoint(transform([4, 1, 0], pose.solidTransforms[2]), [4 + dx, 1 + dy, 0], accuracy: 1e-6)
        let replay = try motion.solve(parts: parts, positions: pose.positions)
        for solid in pose.solidTransforms.keys {
            assertPoint(transform([1, 2, 3], replay.solidTransforms[solid]), transform([1, 2, 3], pose.solidTransforms[solid]), accuracy: 1e-6)
        }
        let next = try motion.move(parts: parts, from: pose.positions, to: ["a": 35], driving: "a")
        XCTAssertEqual(next.positions["b"]!, -35, accuracy: 1e-5)
        XCTAssertEqual(next.positions["d"]!, 35, accuracy: 1e-5)
    }

    func testClosedMechanismStaysInItsConfigurationHoweverFarAJointMoves() throws {
        let linkage = PlanarLinkage.sliderCrank(at: 30)
        for start in [0.0, 30, 100, -170] {
            let from = try linkage.motion.move(parts: linkage.parts, from: ["crank": 0], to: ["crank": start - 30], driving: "crank")
            for turn in [15.0, 75, 105, -120, 179, 180, -180, 270, -350, 360, 725] {
                let crank = start - 30 + turn
                let pose = try linkage.motion.move(parts: linkage.parts, from: from.positions, to: ["crank": crank], driving: "crank")
                XCTAssertEqual(pose.positions["crank"], crank)
                assertPoint(transform([PlanarLinkage.pistonX(30), 0, 0], pose.solidTransforms[3]),
                            [PlanarLinkage.pistonX(start + turn), 0, 0], accuracy: 1e-6)
            }
        }
    }

    func testSweepFromHalfATurnBackStaysInTheConfigurationShown() throws {
        let linkage = PlanarLinkage.sliderCrank(at: 0)
        var current = [String: Double]()
        for crank in stride(from: -180.0, through: 180, by: 5) {
            let pose = try linkage.motion.move(parts: linkage.parts, from: current, to: ["crank": crank], driving: "crank")
            XCTAssertEqual(pose.positions["slide"]!, PlanarLinkage.pistonX(crank) - 70, accuracy: 1e-6)
            current = pose.positions
        }
    }

    func testDrivenPistonGoesToTheEndsOfItsTravelAndNoFurther() throws {
        // The crank is 20 long and the rod 50, so the piston travels from 30 to 70.
        let linkage = PlanarLinkage.sliderCrank(at: 60), built = PlanarLinkage.pistonX(60)
        for x in [30.0, 30.5, 45, 69.5, 70] {
            let pose = try linkage.motion.move(parts: linkage.parts, to: ["slide": x - built], driving: "slide")
            let crank = 60 + pose.positions["crank"]!
            XCTAssertEqual(PlanarLinkage.pistonX(crank), x, accuracy: 1e-6)
            XCTAssertTrue((-1e-3...180.001).contains(crank), "The crank stays on its side: \(crank)")
        }
        for x in [-45.0, 0, 29.9, 70.1, 500] {
            XCTAssertThrowsError(try linkage.motion.move(parts: linkage.parts, to: ["slide": x - built], driving: "slide")) {
                XCTAssertTrue($0.localizedDescription.contains("cannot reach this position"), $0.localizedDescription)
                XCTAssertTrue($0.localizedDescription.contains("slide"), $0.localizedDescription)
            }
        }
    }

    func testFreelyTurningJointReachesAnAngleTheOtherWayRound() throws {
        // The crank passes 0 but not 180, where the other links are too short.
        let linkage = try XCTUnwrap(PlanarLinkage.fourBar(ground: 40, crank: 30, coupler: 25, rocker: 30, at: 60))
        let pose = try linkage.motion.move(parts: linkage.parts, to: ["a": 240], driving: "a")
        XCTAssertEqual(pose.positions["a"], 240)
        let reached = try XCTUnwrap(PlanarLinkage.fourBar(ground: 40, crank: 30, coupler: 25, rocker: 30, at: 300))
        let built = linkage.motion.connectors.first { $0.id == "c1" }!.origin
        assertPoint(transform(built, pose.solidTransforms[2]), reached.motion.connectors.first { $0.id == "c1" }!.origin, accuracy: 1e-6)
        XCTAssertThrowsError(try linkage.motion.move(parts: linkage.parts, to: ["a": 120], driving: "a"))
    }

    func testParallelogramStaysOneThroughAndFromItsFlatPoses() throws {
        // Flat, it could also go on as an antiparallelogram.
        let linkage = try XCTUnwrap(PlanarLinkage.fourBar(ground: 40, crank: 20, coupler: 40, rocker: 20, at: 90))
        for (start, end) in [(0.0, 180.0), (0, -250), (90, 91), (90, 170), (90, 45), (-90, 0), (-90, 200), (30, 750)] {
            let from = try linkage.motion.move(parts: linkage.parts, to: ["a": start], driving: "a")
            let pose = try linkage.motion.move(parts: linkage.parts, from: from.positions, to: ["a": end], driving: "a")
            XCTAssertEqual(remainder(pose.positions["d"]! - end, 360), 0, accuracy: 1e-4, "\(start) to \(end)")
            XCTAssertEqual(remainder(pose.positions["b"]! + end, 360), 0, accuracy: 1e-4, "\(start) to \(end)")
        }
    }

    func testRequestedPositionsOfAClosedMechanismAreExact() throws {
        let linkage = PlanarLinkage.sliderCrank(at: 30)
        func move(_ requested: [String: Double], driving: String? = nil) throws -> [String: Double] {
            try linkage.motion.move(parts: linkage.parts, to: requested, driving: driving).positions
        }
        let far = try move(["crank": 170])
        XCTAssertEqual(far["crank"], 170)
        XCTAssertEqual(far["slide"]!, PlanarLinkage.pistonX(200) - PlanarLinkage.pistonX(30), accuracy: 1e-6)
        // A whole pose is taken as it is, in its own configuration.
        let turn = 180 + 2 * asin(0.2) * 180 / .pi, travel = -2 * (2500 - 100.0).squareRoot()
        let mirrored = try move(["crank": 0, "pin": turn, "wrist": -turn, "slide": travel])
        XCTAssertEqual(mirrored["crank"]!, 0, accuracy: 1e-6)
        XCTAssertEqual(mirrored["slide"]!, travel, accuracy: 1e-6)
        // Otherwise the driving joint's is, whatever else is asked of the others.
        let driven = try move(["crank": 150, "slide": 1], driving: "crank")
        XCTAssertEqual(driven["crank"], 150)
        XCTAssertEqual(driven["slide"]!, PlanarLinkage.pistonX(180) - PlanarLinkage.pistonX(30), accuracy: 1e-6)
    }

    func testClosedMechanismCannotViolatePassiveJointLimit() {
        var (motion, parts) = fourBar()
        motion.joints[1].limits = [-20, 20]
        XCTAssertThrowsError(try motion.move(parts: parts, to: ["a": 30], driving: "a"))
    }

    func testLargeClosedMechanismKeepsPhysicalClosureTolerance() throws {
        var (motion, parts) = fourBar()
        for index in motion.connectors.indices { motion.connectors[index].origin = motion.connectors[index].origin.map { $0 * 100_000 } }
        let pose = try motion.move(parts: parts, to: ["a": 30], driving: "a")
        let coupled = transform([400_000, 100_000, 0], pose.solidTransforms[2])
        let follower = transform([400_000, 100_000, 0], pose.solidTransforms[3])
        assertPoint(coupled, follower, accuracy: 1e-6)
    }

    func testClosedLoopLeavesManyUnrelatedOpenJointsAndLockedCoordinatesUnchanged() throws {
        var (motion, parts) = fourBar()
        for index in 0..<200 {
            let identity = "open-\(index)"
            parts.append(.init(id: identity, name: identity, solidIndices: [index + 4]))
            motion.connectors.append(.init(id: identity, part: identity, origin: [0, 0, 0]))
            motion.joints.append(.init(id: identity, type: .revolute, parent: "a0", child: identity,
                                       position: 20, limits: index == 199 ? [20, 20] : [-45, 45]))
        }
        let pose = try motion.move(parts: parts, to: ["a": 30], driving: "a")
        XCTAssertEqual(pose.positions["b"]!, -30, accuracy: 1e-5)
        for index in 0..<200 {
            XCTAssertEqual(pose.positions["open-\(index)"], 20)
            assertPoint(transform([1, 0, 0], pose.solidTransforms[index + 4]), [cos(.pi / 9), sin(.pi / 9), 0])
        }
    }

    func testCommonUpstreamJointMovesAClosedMechanismAsOneRigidAssembly() throws {
        var (motion, parts) = fourBar()
        parts.append(.init(id: "mount", name: "Mount", solidIndices: [4]))
        motion.grounded = ["mount"]
        motion.connectors.append(.init(id: "mount", part: "mount", origin: [0, 0, 0]))
        motion.joints.append(.init(id: "mount", type: .revolute, parent: "mount", child: "a0", position: 17))
        let pose = try motion.move(parts: parts, to: ["a": 30], driving: "a")
        XCTAssertEqual(pose.positions["mount"], 17)
        XCTAssertEqual(pose.positions["b"]!, -30, accuracy: 1e-5)
        let x = -0.5, y = sqrt(3) / 2, angle = 17 * Double.pi / 180
        assertPoint(transform([0, 1, 0], pose.solidTransforms[2]),
                    [x * cos(angle) - y * sin(angle), x * sin(angle) + y * cos(angle), 0], accuracy: 1e-6)
    }

    func testCancelledTaskDoesNotPublishEvenAnImmediatelySolvableTreePose() async {
        let motion = hinge(), parts = pair
        let calculation = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try motion.solve(parts: parts)
        }
        do {
            _ = try await calculation.value
            XCTFail("A cancelled solve must throw before publishing its pose")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected cancellation result: \(error)")
        }
    }

    func testInconsistentFixedLoopAndConflictingGroundsFail() {
        var motion = hinge()
        motion.joints[0].type = .fixed
        motion.connectors += [.init(id: "other-base", part: "base", origin: [1, 0, 0]),
                              .init(id: "other-arm", part: "arm", origin: [0, 0, 0])]
        motion.joints += [.init(id: "other", type: .fixed, parent: "other-base", child: "other-arm")]
        XCTAssertThrowsError(try motion.solve(parts: pair))
        motion = hinge(); motion.grounded = ["base", "arm"]
        XCTAssertThrowsError(try motion.move(parts: pair, to: ["hinge": 30], driving: "hinge"))
    }

    func testConnectedAssembliesRequireExplicitGroundAndUnusedPartsStayStationary() throws {
        var motion = hinge(); motion.grounded = []
        XCTAssertThrowsError(try motion.move(parts: pair, to: ["hinge": 90], driving: "hinge"))
        motion.joints = []
        let pose = try motion.solve(parts: pair)
        XCTAssertNil(pose.solidTransforms[0])
        XCTAssertNil(pose.solidTransforms[1])
    }

    private var pair: [PartNode] {
        [.init(id: "base", name: "Base", solidIndices: [0]), .init(id: "arm", name: "Arm", solidIndices: [1])]
    }

    private func hinge() -> AssemblyMotion {
        AssemblyMotion(grounded: ["base"], connectors: [
            .init(id: "base-axis", part: "base", origin: [0, 0, 0]),
            .init(id: "arm-axis", part: "arm", origin: [0, 0, 0])
        ], joints: [.init(id: "hinge", name: "Hinge", type: .revolute, parent: "base-axis", child: "arm-axis")])
    }

    private func fourBar() -> (AssemblyMotion, [PartNode]) {
        let names = ["ground", "crank", "coupler", "follower"]
        let parts = names.enumerated().map { PartNode(id: $0.element, name: $0.element, solidIndices: [$0.offset]) }
        let connectors: [AssemblyConnector] = [
            .init(id: "a0", part: "ground", origin: [0, 0, 0]), .init(id: "a1", part: "crank", origin: [0, 0, 0]),
            .init(id: "b1", part: "crank", origin: [0, 1, 0]), .init(id: "b2", part: "coupler", origin: [0, 1, 0]),
            .init(id: "c2", part: "coupler", origin: [4, 1, 0]), .init(id: "c3", part: "follower", origin: [4, 1, 0]),
            .init(id: "d0", part: "ground", origin: [4, 0, 0]), .init(id: "d3", part: "follower", origin: [4, 0, 0])
        ]
        let joints: [AssemblyJoint] = [
            .init(id: "a", type: .revolute, parent: "a0", child: "a1", limits: [-60, 60]),
            .init(id: "b", type: .revolute, parent: "b1", child: "b2", limits: [-90, 90]),
            .init(id: "c", type: .revolute, parent: "c2", child: "c3", limits: [-90, 90]),
            .init(id: "d", type: .revolute, parent: "d0", child: "d3", limits: [-90, 90])
        ]
        return (AssemblyMotion(grounded: ["ground"], connectors: connectors, joints: joints), parts)
    }

    private func transform(_ point: [Double], _ matrix: [Double]?) -> [Double] {
        let matrix = matrix ?? AssemblyPose.identityTransform
        return (0..<3).map { matrix[$0 * 4] * point[0] + matrix[$0 * 4 + 1] * point[1] + matrix[$0 * 4 + 2] * point[2] + matrix[$0 * 4 + 3] }
    }

    private func assertPoint(_ actual: [Double], _ expected: [Double], accuracy: Double = 1e-8,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.count, expected.count, file: file, line: line)
        for (actual, expected) in zip(actual, expected) { XCTAssertEqual(actual, expected, accuracy: accuracy, file: file, line: line) }
    }
}

/// Parts pinned together at points and sliding along X, in the XY plane. Joint
/// positions count from the pose it is built in; its first part is the ground.
struct PlanarLinkage {
    var parts = [PartNode(id: "ground", name: "ground", solidIndices: [0])]
    var motion = AssemblyMotion(grounded: ["ground"], connectors: [], joints: [])

    mutating func join(_ id: String, _ parent: String, _ child: String, at point: [Double],
                       type: AssemblyJoint.Kind = .revolute, limits: [Double]? = nil) {
        for (end, part) in [(0, parent), (1, child)] {
            if !parts.contains(where: { $0.id == part }) { parts.append(.init(id: part, name: part, solidIndices: [parts.count])) }
            motion.connectors.append(.init(id: "\(id)\(end)", part: part, origin: point + [0],
                                           xAxis: type == .slider ? [0, 1, 0] : [1, 0, 0], zAxis: type == .slider ? [1, 0, 0] : [0, 0, 1]))
        }
        motion.joints.append(.init(id: id, type: type, parent: "\(id)0", child: "\(id)1", limits: limits))
    }

    /// A crank 20 long at the origin, and a rod 50 long to a piston on X.
    static func sliderCrank(at degrees: Double) -> PlanarLinkage {
        var linkage = PlanarLinkage()
        let angle = degrees * .pi / 180, piston = [pistonX(degrees), 0]
        linkage.join("crank", "ground", "crank", at: [0, 0])
        linkage.join("pin", "crank", "rod", at: [20 * cos(angle), 20 * sin(angle)])
        linkage.join("wrist", "rod", "piston", at: piston)
        linkage.join("slide", "ground", "piston", at: piston, type: .slider)
        return linkage
    }

    /// Where the piston is with the crank at `degrees`.
    static func pistonX(_ degrees: Double) -> Double {
        let angle = degrees * .pi / 180
        return 20 * cos(angle) + (2500 - pow(20 * sin(angle), 2)).squareRoot()
    }

    /// Pins a, b, c and d around a four-bar whose ground is on X, its crank
    /// at `degrees`. The rocker's end is left of the line from the crank's.
    static func fourBar(ground: Double, crank: Double, coupler: Double, rocker: Double, at degrees: Double) -> PlanarLinkage? {
        var linkage = PlanarLinkage()
        let angle = degrees * .pi / 180, x = crank * cos(angle), y = crank * sin(angle)
        let dx = ground - x, dy = -y, span = hypot(dx, dy)
        let along = (coupler * coupler - rocker * rocker + span * span) / (2 * span), square = coupler * coupler - along * along
        guard square >= 0 else { return nil }
        let aside = square.squareRoot()
        linkage.join("a", "ground", "crank", at: [0, 0])
        linkage.join("b", "crank", "coupler", at: [x, y])
        linkage.join("c", "coupler", "rocker", at: [x + (dx * along - dy * aside) / span, y + (dy * along + dx * aside) / span])
        linkage.join("d", "ground", "rocker", at: [ground, 0])
        return linkage
    }
}
