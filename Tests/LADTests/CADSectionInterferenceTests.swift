import simd
import XCTest
@testable import LAD

final class CADSectionInterferenceTests: XCTestCase {
    private typealias Point = SIMD2<Double>
    private typealias Parts = SectionTestParts

    func testSlopingBoundariesSplitTheOverlapAtTheirCrossings() throws {
        let first = material(owner: 0, bottom: SIMD2(0, 2), top: SIMD2(3, 5), height: 3)
        let second = material(owner: 1, bottom: SIMD2(3, 5), top: SIMD2(0, 2), height: 3)
        let overlaps = try XCTUnwrap(CADSectionInterference.overlaps(in: [first, second], tolerance: 1e-10, limit: ample))

        // The crossing strips overlap in a diamond of area 2.
        XCTAssertEqual(area(overlaps), 2, accuracy: 1e-10)
    }

    func testOverlapOfThreeOwnersIsCoveredOnce() throws {
        let strips = (0..<3).map { owner in
            let interval = SIMD2(Double(owner), Double(owner + 4))
            return material(owner: owner, bottom: interval, top: interval, height: 2)
        }
        let overlaps = try XCTUnwrap(CADSectionInterference.overlaps(in: strips, tolerance: 1e-10, limit: ample))

        XCTAssertEqual(area(overlaps), 8, accuracy: 1e-10)
    }

    func testAnUnfinishedSearchIsNotAnEmptyOne() throws {
        let strips = (0..<3).map { owner in
            material(owner: owner, bottom: SIMD2(Double(owner), Double(owner) + 0.5), top: SIMD2(Double(owner), Double(owner) + 0.5), height: 2)
        }
        XCTAssertEqual(try CADSectionInterference.overlaps(in: strips, tolerance: 1e-10, limit: ample)?.count, 0)
        XCTAssertNil(try CADSectionInterference.overlaps(in: strips, tolerance: 1e-10, limit: .init(visits: 2, trapezoids: 100)))
        let crossing = strips.map { CADSectionInterference.Material(owner: $0.owner, area: strips[0].area) }
        XCTAssertNotNil(try CADSectionInterference.overlaps(in: crossing, tolerance: 1e-10, limit: .init(visits: 100, trapezoids: 1)))
        XCTAssertNil(try CADSectionInterference.overlaps(in: crossing, tolerance: 1e-10, limit: .init(visits: 100, trapezoids: 0)))
    }

    func testRoundAndStraightPartsOverlapInTheirExactCommonArea() throws {
        let round = Parts.circle(Point(0, 0), 10, corners: 90, turned: 0.2)
        for (name, other) in [("circle", Parts.circle(Point(11, 4), 7, corners: 71)), ("enclosed circle", Parts.circle(Point(1, 2), 3)),
                              ("rectangle", Parts.rectangle(Point(-4, 3), Point(20, 9))), ("corner", Parts.rectangle(Point(6, 6), Point(9, 9)))] {
            var parts = Parts()
            parts.add(round)
            parts.add(other)
            let cap = try cut(parts)
            XCTAssertTrue(cap.marksOverlaps)
            XCTAssertEqual(cap.materialArea, Parts.area(round) + Parts.area(other), accuracy: 1e-3, name)
            XCTAssertEqual(cap.overlapArea, Parts.area(Parts.common(round, other)), accuracy: 1e-4, name)
        }

        // Fine outlines approach the lens of two true circles.
        var parts = Parts()
        parts.add(Parts.circle(Point(0, 0), 10, corners: 720))
        parts.add(Parts.circle(Point(12, 0), 10, corners: 720))
        let lens = 2 * 100 * acos(0.6) - 6 * sqrt(400 - 144)
        XCTAssertEqual(try cut(parts).overlapArea, lens, accuracy: 0.01)
    }

    func testThreePartsOverlappingInOnePlaceAreCoveredOnce() throws {
        let outlines = [Parts.circle(Point(0, 0), 10), Parts.circle(Point(8, 0), 9, turned: 0.1), Parts.rectangle(Point(-3, 2), Point(9, 20))]
        var parts = Parts()
        for outline in outlines { parts.add(outline) }
        let pairs = [(0, 1), (0, 2), (1, 2)].reduce(0) { $0 + Parts.area(Parts.common(outlines[$1.0], outlines[$1.1])) }
        let all = Parts.area(Parts.common(Parts.common(outlines[0], outlines[1]), outlines[2]))
        XCTAssertGreaterThan(all, 10)
        XCTAssertEqual(try cut(parts).overlapArea, pairs - 2 * all, accuracy: 1e-4)
    }

    func testAHoleInsideAnOverlapStaysOpen() throws {
        let plate = Parts.rectangle(Point(0, 0), Point(30, 20)), hole = Parts.circle(Point(12, 10), 4)
        let bar = Parts.rectangle(Point(5, 7), Point(40, 16))
        var parts = Parts()
        parts.add([plate, hole])
        parts.add(bar)
        let expected = Parts.area(Parts.common(plate, bar)) - Parts.area(Parts.common(hole, bar))
        XCTAssertEqual(try cut(parts).overlapArea, expected, accuracy: 1e-4)
    }

    func testPartsThatOnlyTouchDoNotOverlap() throws {
        let slanted = [Point(0, 0), Point(10, 3), Point(7, 13), Point(-3, 10)]
        let hole = Parts.circle(Point(50, 0), 6, corners: 40, turned: 0.3)
        var parts = Parts()
        parts.add(slanted)
        // One shares a whole side, one part of a side, one a corner.
        parts.add(slanted.map { $0 + Point(10, 3) })
        parts.add([Point(-3, 10), Point(2, 11.5), Point(0, 20)])
        parts.add([Point(0, 0), Point(-5, -1), Point(-5, -8)])
        // A pin fills its hole.
        parts.add([Parts.rectangle(Point(40, -10), Point(60, 10)), hole])
        parts.add(hole)
        let cap = try cut(parts)
        XCTAssertTrue(cap.marksOverlaps)
        XCTAssertEqual(cap.overlapArea, 0, accuracy: 1e-9)
    }

    func testPartsThatShareTheirOutlinesOverlapWhole() throws {
        let outline = Parts.circle(Point(3, -2), 8, corners: 50, turned: 0.7), half = Parts.rectangle(Point(-10, -2), Point(20, 10))
        var parts = Parts()
        parts.add(outline)
        parts.add(outline)
        XCTAssertEqual(try cut(parts).overlapArea, Parts.area(outline), accuracy: 1e-4)
        // The lower side of the third lies on corners of the others.
        parts.add(half)
        XCTAssertEqual(try cut(parts).overlapArea, Parts.area(outline), accuracy: 1e-4)
    }

    func testManyPartsKeepTheirCutsAndOverlaps() throws {
        let enclosure = Parts.enclosure(200)
        let filled = try cut(enclosure.parts)
        XCTAssertTrue(filled.marksOverlaps)
        XCTAssertEqual(filled.overlapArea, enclosure.overlapArea, accuracy: 1e-3)

        let plate = Parts.plate(holes: 300), bar = 21 * 4.5
        let perforated = try cut(plate.parts)
        XCTAssertTrue(perforated.marksOverlaps)
        XCTAssertEqual(perforated.materialArea, plate.plateArea + bar, accuracy: 1e-1)
        XCTAssertEqual(perforated.overlapArea, plate.overlapArea, accuracy: 1e-3)
        // Every side of a hole is two segments, and each corner ends one area.
        XCTAssertLessThan(perforated.materialIndices.count / 4 / 6, 300 * 48 * 2 + 1_000)
    }

    func testTheCameraDoesNotChangeWhatACutShows() throws {
        let parts = Parts.enclosure(40).parts
        let mesh = try prepared(parts)
        let expected = try cut(parts)
        for right in [SIMD3(0.2, 1, 0.3), SIMD3(0, -1, 1), SIMD3(0.5, 0.1, -1)] {
            for normal in [SIMD3(1.0, 0, 0), SIMD3(-1.0, 0, 0)] {
                let plane = try XCTUnwrap(CADSectionPlane(point: SIMD3(0, right.y * 30, 7), normal: normal, cameraRight: right))
                let cap = try CADSectionCapMesh(mesh: mesh, plane: plane, transforms: [:], hidden: [], partOwners: [:], wire: false)
                XCTAssertEqual(cap.materialIndices.count, expected.materialIndices.count)
                XCTAssertEqual(cap.overlapIndices.count, expected.overlapIndices.count)
                XCTAssertEqual(cap.overlapArea, expected.overlapArea, accuracy: 1e-6)
            }
        }
    }

    func testACutTooDetailedToDivideSaysItsOverlapsAreUnknown() throws {
        let gratings = Parts.gratings()
        for wire in [false, true] {
            let cap = try cut(gratings, wire: wire)
            XCTAssertFalse(cap.marksOverlaps)
            XCTAssertTrue(cap.overlapIndices.isEmpty)
            XCTAssertFalse(cap.materialIndices.isEmpty, "The cut itself still shows.")
            // Each grating alone is clear.
            let alone = try cut(gratings, wire: wire, hidden: [1])
            XCTAssertTrue(alone.marksOverlaps)
            XCTAssertEqual(alone.materialIndices.count * 2, cap.materialIndices.count)
        }
    }

    func testAPartTooDetailedToDivideLeavesTheOthersTheirCuts() throws {
        let bars = 300, outline = Parts.rectangle(Point(-40, 0), Point(-10, 20))
        for tooDetailedFirst in [true, false] {
            var parts = Parts()
            let gratings = Parts.gratingOutlines(bars: bars).flatMap { $0 }
            for part in tooDetailedFirst ? [gratings, [outline]] : [[outline], gratings] { parts.add(part) }
            let cap = try cut(parts)
            XCTAssertFalse(cap.marksOverlaps)
            XCTAssertEqual(cap.materialArea, Parts.area(outline), accuracy: 1e-3)
        }
    }

    private var ample: CADSectionSweep.Limit { .init(visits: 1_000_000, trapezoids: 1_000) }

    private func prepared(_ parts: SectionTestParts) throws -> CADViewportPreparedMesh {
        try XCTUnwrap(CADViewportPreparedMesh.prepare(parts.preview()))
    }

    private func cut(_ parts: SectionTestParts, wire: Bool = false, hidden: Set<Int> = []) throws -> CADSectionCapMesh {
        let mesh = try prepared(parts)
        let plane = try XCTUnwrap(CADSectionPlane(bounds: mesh.mesh.bounds, toward: SIMD3(1, 0, 0)))
        return try CADSectionCapMesh(mesh: mesh, plane: plane, transforms: [:], hidden: hidden, partOwners: [:], wire: wire)
    }

    private func material(owner: Int, bottom: SIMD2<Double>, top: SIMD2<Double>, height: Double) -> CADSectionInterference.Material {
        .init(owner: owner, area: .init(bottomLeft: SIMD2(bottom.x, 0), bottomRight: SIMD2(bottom.y, 0),
                                        topRight: SIMD2(top.y, height), topLeft: SIMD2(top.x, height)))
    }

    private func area(_ trapezoids: [CADSectionSweep.Trapezoid]) -> Double {
        trapezoids.reduce(0) { $0 + SectionTestParts.area([$1.bottomLeft, $1.bottomRight, $1.topRight, $1.topLeft]) }
    }
}

private extension CADSectionCapMesh {
    var materialArea: Double { area(materialIndices) }
    var overlapArea: Double { area(overlapIndices) }

    /// The sum of the triangles, which counts a place covered twice twice.
    private func area(_ indices: Data) -> Double {
        vertices.withUnsafeBytes { vertices in
            indices.withUnsafeBytes { indices in
                let points = vertices.bindMemory(to: SIMD3<Float>.self), corners = indices.bindMemory(to: UInt32.self)
                return stride(from: 0, to: corners.count, by: 3).reduce(0) { total, index in
                    let (a, b, c) = (SIMD3<Double>(points[Int(corners[index])]), SIMD3<Double>(points[Int(corners[index + 1])]),
                                     SIMD3<Double>(points[Int(corners[index + 2])]))
                    return total + simd_length(simd_cross(b - a, c - a)) / 2
                }
            }
        }
    }
}
