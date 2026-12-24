import simd
@testable import LAD

/// Solid boxes with complete native topology, for viewport tests that need
/// every edge, corner and face of a design.
enum BoxPreview {
    /// One solid per box, given as low and high corners.
    static func make(_ boxes: [[Double]], path: String) -> PreviewMesh {
        var vertices = [[Double]](), normals = [[Double]](), triangles = [[Int]]()
        var triangleSolids = [Int](), triangleFaces = [Int](), edges = [[Double]](), edgeSolids = [Int](), edgeFeatures = [Int]()
        var topology = CADTopology(vertices: [], edges: [], faces: [], parts: [])
        for (solid, box) in boxes.enumerated() {
            func corner(_ index: Int) -> [Double] { (0..<3).map { box[index >> $0 & 1 == 0 ? $0 : $0 + 3] } }
            let center = (0..<3).map { (box[$0] + box[$0 + 3]) / 2 }, size = (0..<3).map { box[$0 + 3] - box[$0] }
            for index in 0..<8 {
                topology.vertices.append(CADVertex(id: CADFeatureID(kind: .vertex, solidIndex: solid, localIndex: index),
                                                   position: corner(index)))
            }
            for (local, ends) in Self.edges.enumerated() {
                topology.edges.append(CADEdge(id: CADFeatureID(kind: .edge, solidIndex: solid, localIndex: local), type: "LINE",
                                              length: size[local / 4], polyline: [corner(ends.0), corner(ends.1)]))
                edges.append(corner(ends.0) + corner(ends.1))
                edgeSolids.append(solid)
                edgeFeatures.append(local)
            }
            for face in 0..<6 {
                let axis = face / 2, high = face % 2 == 1
                let normal = SIMD3<Double>(faceNormal(face))
                // Counterclockwise around the outward normal.
                let u = 1 << ((axis + 1) % 3), v = 1 << ((axis + 2) % 3), base = high ? 1 << axis : 0
                let loop = high ? [base, base | u, base | u | v, base | v] : [base, base | v, base | u | v, base | u]
                let first = vertices.count
                vertices += loop.map(corner)
                normals += Array(repeating: [normal.x, normal.y, normal.z], count: 4)
                triangles += [[first, first + 1, first + 2], [first, first + 2, first + 3]]
                triangleSolids += [solid, solid]
                triangleFaces += [face, face]
                var middle = center
                middle[axis] = box[high ? axis + 3 : axis]
                topology.faces.append(CADFace(id: CADFeatureID(kind: .face, solidIndex: solid, localIndex: face), type: "PLANE",
                                              area: size[(axis + 1) % 3] * size[(axis + 2) % 3], center: middle,
                                              normal: [normal.x, normal.y, normal.z]))
            }
            topology.parts.append(CADPart(solidIndex: solid, area: 2 * (size[0] * size[1] + size[1] * size[2] + size[2] * size[0]),
                                          volume: size[0] * size[1] * size[2], bounds: box, centroid: center))
        }
        let bounds = (0..<3).map { axis in boxes.map { $0[axis] }.min()! } + (3..<6).map { axis in boxes.map { $0[axis] }.max()! }
        return PreviewMesh(vertices: vertices, triangles: triangles, edges: edges, bounds: bounds,
                           volume: topology.parts.map(\.volume).reduce(0, +), area: topology.parts.map(\.area).reduce(0, +),
                           solids: boxes.count, faces: 6 * boxes.count, buildSeconds: 0, threads: 1, stepPath: path,
                           triangleSolids: triangleSolids, edgeSolids: edgeSolids, topology: topology,
                           triangleFaces: triangleFaces, edgeFeatures: edgeFeatures, normals: normals)
    }

    /// Corner pairs of the twelve edges, four along each axis. Bit n of a
    /// corner is set at the high end of axis n.
    static let edges: [(Int, Int)] = (0..<3).flatMap { axis in
        (0..<8).filter { $0 >> axis & 1 == 0 }.map { ($0, $0 | 1 << axis) }
    }

    static func faceNormal(_ face: Int) -> SIMD3<Double> {
        var normal = SIMD3<Double>.zero
        normal[face / 2] = face % 2 == 1 ? 1 : -1
        return normal
    }

    /// The two faces an edge joins.
    static func faces(ofEdge edge: Int) -> [Int] {
        (0..<3).filter { $0 != edge / 4 }.map { axis in 2 * axis + (Self.edges[edge].0 >> axis & 1) }
    }
}
