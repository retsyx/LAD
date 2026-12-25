import simd
import XCTest
@testable import LAD

/// The strips that narrow overlaps are widened along.
final class CADSectionOverlapStripsTests: XCTestCase {
    private typealias Parts = RoundTestParts
    private typealias Point = SIMD2<Double>
    private typealias Trapezoid = CADSectionSweep.Trapezoid
    private typealias Strip = CADSectionOverlapStrips.Strip

    func testARingHasStripsOfItsWidthAllAround() throws {
        for (radius, fit, corners) in [(1.0, 0.01, 24), (1, 0.01, 96), (10, 0.02, 40), (150, 0.05, 96)] {
            var parts = Parts()
            parts.add(Parts.sleeve(bore: radius, radius * 1.5, -5...5), corners: corners)
            parts.add(Parts.shaft(radius + fit / 2, -7...7), corners: corners - 5, turned: 0.01)
            // Strips are straight where both arcs are the same distance apart as their chords.
            let precision = 0.0005 + 0.1 * fit, height = radius * (1 - cos(.pi / Double(corners - 5)))
            let strips = try cut(parts).narrowStrips
            let whole = strips.filter { $0.kind == 2 }, others = strips.filter { $0.kind != 2 }
            XCTAssertEqual(whole.count, 1)
            XCTAssertEqual(whole.first?.width ?? 0, 2 * radius + fit, accuracy: 0.002)
            for strip in others {
                XCTAssertEqual(strip.width, fit / 2, accuracy: precision, "Ø\(2 * radius)")
                for end in [strip.start, strip.end] { XCTAssertEqual(simd_length(end), radius + fit / 4, accuracy: precision + height, "Ø\(2 * radius)") }
                XCTAssertEqual(strip.kind, 1, "A ring goes on at both ends of each strip.")
            }
            for degree in 0..<360 {
                let way = Point(cos(Double(degree) * .pi / 180), sin(Double(degree) * .pi / 180)), place = (radius + fit / 4) * way
                XCTAssertTrue(others.contains { $0.distance(to: place) < precision + height }, "Ø\(2 * radius) at \(degree)°")
            }
        }
    }

    func testStraightSeamsHaveStripsHoweverTheyLie() throws {
        let depth = 0.02
        for degrees in stride(from: 0.0, to: 180, by: 7.5) {
            let along = Point(cos(degrees * .pi / 180), sin(degrees * .pi / 180)), across = Point(-along.y, along.x)
            func box(_ low: Point, _ high: Point) -> Trapezoids { Trapezoids([low, Point(high.x, low.y), high, Point(low.x, high.y)].map { $0.x * along + $0.y * across }) }
            let overlap = box(Point(-5, -depth / 2), Point(5, depth / 2))
            // Across the seam there can be another strip, as wide as the seam is long.
            let strips = try CADSectionOverlapStrips.strips(of: overlap.areas, tolerance: 1e-9, limit: ample).filter { !$0.isWhole && $0.startWidth < 1 }
            XCTAssertFalse(strips.isEmpty, "\(degrees)°")
            for strip in strips { XCTAssertEqual(max(strip.startWidth, strip.endWidth), depth, accuracy: 1e-6, "\(degrees)°") }
            for step in -49...49 {
                XCTAssertTrue(strips.contains { $0.distance(to: 0.1 * Double(step) * along) < 1e-6 }, "\(degrees)° at \(step)")
            }
        }
    }

    func testStripsGoOnAcrossTheRoundingBetweenRows() throws {
        let low = row(from: 0, to: 3, left: 0, right: 0.01), high = row(from: 3 + 1e-12, to: 5, left: 0, right: 0.01), apart = row(from: 6, to: 7, left: 0, right: 0.01)
        let strips = try CADSectionOverlapStrips.strips(of: [low, high, apart], tolerance: 1e-9, limit: ample)
        XCTAssertEqual(strips.filter(\.isWhole).count, 2)
        let ends = Dictionary(uniqueKeysWithValues: strips.filter { !$0.isWhole && $0.startWidth < 1 }.map { ($0.start.y.rounded(), ($0.beyondStart, $0.beyondEnd)) })
        XCTAssertEqual(ends.count, 3)
        XCTAssertTrue(try XCTUnwrap(ends[0]) == (.nothing, .more))
        XCTAssertTrue(try XCTUnwrap(ends[3]) == (.more, .nothing))
        XCTAssertTrue(try XCTUnwrap(ends[6]) == (.nothing, .nothing))
    }

    func testOnlyOverlapsWiderThanTheirDoubtHaveStrips() throws {
        for (width, doubt, isCertain) in [(0.001, 0.0004, true), (0.001, 0.0006, false), (0.0001, 0, true), (3, 0.0006, true)] {
            var area = row(from: 0, to: 10, left: 0, right: width)
            (area.leftDoubt, area.rightDoubt) = (doubt, doubt)
            let strips = try CADSectionOverlapStrips.strips(of: [area], tolerance: 1e-9, limit: ample)
            XCTAssertEqual(!strips.isEmpty, isCertain, "\(width) wide, \(doubt) uncertain")
        }
        // What is uncertain about one does not make another so.
        var uncertain = row(from: 20, to: 30, left: 0, right: 0.001)
        uncertain.leftDoubt = 0.002
        let strips = try CADSectionOverlapStrips.strips(of: [row(from: 0, to: 10, left: 0, right: 0.001), uncertain], tolerance: 1e-9, limit: ample)
        XCTAssertFalse(strips.isEmpty)
        XCTAssertTrue(strips.allSatisfy { $0.end.y <= 10 })
    }

    /// Cuts that graze a round face leave slivers even between parts that only touch.
    func testSliversBetweenPartsThatTouchHaveNoStrips() throws {
        func torus(_ minor: Double, _ out: Double) -> [Parts.Corner] {
            (0...16).map { step in
                let way = Point(cos(.pi * Double(step) / 8), sin(.pi * Double(step) / 8))
                return (minor * way.x, 20 + minor * way.y, out * way)
            }
        }
        for (name, outer, inner, point, normal) in [
            ("shaft", Parts.sleeve(bore: 10, 16, -10...10), Parts.shaft(10, -12...12),
             SIMD3(5.739746565763205, 5.316046699081522, -9.725216883647894), SIMD3(-0.05540113009622418, 0.7527950094531634, -0.655919498510658)),
            ("ball", [Parts.ball(10, rows: 16, out: -1), Parts.ball(16, rows: 16)], [Parts.ball(10, rows: 12)],
             SIMD3(-6.490231159371356, -6.072255680147824, -5.623914604315516), SIMD3(0.49806224062641147, 0.8123941075342452, 0.3032322847353757)),
            ("torus", [torus(5, -1), torus(8, 1)], [torus(5, 1)],
             SIMD3(13.82029882298271, 12.468025524216912, -2.1912075439062626), SIMD3(-0.270426768668641, -0.9176837103222744, -0.2910772588104083))] {
            var parts = Parts()
            parts.add(outer, corners: 40)
            parts.add(inner, corners: 36, turned: 0.05)
            let cap = try cut(parts, at: point, normal)
            XCTAssertGreaterThan(cap.overlapArea, 0, "\(name): there is a sliver.")
            XCTAssertTrue(cap.strips.isEmpty, name)
        }
    }

    // MARK: Cuts

    private struct Trapezoids {
        var areas = [Trapezoid]()

        /// Divides a convex outline at the heights of its corners.
        init(_ outline: [Point]) {
            var edges = [CADSectionSweep.Edge]()
            for (start, end) in zip(outline, outline.dropFirst() + outline.prefix(1)) where start.y != end.y {
                edges.append(start.y < end.y ? .init(start: start, end: end, change: -1) : .init(start: end, end: start, change: 1))
            }
            var fill = CADSectionOutlines.Fill(), limit = CADSectionSweep.Limit(visits: 10_000, trapezoids: 1_000)
            areas = (try? CADSectionSweep.trapezoids(between: edges, filling: &fill, tolerance: 1e-9, limit: &limit)) ?? []
        }
    }

    private var ample: CADSectionSweep.Limit { .init(visits: 1_000_000, trapezoids: 10_000) }

    private func row(from low: Double, to high: Double, left: Double, right: Double) -> Trapezoid {
        Trapezoid(bottomLeft: Point(left, low), bottomRight: Point(right, low), topRight: Point(right, high), topLeft: Point(left, high))
    }

    private func cut(_ parts: RoundTestParts, at point: SIMD3<Double> = .zero, _ normal: SIMD3<Double> = SIMD3(1, 0, 0)) throws -> CADSectionCapMesh {
        let mesh = try XCTUnwrap(CADViewportPreparedMesh.prepare(parts.preview()))
        let plane = try XCTUnwrap(CADSectionPlane(point: point, normal: normal, cameraRight: SIMD3(0.1, 1, 0.2)))
        return try CADSectionCapMesh(mesh: mesh, plane: plane, transforms: [:], hidden: [], partOwners: [:], wire: false)
    }
}

/// A strip as it is handed to the graphics processor, in y and z.
private struct DrawnStrip {
    let start, end: SIMD2<Double>
    let width: Double
    let kind: Float

    func distance(to place: SIMD2<Double>) -> Double { nearest(place, start, end) }
}

private extension CADSectionOverlapStrips.Strip {
    func distance(to place: SIMD2<Double>) -> Double { nearest(place, start, end) }
}

private func nearest(_ place: SIMD2<Double>, _ start: SIMD2<Double>, _ end: SIMD2<Double>) -> Double {
    let along = end - start, share = min(1, max(0, simd_dot(place - start, along) / simd_length_squared(along)))
    return simd_distance(place, start + share * along)
}

private extension CADSectionCapMesh {
    /// Four corners tell a strip: two at its start, and two at its end.
    var narrowStrips: [DrawnStrip] {
        strips.withUnsafeBytes { bytes in
            let corners = bytes.bindMemory(to: StripCorner.self)
            return stride(from: 0, to: corners.count, by: 4).map { index in
                let (first, last) = (corners[index], corners[index + 2])
                return DrawnStrip(start: SIMD2(Double(first.place.1), Double(first.place.2)), end: SIMD2(Double(last.place.1), Double(last.place.2)),
                                  width: Double(first.widths.x), kind: first.sideAndKind.y)
            }
        }
    }
}
