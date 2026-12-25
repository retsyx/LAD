import XCTest
@testable import LAD

/// A design and its 3D printing version index the same parts' features
/// independently. Correspondence follows exact geometry, never indices.
final class CADFeatureCorrespondenceTests: XCTestCase {
    private let plate = CADPart(solidIndex: 0, area: 1_800, volume: 4_700, bounds: [-20, -10, -3, 20, 10, 3], centroid: [0, 0, 0])

    func testUnchangedFeaturesFollowTheirGeometryAndChangedOnesTheirReplacement() {
        // A counterbore floor that a sacrificial bridge closes, over a shorter bore.
        let design = CADTopology(
            vertices: [vertex(0, [3, 0, 0]), vertex(1, [1.6, 0, 0]), vertex(2, [1.6, 0, -3])],
            edges: [circle(0, z: 0, radius: 3), circle(1, z: 0, radius: 1.6), circle(2, z: -3, radius: 1.6),
                    line(3, from: [-20, -10, 3], to: [20, -10, 3])],
            faces: [plane(0, z: 3, area: 771.73, normal: 1), plane(1, z: 0, area: 20.23, normal: 1),
                    cylinder(2, z: -1.5, area: 30.16), plane(3, z: -3, area: 791.96, normal: -1)],
            parts: [plate])
        let printing = CADTopology(
            vertices: [vertex(0, [1.6, 0, -3]), vertex(1, [3, 0, 0]), vertex(2, [1.6, 0, -0.2])],
            edges: [line(0, from: [20, -10, 3], to: [-20, -10, 3]), circle(1, z: 0, radius: 3),
                    circle(2, z: -0.2, radius: 1.6), circle(3, z: -3, radius: 1.6)],
            faces: [plane(0, z: -3, area: 791.96, normal: -1), plane(1, z: 3, area: 771.73, normal: 1),
                    plane(2, z: 0, area: 28.27, normal: 1), cylinder(3, z: -1.6, area: 28.15),
                    plane(4, z: -0.2, area: 8.04, normal: -1)],
            parts: [plate])

        let selected = [id(.face, 1), id(.face, 0), id(.face, 2), id(.face, 3), id(.edge, 3), id(.edge, 0),
                        id(.edge, 1), id(.vertex, 0), id(.vertex, 1)]
        let mapped = CADFeatureCorrespondence.features(selected, from: design, to: printing)
        XCTAssertEqual(mapped, [id(.face, 2), id(.face, 1), id(.face, 3), id(.face, 0), id(.edge, 0), id(.edge, 1),
                                id(.edge, 2), id(.vertex, 1), id(.vertex, 2)],
                       "Selection order is kept; the closed floor, shorter bore and moved bore circle replace their originals")
        XCTAssertEqual(CADFeatureCorrespondence.features(mapped, from: printing, to: design), selected)
        XCTAssertEqual(CADFeatureCorrespondence.features([id(.face, 4)], from: printing, to: design), [],
                       "The bridge underside has no counterpart in the design")
        XCTAssertEqual(CADFeatureCorrespondence.features([id(.face, 1), id(.face, 7), id(.face, 1)], from: design, to: printing),
                       [id(.face, 2)])
    }

    func testChangedFeaturesWithoutOneUniqueNearbyReplacementHaveNoCounterpart() {
        let design = CADTopology(vertices: [], edges: [],
            faces: [plane(0, z: 0, area: 4, normal: 1), plane(1, z: 0, area: 4, normal: 1, x: 0.5),
                    plane(2, z: 1, area: 4, normal: 1, x: 8), plane(3, z: 2, area: 4, normal: 1, x: -8)],
            parts: [plate])
        let printing = CADTopology(vertices: [], edges: [],
            faces: [plane(0, z: 0, area: 4.1, normal: 1, x: 0.6),
                    plane(1, z: 1, area: 2, normal: 1, x: 7), plane(2, z: 1, area: 2, normal: 1, x: 9),
                    plane(3, z: 2, area: 4, normal: -1, x: -8), plane(4, z: 2, area: 4, normal: 1, x: 12)],
            parts: [plate])

        XCTAssertEqual(CADFeatureCorrespondence.features([id(.face, 1)], from: design, to: printing), [id(.face, 0)])
        XCTAssertEqual(CADFeatureCorrespondence.features([id(.face, 0)], from: design, to: printing), [],
                       "Another changed face is nearer to the only replacement")
        XCTAssertEqual(CADFeatureCorrespondence.features([id(.face, 2)], from: design, to: printing), [],
                       "A face split into two equal halves is ambiguous")
        XCTAssertEqual(CADFeatureCorrespondence.features([id(.face, 3)], from: design, to: printing), [],
                       "A face facing the other way is not the same face, and a distant face is not nearby")
    }

    /// The halves of a split circle and the arcs of an ellipse share their
    /// center, radii, length and ends, and two splines can share all but
    /// their way between them.
    func testCurvesBetweenTheSameEndsKeepTheirOwnSide() {
        for type in ["CIRCLE", "ELLIPSE", "BSPLINE"] {
            // The printing version lists the sides in the other order, the
            // second one drawn from its other end, after a new edge.
            let design = topology(edges: [half(0, type, side: 1), half(1, type, side: -1)])
            let printing = topology(edges: [line(0, from: [-20, -10, 3], to: [20, -10, 3]), half(1, type, side: -1, reversed: true),
                                            half(2, type, side: 1)])
            let upper = id(.edge, 0), lower = id(.edge, 1), printedUpper = id(.edge, 2), printedLower = id(.edge, 1)
            func map(_ features: [CADFeatureID], back: Bool = false) -> [CADFeatureID] {
                CADFeatureCorrespondence.features(features, from: back ? printing : design, to: back ? design : printing)
            }
            XCTAssertEqual(map([upper]), [printedUpper], type)
            XCTAssertEqual(map([lower]), [printedLower], type)
            XCTAssertEqual(map([lower, upper]), [printedLower, printedUpper], type)
            XCTAssertEqual(map([printedUpper], back: true), [upper], type)
            XCTAssertEqual(map([printedLower, printedUpper], back: true), [lower, upper], type)

            // A side that the printing version removes takes its selection
            // with it, whether or not the design had the other one.
            let remaining = topology(edges: [half(0, type, side: -1)])
            XCTAssertEqual(CADFeatureCorrespondence.features([upper], from: design, to: remaining), [], type)
            XCTAssertEqual(CADFeatureCorrespondence.features([upper, lower], from: design, to: remaining), [id(.edge, 0)], type)
            XCTAssertEqual(CADFeatureCorrespondence.features([upper], from: topology(edges: [half(0, type, side: 1)]), to: remaining), [], type)
        }
    }

    func testFeaturesThatNothingTellsApartAreNotGuessed() {
        // The sides of a prism twisted by a whole turn share their area and
        // centroid, and splines can cross in their shared middle.
        func side(_ index: Int) -> CADFace {
            CADFace(id: id(.face, index), type: "BSPLINE", area: 400, center: [0, 0, 0], perimeter: 120)
        }
        func crossing(_ index: Int) -> CADEdge {
            CADEdge(id: id(.edge, index), type: "BSPLINE", length: 9, polyline: [], startPoint: [-4, 0, 0], endPoint: [4, 0, 0],
                    middle: [0, 0, 0], closed: false)
        }
        let design = topology(edges: (0..<2).map(crossing), faces: [plane(0, z: 3, area: 100, normal: 1)] + (1..<5).map(side))
        let printing = topology(edges: (0..<2).map(crossing), faces: (0..<4).map(side) + [plane(4, z: 3, area: 100, normal: 1),
                                                                                       CADFace(id: id(.face, 5), type: "BSPLINE", area: 90, center: [1, 0, 0])])
        for feature in [id(.face, 1), id(.face, 4), id(.edge, 0), id(.edge, 1)] {
            XCTAssertEqual(CADFeatureCorrespondence.features([feature], from: design, to: printing), [])
        }
        XCTAssertEqual(CADFeatureCorrespondence.features([id(.face, 1), id(.face, 0), id(.face, 3)], from: design, to: printing), [id(.face, 4)])
        // All of them are still all of them.
        let sides = (1..<5).map { id(.face, $0) }, crossings = [id(.edge, 1), id(.edge, 0)]
        XCTAssertEqual(CADFeatureCorrespondence.features(sides, from: design, to: printing), (0..<4).map { id(.face, $0) })
        XCTAssertEqual(CADFeatureCorrespondence.features(crossings, from: design, to: printing), crossings)
        // Unless one is missing: then nothing says which.
        let fewer = topology(faces: (0..<3).map(side))
        XCTAssertEqual(CADFeatureCorrespondence.features(sides, from: design, to: fewer), [])
    }

    /// Where a part touches itself, several vertices or edges share one place,
    /// and any of them marks and measures the same.
    func testFeaturesInOnePlaceStaySelected() {
        let corner = [-20.0, -10, 3], other = [20.0, -10, 3]
        let design = topology(vertices: [vertex(0, corner), vertex(1, other), vertex(2, corner)],
                              edges: [line(0, from: corner, to: other), line(1, from: other, to: corner)])
        let printing = topology(vertices: [vertex(0, other), vertex(1, corner), vertex(2, corner)],
                                edges: [circle(0, z: 0, radius: 3), line(1, from: corner, to: other), line(2, from: corner, to: other)])
        func map(_ features: [CADFeatureID]) -> [CADFeatureID] { CADFeatureCorrespondence.features(features, from: design, to: printing) }
        XCTAssertEqual(map([id(.vertex, 0)]), [id(.vertex, 1)])
        XCTAssertEqual(map([id(.vertex, 2)]), [id(.vertex, 2)])
        XCTAssertEqual(map([id(.vertex, 2), id(.vertex, 0), id(.edge, 0), id(.edge, 1)]),
                       [id(.vertex, 2), id(.vertex, 1), id(.edge, 1), id(.edge, 2)])
        // A spline as long as its ends are apart is straight.
        var spline = line(0, from: corner, to: other)
        spline.type = "BSPLINE"; spline.direction = nil; spline.middle = [0, -10, 3]
        var twin = spline
        twin.id = id(.edge, 1)
        let splines = topology(edges: [spline, twin])
        XCTAssertEqual(CADFeatureCorrespondence.features([id(.edge, 1)], from: splines, to: splines), [id(.edge, 1)])
        let single = topology(vertices: [vertex(0, corner)])
        XCTAssertEqual(CADFeatureCorrespondence.features([id(.vertex, 2)], from: design, to: single), [id(.vertex, 0)])
    }

    private func topology(vertices: [CADVertex] = [], edges: [CADEdge] = [], faces: [CADFace] = []) -> CADTopology {
        CADTopology(vertices: vertices, edges: edges, faces: faces, parts: [plate])
    }

    /// One of two curves from (-4, 0, 0) to (4, 0, 0), above or below them.
    private func half(_ index: Int, _ type: String, side: Double, reversed: Bool = false) -> CADEdge {
        let ends = [[-4.0, 0, 0], [4.0, 0, 0]]
        var edge = CADEdge(id: id(.edge, index), type: type, length: 4 * .pi, polyline: [],
                           startPoint: ends[reversed ? 1 : 0], endPoint: ends[reversed ? 0 : 1], middle: [0, 4 * side, 0], closed: false)
        if type != "BSPLINE" { edge.center = [0, 0, 0]; edge.axis = [0, 0, reversed ? -1 : 1] }
        if type == "CIRCLE" { edge.radius = 4; edge.sweepDegrees = 180 }
        if type == "ELLIPSE" { edge.majorRadius = 4; edge.minorRadius = 4 }
        return edge
    }

    private func id(_ kind: CADFeatureKind, _ index: Int) -> CADFeatureID {
        CADFeatureID(kind: kind, solidIndex: 0, localIndex: index)
    }

    private func vertex(_ index: Int, _ position: [Double]) -> CADVertex {
        CADVertex(id: id(.vertex, index), position: position)
    }

    private func circle(_ index: Int, z: Double, radius: Double) -> CADEdge {
        CADEdge(id: id(.edge, index), type: "CIRCLE", length: 2 * .pi * radius, polyline: [], radius: radius,
                diameter: 2 * radius, center: [0, 0, z], axis: [0, 0, 1], startPoint: [radius, 0, z], endPoint: [radius, 0, z],
                sweepDegrees: 360, closed: true)
    }

    private func line(_ index: Int, from start: [Double], to end: [Double]) -> CADEdge {
        CADEdge(id: id(.edge, index), type: "LINE", length: 40, polyline: [start, end], direction: [1, 0, 0],
                startPoint: start, endPoint: end, closed: false)
    }

    private func plane(_ index: Int, z: Double, area: Double, normal: Double, x: Double = 0) -> CADFace {
        CADFace(id: id(.face, index), type: "PLANE", area: area, center: [x, 0, z], normal: [0, 0, normal])
    }

    private func cylinder(_ index: Int, z: Double, area: Double) -> CADFace {
        CADFace(id: id(.face, index), type: "CYLINDER", area: area, center: [0, 0, z], axis: [0, 0, -1], radius: 1.6, diameter: 3.2)
    }
}
