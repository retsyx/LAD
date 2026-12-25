import simd
import XCTest
@testable import LAD

/// Overlaps in the cuts of display meshes, against those of the exact shapes.
final class CADSectionOutlinesTests: XCTestCase {
    private typealias Parts = RoundTestParts
    private typealias Point = SIMD2<Double>

    func testShaftsOverlapTheirBoresOnlyByTheirFit() throws {
        for (diameter, corners) in [(3.0, 24), (30, 48), (300, 96)] {
            let bore = diameter / 2, length = bore
            for fit in [-0.2, -0.05, -0.01, 0, 0.01, 0.05, 0.2] {
                let shaft = bore + fit / 2
                // At the last place a loose shaft runs into one side.
                for offset in [0, abs(fit) / 2, abs(fit) * 0.8] {
                    for (bored, turned) in [(corners, 0.0), (corners, .pi / Double(corners)), (corners - 5, 0.3)] {
                        var parts = Parts()
                        parts.add(Parts.sleeve(bore: bore, bore * 1.5, -length...length), corners: bored)
                        parts.add(Parts.shaft(shaft, -1.5 * length...1.5 * length), corners: corners, turned: turned, center: Point(offset, 0))
                        let mesh = try prepared(parts)

                        let across = .pi * shaft * shaft - Parts.common(shaft, bore, distance: offset), slant = 35 * Double.pi / 180
                        var cuts = [("across", SIMD3(0.13 * length, 0, 0), SIMD3(1.0, 0, 0), across, 2 * .pi * bore),
                                    ("slanted", .zero, SIMD3(cos(slant), 0, sin(slant)), across / cos(slant), 2 * .pi * bore / cos(slant) / cos(slant))]
                        for height in [0, 0.3, 0.8] {
                            let sides = Point(shaft, bore).map { ($0 * $0 - pow(height * bore, 2)).squareRoot() }
                            let width = max(0, sides.x + offset - sides.y) + max(0, sides.x - offset - sides.y)
                            cuts.append(("along at \(height)", SIMD3(0, 0, height * bore), SIMD3(0, 0, 1), width * 2 * length,
                                         4 * length / (1 - height * height).squareRoot()))
                        }
                        for (cut, point, normal, exact, edge) in cuts {
                            try check(mesh, at: point, normal, exact: exact, along: edge,
                                      "Ø\(diameter) \(fit) off \(offset), turned \(turned), \(cut)")
                        }
                    }
                }
            }
        }
    }

    func testATouchingShaftStaysClearAndAPressFitShowsWhereverThePlaneMoves() throws {
        for fit in [0, 0.02] {
            var parts = Parts()
            parts.add(Parts.sleeve(bore: 20, 30, -15...15), corners: 52)
            parts.add(Parts.shaft(20 + fit / 2, -20...20), corners: 52, turned: 0.05)
            let mesh = try prepared(parts)
            for degrees in stride(from: 0.0, through: 90, by: 3) {
                for offset in stride(from: 0.0, through: 14, by: 2) {
                    let angle = degrees * .pi / 180, normal = SIMD3(cos(angle), 0, sin(angle))
                    let plane = try XCTUnwrap(CADSectionPlane(point: offset * normal, normal: normal, cameraRight: SIMD3(0, 1, 0)))
                    let cap = try CADSectionCapMesh(mesh: mesh, plane: plane, transforms: [:], hidden: [], partOwners: [:], wire: false)
                    XCTAssertTrue(cap.marksOverlaps)
                    if fit == 0 {
                        XCTAssertEqual(cap.overlapArea, 0, "\(degrees)° at \(offset)")
                    } else {
                        // At least the thickness along both sides of the shortest cut.
                        XCTAssertGreaterThan(cap.overlapArea, 0.01 * 2 * 15, "\(degrees)° at \(offset)")
                    }
                }
            }
        }
    }

    /// There the exact rim meets the plane far from where the display's does.
    func testATouchingShaftStaysClearWhereThePlaneGrazesTheRimOfItsBore() throws {
        var parts = Parts()
        parts.add(Parts.sleeve(bore: 20, 30, -15...15), corners: 40)
        parts.add(Parts.shaft(20, -20...20), corners: 40, turned: 0.05)
        let mesh = try prepared(parts)
        for degrees in stride(from: 15.0, through: 60, by: 15) {
            for turned in stride(from: -0.02, through: 0.021, by: 0.01) {
                for depth in [0.01, 0.03, 0.05, 0.1, 0.3] {
                    let angle = degrees * .pi / 180, out = SIMD3(0, cos(turned), sin(turned))
                    try check(mesh, at: SIMD3(15, 0, 0) + (20 - depth) * out, cos(angle) * SIMD3(1, 0, 0) + sin(angle) * out, exact: 0, along: 0,
                              "\(degrees)° at \(turned), \(depth) deep")
                }
            }
        }
    }

    func testBallsAndConesOverlapTheirSeatsOnlyByTheirFit() throws {
        for depth in [-0.05, -0.005, 0, 0.005, 0.05] {
            let radius = 10.0
            var parts = Parts()
            parts.add(Parts.shaft(15, -15...15) + [Parts.ball(radius, rows: 14, out: -1)], corners: 30)
            parts.add([Parts.ball(radius + depth, rows: 16)], corners: 32, turned: 0.07)
            let balls = try prepared(parts)
            for (offset, normal) in [(0.0, SIMD3(1.0, 0, 0)), (4, SIMD3(1, 0, 0)), (0, SIMD3(0, 0.6, 0.8)), (-6, SIMD3(0.48, 0.6, 0.64)), (8, SIMD3(0, 0, 1))] {
                // Every plane cuts the same ring from two balls about one center.
                try check(balls, at: offset * normal, normal, exact: .pi * max(0, pow(radius + depth, 2) - radius * radius),
                          along: 2 * .pi * radius, "ball \(depth) at \(offset) across \(normal)")
            }

            let slope = 0.25, out = simd_normalize(Point(-slope, 1))
            func cone(_ depth: Double, _ side: Double) -> [Parts.Corner] { [-15.0, 15].map { ($0, 10 + slope * $0 + depth, side * out) } }
            parts = Parts()
            parts.add([cone(0, -1), Parts.disk(at: -15, 6.25...20, -1), Parts.disk(at: 15, 13.75...20, 1),
                       [(-15, 20, Point(0, 1)), (15, 20, Point(0, 1))]], corners: 34)
            parts.add([cone(depth, 1), Parts.disk(at: -15, 0...6.25 + depth, -1), Parts.disk(at: 15, 0...13.75 + depth, 1)], corners: 34, turned: 0.09)
            let cones = try prepared(parts)
            for x in [-9.0, 2, 14] {
                let seat = 10 + slope * x
                try check(cones, at: SIMD3(x, 0, 0), SIMD3(1, 0, 0), exact: .pi * max(0, pow(seat + depth, 2) - seat * seat),
                          along: 2 * .pi * seat / out.y, "cone \(depth) at \(x)")
            }
            for height in [0.0, 3] {
                let widths = (0..<3_000).map { step in
                    let seat = 10 + slope * (Double(step) / 100 - 14.995)
                    return 2 * ((pow(seat + depth, 2) - height * height).squareRoot() - (seat * seat - height * height).squareRoot())
                }
                try check(cones, at: SIMD3(0, 0, height), SIMD3(0, 0, 1), exact: max(0, widths.reduce(0, +) / 100), along: 70, "cone \(depth) along at \(height)")
            }
        }
    }

    func testPartsThatBendDifferentlyOverlapOnlyWhereOneEntersTheOther() throws {
        let pin = 5.0, hole = 5.6, roller = 40.0
        for depth in [-0.01, 0, 0.01, 0.04] {
            for turned in [0, 0.05, 0.13] {
                let inHole = .pi * pin * pin - Parts.common(pin, hole, distance: hole - pin + depth)
                let share = 1 - depth / pin
                let inFlat = depth <= 0 ? 0 : pin * pin * (acos(share) - share * (1 - share * share).squareRoot())
                var held = Parts(), beside = Parts(), flat = Parts()
                held.add(Parts.sleeve(bore: hole, 9, -5...5), corners: 30)
                held.add(Parts.shaft(pin, -8...8), corners: 28, turned: turned, center: (hole - pin + depth) * Point(cos(0.4), sin(0.4)))
                beside.add(Parts.shaft(roller, -5...5), corners: 72)
                beside.add(Parts.shaft(pin, -8...8), corners: 28, turned: turned, center: (roller + pin - depth) * Point(cos(0.4), sin(0.4)))
                flat.add(boxFrom: SIMD3(-5, -20, -10), to: SIMD3(5, 20, 0))
                flat.add(Parts.shaft(pin, -8...8), corners: 28, turned: turned, center: Point(1.3, pin - depth))
                for (parts, exact, name) in [(held, inHole, "in a hole"), (beside, Parts.common(roller, pin, distance: roller + pin - depth), "beside a roller"),
                                             (flat, inFlat, "on a flat")] {
                    // Both ends of the thin lens taper to nothing.
                    try check(prepared(parts), at: SIMD3(1, 0, 0), SIMD3(1, 0, 0), exact: exact, within: 0.15, along: depth > 0 ? 1.5 * exact / depth : 0,
                              "\(name), \(depth) deep, turned \(turned)")
                }
            }
        }
    }

    func testFlatPartsInTheirPosesOverlapByTheirDepth() throws {
        for depth in [0, 0.002, 0.01, 0.5] {
            var parts = Parts()
            parts.add(boxFrom: SIMD3(-10, -7, -3), to: SIMD3(10, 7, 3))
            parts.add(boxFrom: SIMD3(40, 0, 0), to: SIMD3(74, 10, 6))
            let mesh = try prepared(parts)
            for turn in stride(from: 0.0, to: 3, by: 0.37) {
                let pose = simd_double4x4(simd_quatd(angle: turn, axis: simd_normalize(SIMD3(0.3, 1, -0.5))))
                var onTop = simd_double4x4(simd_quatd(angle: 0.3, axis: SIMD3(0, 0, 1)))
                onTop.columns.3 = onTop * SIMD4(-44, -5, 0, 1) + SIMD4(0, 0, 3 - depth, 0)
                // The line at y 1 through both, in the coordinates of each.
                let ends = [(-10.0, 10.0), ((-4 - sin(0.3)) / cos(0.3), (30 - sin(0.3)) / cos(0.3)), ((cos(0.3) - 5) / sin(0.3), (cos(0.3) + 5) / sin(0.3))]
                let length = try XCTUnwrap(ends.map(\.1).min()) - XCTUnwrap(ends.map(\.0).max())
                for lean in [0, 0.5] {
                    let point = pose * SIMD4(0, 1, 3, 1), normal = pose * SIMD4(0, cos(lean), sin(lean), 0)
                    try check(mesh, at: SIMD3(point.x, point.y, point.z), SIMD3(normal.x, normal.y, normal.z), transforms: [0: pose, 1: pose * onTop],
                              exact: length * depth / cos(lean), along: length / cos(lean), "\(depth) deep, turned \(turn), leaning \(lean)")
                }
            }
        }
    }

    func testUnevenlyBentWallsOverlapOnlyByTheirFit() throws {
        let halves = Point(30, 18)
        for fit in [-0.02, 0, 0.02, 0.1] {
            for turned in [0, 0.02, 0.05] {
                var parts = Parts()
                parts.add(walls: [Parts.ellipse(halves + 8, corners: 60, turned: 0), Parts.ellipse(halves, corners: 60, turned: 0, out: -1)])
                parts.add(walls: [Parts.ellipse(halves + fit, corners: 64, turned: turned)])
                let plug = halves + fit
                try check(prepared(parts), at: SIMD3(1, 0, 0), SIMD3(1, 0, 0), exact: .pi * max(0, plug.x * plug.y - halves.x * halves.y),
                          along: 2 * .pi * halves.x, "\(fit), turned \(turned)")
            }
        }
    }

    func testAThinSleeveBetweenAShaftAndItsBoreOverlapsNeither() throws {
        for wall in [0.05, 0.1, 0.3] {
            var parts = Parts()
            parts.add(Parts.sleeve(bore: 150, 190, -60...60), corners: 96)
            parts.add(Parts.sleeve(bore: 150 - wall, 150, -90...90), corners: 96, turned: 0.03)
            parts.add(Parts.shaft(150 - wall, -120...120), corners: 95)
            let mesh = try prepared(parts)
            for lean in [0, 0.03, 0.3, 0.8, 1] {
                for turned in stride(from: 0.0, to: 0.07, by: 0.01) {
                    for offset in [0.0, 60, 120] {
                        let normal = SIMD3(lean, (1 - lean * lean).squareRoot() * cos(turned), (1 - lean * lean).squareRoot() * sin(turned))
                        guard lean < 1 || offset < 60 else { continue }
                        try check(mesh, at: offset * normal, normal, exact: 0, along: 0, "\(wall) across \(normal) at \(offset)")
                    }
                }
            }
        }
    }

    func testAPartThatIsInsideOutStillShowsWhereItOverlaps() throws {
        var parts = Parts()
        parts.add(Parts.sleeve(bore: 20, 30, -15...15), corners: 52)
        parts.add(Parts.shaft(20.02, -20...20).map { face in face.map { ($0.x, $0.radius, -$0.out) } }, corners: 50, turned: 0.05)
        let mesh = try prepared(parts)
        try check(mesh, at: SIMD3(2, 0, 0), SIMD3(1, 0, 0), exact: .pi * (20.02 * 20.02 - 400), along: 40 * .pi, "across")
        try check(mesh, at: .zero, SIMD3(0, 0, 1), exact: 0.04 * 30, along: 60, "along")
    }

    func testAnOutlineThatTurnsBackAroundAPlaceLeavesItOut() throws {
        // A square of 10, whose right side goes on past the corner and back.
        let corners = [Point(0, 0), Point(10, 0), Point(10, 11), Point(10.5, 10), Point(0, 10)]
        let edges = corners.indices.compactMap { index -> CADSectionSweep.Edge? in
            let from = corners[index], to = corners[(index + 1) % corners.count]
            return from.y == to.y ? nil : from.y < to.y ? .init(start: from, end: to, change: -1) : .init(start: to, end: from, change: 1)
        }
        var fill = CADSectionOutlines.Fill(), limit = CADSectionSweep.Limit(visits: 1_000, trapezoids: 100)
        let areas = try XCTUnwrap(CADSectionSweep.trapezoids(between: edges, filling: &fill, tolerance: 1e-10, limit: &limit))
        XCTAssertEqual(areas.reduce(0) { $0 + SectionTestParts.area([$1.bottomLeft, $1.bottomRight, $1.topRight, $1.topLeft]) }, 100, accuracy: 1e-9)
    }

    private func check(_ mesh: CADViewportPreparedMesh, at point: SIMD3<Double>, _ normal: SIMD3<Double>, transforms: [Int: simd_double4x4] = [:],
                       exact: Double, within share: Double = 0.05, along edge: Double, _ message: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let plane = try XCTUnwrap(CADSectionPlane(point: point, normal: normal, cameraRight: SIMD3(0.1, 1, 0.2)), file: file, line: line)
        let cap = try CADSectionCapMesh(mesh: mesh, plane: plane, transforms: transforms, hidden: [], partOwners: [:], wire: false)
        XCTAssertTrue(cap.marksOverlaps, message, file: file, line: line)
        guard exact > 1e-9 else {
            XCTAssertEqual(cap.overlapArea, 0, message, file: file, line: line)
            return
        }
        XCTAssertGreaterThan(cap.overlapArea, 0, message, file: file, line: line)
        // Deep overlaps keep the straight sides of the display. Others are
        // drawn in by at least 0.0001 mm from both parts.
        XCTAssertEqual(cap.overlapArea, exact, accuracy: share * exact + 0.0004 * edge, message, file: file, line: line)
    }

    private func prepared(_ parts: RoundTestParts) throws -> CADViewportPreparedMesh {
        try XCTUnwrap(CADViewportPreparedMesh.prepare(parts.preview()))
    }
}

private extension SIMD2<Double> {
    func map(_ change: (Double) -> Double) -> Self { Self(change(x), change(y)) }
}
