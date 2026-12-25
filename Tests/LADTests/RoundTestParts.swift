import simd
@testable import LAD

/// Parts as the CAD kernel meshes them: corners on the exact surfaces, with
/// their exact normals. Round ones turn about axes along x.
struct RoundTestParts {
    typealias Point = SIMD2<Double>
    /// A corner of a round face's profile. `out` is its normal along the axis and away from it.
    typealias Corner = (x: Double, radius: Double, out: Point)
    private typealias Vertex = (place: SIMD3<Double>, normal: SIMD3<Double>)
    private var positions = [Float](), normals = [Float](), indices = [UInt32](), owners = [Int](), faces = [Int]()
    private var types = [(solid: Int, type: String)](), count = 0

    /// `turned` is the angle of a corner, and `center` the axis in y and z.
    mutating func add(_ faces: [[Corner]], corners: Int, turned: Double = 0, center: Point = .zero) {
        for face in faces {
            let isCone = face.count == 2 && face[0].x != face[1].x && face[0].radius != face[1].radius
            add(isCone ? "CONE" : "OTHER", face.map { corner in
                (0...corners).map { index in
                    let angle = turned + 2 * .pi * Double(index % corners) / Double(corners), way = SIMD3(0, cos(angle), sin(angle))
                    return (SIMD3(corner.x, center.x, center.y) + corner.radius * way, SIMD3(corner.out.x, 0, 0) + corner.out.y * way)
                }
            })
        }
        count += 1
    }

    /// Walls from x -5 to 5, with their outlines and normals in y and z.
    mutating func add(walls: [[(place: Point, normal: Point)]]) {
        for wall in walls {
            add("OTHER", [-5.0, 5].map { x in
                (wall + wall.prefix(1)).map { (SIMD3(x, $0.place.x, $0.place.y), SIMD3(0, $0.normal.x, $0.normal.y)) }
            })
        }
        count += 1
    }

    mutating func add(boxFrom low: SIMD3<Double>, to high: SIMD3<Double>) {
        for axis in 0..<3 {
            for end in [low, high] {
                var normal = SIMD3<Double>.zero
                normal[axis] = end[axis] == high[axis] ? 1 : -1
                add("PLANE", [low, high].map { row in
                    [low, high].map { column in
                        var place = end
                        place[(axis + 1) % 3] = row[(axis + 1) % 3]
                        place[(axis + 2) % 3] = column[(axis + 2) % 3]
                        return (place, normal)
                    }
                })
            }
        }
        count += 1
    }

    /// A face has its own corners, also where it meets others.
    private mutating func add(_ type: String, _ rows: [[Vertex]]) {
        let base = UInt32(positions.count / 3), width = UInt32(rows[0].count)
        for (place, normal) in rows.joined() {
            positions += [Float(place.x), Float(place.y), Float(place.z)]
            normals += [Float(normal.x), Float(normal.y), Float(normal.z)]
        }
        for row in 0..<UInt32(rows.count - 1) {
            for column in 0..<width - 1 {
                let corner = base + row * width + column
                for triangle in [[corner, corner + 1, corner + width + 1], [corner, corner + width + 1, corner + width]] {
                    let places = triangle.map { index in (0..<3).map { positions[Int(index) * 3 + $0] } }
                    guard places[0] != places[1], places[1] != places[2], places[2] != places[0] else { continue }
                    // Seen from outside, corners go around counterclockwise.
                    let (a, b, c) = (SIMD3(places[0]), SIMD3(places[1]), SIMD3(places[2])), first = Int(triangle[0]) * 3
                    let isOutward = simd_dot(simd_cross(b - a, c - a), SIMD3(normals[first..<first + 3])) >= 0
                    indices += isOutward ? triangle : [triangle[0], triangle[2], triangle[1]]
                    owners.append(count)
                    faces.append(types.count)
                }
            }
        }
        types.append((count, type))
    }

    func preview(_ name: String = "round-parts") -> PreviewMesh {
        let bounds = [-1.0, 1].flatMap { side in
            (0..<3).map { axis in side * (stride(from: axis, to: positions.count, by: 3).map { side * Double(positions[$0]) }.max() ?? 0) }
        }
        var preview = PreviewMesh(positions: positions, triangleIndices: indices, bounds: bounds, volume: 1, area: 1, solids: count,
                                  faces: 1, buildSeconds: 0, threads: 1, stepPath: name)
        preview.vertexNormals = normals
        preview.triangleSolids = owners
        preview.triangleFaces = faces
        preview.topology = CADTopology(vertices: [], edges: [], faces: types.enumerated().map { index, face in
            CADFace(id: CADFeatureID(kind: .face, solidIndex: face.solid, localIndex: index), type: face.type, area: 1, center: [0, 0, 0])
        }, parts: [])
        preview.parts = (0..<count).map { PartNode(id: "part-\($0)", name: "Part \($0)", solidIndices: [$0]) }
        return preview
    }

    // MARK: Shapes

    static func shaft(_ radius: Double, _ x: ClosedRange<Double>) -> [[Corner]] {
        [disk(at: x.lowerBound, 0...radius, -1), [(x.lowerBound, radius, Point(0, 1)), (x.upperBound, radius, Point(0, 1))],
         disk(at: x.upperBound, 0...radius, 1)]
    }

    static func sleeve(bore: Double, _ radius: Double, _ x: ClosedRange<Double>) -> [[Corner]] {
        [disk(at: x.lowerBound, bore...radius, -1), [(x.lowerBound, radius, Point(0, 1)), (x.upperBound, radius, Point(0, 1))],
         disk(at: x.upperBound, bore...radius, 1), [(x.lowerBound, bore, Point(0, -1)), (x.upperBound, bore, Point(0, -1))]]
    }

    /// A ball about x 0, or with `out` -1 the hollow for one.
    static func ball(_ radius: Double, rows: Int, out: Double = 1) -> [Corner] {
        (0...rows).map { row in
            let way = Point(-cos(.pi * Double(row) / Double(rows)), row % rows == 0 ? 0 : sin(.pi * Double(row) / Double(rows)))
            return (radius * way.x, radius * way.y, out * way)
        }
    }

    static func disk(at x: Double, _ radii: ClosedRange<Double>, _ side: Double) -> [Corner] {
        [(x, radii.lowerBound, Point(side, 0)), (x, radii.upperBound, Point(side, 0))]
    }

    static func ellipse(_ halves: Point, corners: Int, turned: Double, out: Double = 1) -> [(place: Point, normal: Point)] {
        (0..<corners).map { index in
            let angle = turned + 2 * .pi * Double(index) / Double(corners), way = Point(cos(angle), sin(angle))
            return (halves * way, out * simd_normalize(way / halves))
        }
    }

    /// The common area of two circles whose centers are `distance` apart.
    static func common(_ first: Double, _ second: Double, distance: Double) -> Double {
        if distance <= abs(first - second) { return .pi * pow(min(first, second), 2) }
        if distance >= first + second { return 0 }
        /// The part of a circle beyond the line through both crossings.
        func segment(_ radius: Double, _ other: Double) -> Double {
            let share = (distance * distance + radius * radius - other * other) / (2 * distance * radius)
            return radius * radius * (acos(share) - share * (1 - share * share).squareRoot())
        }
        return segment(first, second) + segment(second, first)
    }
}
