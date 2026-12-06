import Foundation
import simd

/// lad_inspect's filters: which parts, vertices, edges or faces a page
/// lists. Geometry tests use each solid's displayed placement, so a posed
/// assembly is filtered where the agent sees it.
struct CADAgentInspectFilter {
    /// Solids of the named parts and folders.
    var solids: Set<Int>?
    /// Upper-cased surface or curve types, such as PLANE or CIRCLE.
    var types: Set<String>?
    var near: (point: SIMD3<Double>, distance: Double)?
    /// A unit direction and the largest angle from it, in radians.
    var direction: (vector: SIMD3<Double>, tolerance: Double)?
    var radius: ClosedRange<Double>?
    var area: ClosedRange<Double>?
    var length: ClosedRange<Double>?

    static let argumentNames: Set<String> = ["partIDs", "types", "near", "direction", "radius", "area", "length"]

    var isEmpty: Bool {
        solids == nil && types == nil && near == nil && direction == nil && radius == nil && area == nil && length == nil
    }

    /// Validates the filters `kind` supports. Part IDs resolve against `parts`.
    init(_ values: [String: Any], kind: String, parts: [PartNode]) throws {
        func fail(_ message: String) -> LADError { .message(message) }
        func number(_ raw: Any?) -> Double? {
            guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite else { return nil }
            return value.doubleValue
        }
        func vector(_ raw: Any?) -> SIMD3<Double>? {
            guard let list = raw as? [Any], list.count == 3 else { return nil }
            let values = list.compactMap(number)
            guard values.count == 3, values.allSatisfy({ abs($0) <= 1_000_000 }) else { return nil }
            return SIMD3(values[0], values[1], values[2])
        }
        func range(_ key: String) throws -> ClosedRange<Double>? {
            guard let raw = values[key] else { return nil }
            guard let bounds = raw as? [String: Any], !bounds.isEmpty, Set(bounds.keys).isSubset(of: ["min", "max"]) else {
                throw fail("\(key) is {min, max} with at least one bound.")
            }
            let minimum = bounds["min"].map(number) ?? 0, maximum = bounds["max"].map(number) ?? .infinity
            guard let minimum, let maximum, minimum <= maximum else {
                throw fail("\(key) bounds must be finite numbers with min at most max.")
            }
            return minimum...maximum
        }
        let applies: [String: Set<String>] = [
            "types": ["edges", "faces"], "direction": ["edges", "faces"], "radius": ["edges", "faces"],
            "area": ["faces", "parts"], "length": ["edges"], "near": ["parts", "vertices", "edges", "faces"],
            "partIDs": ["parts", "vertices", "edges", "faces"]
        ]
        for (key, kinds) in applies where values[key] != nil && !kinds.contains(kind) {
            throw fail("lad_inspect \(key) filters \(kinds.sorted().joined(separator: " and ")), not \(kind).")
        }
        if let raw = values["partIDs"] {
            guard let ids = raw as? [String], (1...256).contains(ids.count), ids.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 1_024 }) else {
                throw fail("partIDs lists 1 to 256 stable part or folder IDs.")
            }
            let nodes = Dictionary(parts.flatMap(\.flattened).map { ($0.id, $0) }) { first, _ in first }
            var solids = Set<Int>()
            for id in ids {
                guard let node = nodes[id] else { throw fail("‘\(id)’ is not a part or folder of this artifact.") }
                solids.formUnion(node.allSolidIndices)
            }
            self.solids = solids
        }
        if let raw = values["types"] {
            guard let names = raw as? [String], (1...32).contains(names.count),
                  names.allSatisfy({ !$0.isEmpty && $0.count <= 64 }) else {
                throw fail("types lists 1 to 32 surface or curve types, such as PLANE, CYLINDER, LINE or CIRCLE.")
            }
            types = Set(names.map { $0.uppercased() })
        }
        if let raw = values["near"] {
            guard let near = raw as? [String: Any], Set(near.keys) == ["point", "distance"], let point = vector(near["point"]),
                  let distance = number(near["distance"]), distance >= 0 else {
                throw fail("near is {point: [x, y, z], distance} in millimetres.")
            }
            self.near = (point, distance)
        }
        if let raw = values["direction"] {
            guard let direction = raw as? [String: Any], Set(direction.keys).isSubset(of: ["vector", "toleranceDegrees"]),
                  let vector = vector(direction["vector"]), simd_length(vector) > 1e-12 else {
                throw fail("direction is {vector: [x, y, z], toleranceDegrees} with a nonzero vector.")
            }
            let degrees = direction["toleranceDegrees"].map(number) ?? 1
            guard let degrees, (0...90).contains(degrees) else {
                throw fail("direction toleranceDegrees is between 0 and 90.")
            }
            self.direction = (simd_normalize(vector), degrees * .pi / 180)
        }
        radius = try range("radius")
        area = try range("area")
        length = try range("length")
    }

    // MARK: Matching

    /// Rigid placements by solid, row-major as `AssemblyPose` keeps them.
    typealias Placements = [Int: [Double]]

    func matches(_ part: CADPart, placements: Placements) -> (matches: Bool, distance: Double?) {
        guard solids?.contains(part.solidIndex) ?? true, area.map({ $0.contains(part.area) }) ?? true else { return (false, nil) }
        guard let near else { return (true, nil) }
        guard part.bounds.count == 6 else { return (false, nil) }
        let point = Self.local(near.point, solid: part.solidIndex, placements: placements)
        let lower = SIMD3(part.bounds[0], part.bounds[1], part.bounds[2]), upper = SIMD3(part.bounds[3], part.bounds[4], part.bounds[5])
        let distance = simd_length(simd_max(simd_max(lower - point, point - upper), .zero))
        return (distance <= near.distance, distance)
    }

    func matches(_ vertex: CADVertex, placements: Placements) -> (matches: Bool, distance: Double?) {
        guard solids?.contains(vertex.id.solidIndex) ?? true else { return (false, nil) }
        guard let near else { return (true, nil) }
        guard let position = Self.point(vertex.position) else { return (false, nil) }
        let distance = simd_distance(position, Self.local(near.point, solid: vertex.id.solidIndex, placements: placements))
        return (distance <= near.distance, distance)
    }

    func matches(_ edge: CADEdge, placements: Placements) -> (matches: Bool, distance: Double?) {
        guard solids?.contains(edge.id.solidIndex) ?? true, types?.contains(edge.type.uppercased()) ?? true,
              length.map({ $0.contains(edge.length) }) ?? true,
              radius.map({ range in edge.radius.map(range.contains) ?? false }) ?? true else { return (false, nil) }
        if let direction {
            let local = Self.localDirection(direction.vector, solid: edge.id.solidIndex, placements: placements)
            guard let line = (edge.direction ?? edge.axis).flatMap(Self.point),
                  Self.angle(line, local, oriented: false) <= direction.tolerance else { return (false, nil) }
        }
        guard let near else { return (true, nil) }
        let point = Self.local(near.point, solid: edge.id.solidIndex, placements: placements)
        var points = edge.polyline.compactMap(Self.point)
        if points.isEmpty { points = [edge.startPoint, edge.endPoint, edge.center].compactMap { $0.flatMap(Self.point) } }
        guard !points.isEmpty else { return (false, nil) }
        var distance = simd_distance(point, points[0])
        for (start, end) in zip(points, points.dropFirst()) { distance = min(distance, Self.distance(point, segment: start, end)) }
        return (distance <= near.distance, distance)
    }

    /// `triangles` are the face's display triangle corners in built
    /// coordinates, three per triangle.
    func matches(_ face: CADFace, triangles: [SIMD3<Double>]?, placements: Placements) -> (matches: Bool, distance: Double?) {
        guard solids?.contains(face.id.solidIndex) ?? true, types?.contains(face.type.uppercased()) ?? true,
              area.map({ $0.contains(face.area) }) ?? true,
              radius.map({ range in face.radius.map(range.contains) ?? false }) ?? true else { return (false, nil) }
        if let direction {
            let local = Self.localDirection(direction.vector, solid: face.id.solidIndex, placements: placements)
            if let normal = face.normal.flatMap(Self.point) {
                guard Self.angle(normal, local, oriented: true) <= direction.tolerance else { return (false, nil) }
            } else {
                guard let axis = face.axis.flatMap(Self.point), Self.angle(axis, local, oriented: false) <= direction.tolerance else {
                    return (false, nil)
                }
            }
        }
        guard let near else { return (true, nil) }
        let point = Self.local(near.point, solid: face.id.solidIndex, placements: placements)
        let distance: Double
        if let triangles, !triangles.isEmpty {
            distance = stride(from: 0, to: triangles.count - 2, by: 3).reduce(Double.infinity) { nearest, index in
                min(nearest, Self.distance(point, triangle: triangles[index], triangles[index + 1], triangles[index + 2]))
            }
        } else if let center = Self.point(face.center) {
            distance = simd_distance(point, center)
        } else { return (false, nil) }
        return (distance <= near.distance, distance)
    }

    /// Each topology face's display triangle corners, three per triangle, in
    /// built coordinates; nil without face ownership.
    static func faceTriangles(_ preview: PreviewMesh, faceCount: Int) -> [[SIMD3<Double>]]? {
        guard let owners = preview.triangleFaces, owners.count * 3 == preview.triangleIndices.count else { return nil }
        var result = Array(repeating: [SIMD3<Double>](), count: faceCount)
        let positions = preview.positions
        func corner(_ index: UInt32) -> SIMD3<Double>? {
            let base = Int(index) * 3
            guard base + 2 < positions.count else { return nil }
            return SIMD3(Double(positions[base]), Double(positions[base + 1]), Double(positions[base + 2]))
        }
        for (triangle, face) in owners.enumerated() where (0..<faceCount).contains(face) {
            let corners = (0..<3).compactMap { corner(preview.triangleIndices[triangle * 3 + $0]) }
            if corners.count == 3 { result[face] += corners }
        }
        return result
    }

    // MARK: Geometry

    private static func point(_ values: [Double]) -> SIMD3<Double>? {
        values.count == 3 && values.allSatisfy(\.isFinite) ? SIMD3(values[0], values[1], values[2]) : nil
    }

    /// A world point in the solid's built coordinates.
    private static func local(_ point: SIMD3<Double>, solid: Int, placements: Placements) -> SIMD3<Double> {
        guard let matrix = placements[solid], matrix.count == 16 else { return point }
        let translation = SIMD3(matrix[3], matrix[7], matrix[11])
        return localDirection(point - translation, solid: solid, placements: placements)
    }

    /// A world direction in the solid's built coordinates: the inverse, or
    /// transposed, rotation.
    private static func localDirection(_ vector: SIMD3<Double>, solid: Int, placements: Placements) -> SIMD3<Double> {
        guard let m = placements[solid], m.count == 16 else { return vector }
        return SIMD3(m[0] * vector.x + m[4] * vector.y + m[8] * vector.z,
                     m[1] * vector.x + m[5] * vector.y + m[9] * vector.z,
                     m[2] * vector.x + m[6] * vector.y + m[10] * vector.z)
    }

    private static func angle(_ a: SIMD3<Double>, _ b: SIMD3<Double>, oriented: Bool) -> Double {
        guard simd_length(a) > 1e-12, simd_length(b) > 1e-12 else { return .infinity }
        let cosine = simd_dot(simd_normalize(a), simd_normalize(b))
        return acos(min(1, max(-1, oriented ? cosine : abs(cosine))))
    }

    private static func distance(_ point: SIMD3<Double>, segment start: SIMD3<Double>, _ end: SIMD3<Double>) -> Double {
        let delta = end - start, length = simd_length_squared(delta)
        let t = length > 0 ? min(1, max(0, simd_dot(point - start, delta) / length)) : 0
        return simd_distance(point, start + delta * t)
    }

    /// The distance from a point to a triangle (Ericson, Real-Time Collision Detection 5.1.5).
    private static func distance(_ p: SIMD3<Double>, triangle a: SIMD3<Double>, _ b: SIMD3<Double>, _ c: SIMD3<Double>) -> Double {
        let ab = b - a, ac = c - a, ap = p - a
        let d1 = simd_dot(ab, ap), d2 = simd_dot(ac, ap)
        if d1 <= 0, d2 <= 0 { return simd_distance(p, a) }
        let bp = p - b, d3 = simd_dot(ab, bp), d4 = simd_dot(ac, bp)
        if d3 >= 0, d4 <= d3 { return simd_distance(p, b) }
        let vc = d1 * d4 - d3 * d2
        if vc <= 0, d1 >= 0, d3 <= 0 { return simd_distance(p, a + ab * (d1 / (d1 - d3))) }
        let cp = p - c, d5 = simd_dot(ab, cp), d6 = simd_dot(ac, cp)
        if d6 >= 0, d5 <= d6 { return simd_distance(p, c) }
        let vb = d5 * d2 - d1 * d6
        if vb <= 0, d2 >= 0, d6 <= 0 { return simd_distance(p, a + ac * (d2 / (d2 - d6))) }
        let va = d3 * d6 - d5 * d4
        if va <= 0, d4 - d3 >= 0, d5 - d6 >= 0 {
            return simd_distance(p, b + (c - b) * ((d4 - d3) / ((d4 - d3) + (d5 - d6))))
        }
        let denominator = va + vb + vc
        guard abs(denominator) > 1e-300 else { return min(simd_distance(p, a), simd_distance(p, b), simd_distance(p, c)) }
        let v = vb / denominator, w = vc / denominator
        return simd_distance(p, a + ab * v + ac * w)
    }
}
