import XCTest
@testable import LAD

/// lad_inspect lists only the parts, vertices, edges or faces its filters
/// select, nearest first around a point.
final class CADAgentInspectFilterTests: XCTestCase {
    private let baseTop = CADFeatureID(kind: .face, solidIndex: 0, localIndex: 0)
    private let lidTop = CADFeatureID(kind: .face, solidIndex: 1, localIndex: 0)
    private let lidBottom = CADFeatureID(kind: .face, solidIndex: 1, localIndex: 1)
    private let bore = CADFeatureID(kind: .face, solidIndex: 1, localIndex: 2)
    private let rim = CADFeatureID(kind: .edge, solidIndex: 1, localIndex: 0)
    private let side = CADFeatureID(kind: .edge, solidIndex: 0, localIndex: 0)

    @MainActor
    private func tools(_ fixture: DemonstrationToolFixture) throws -> CADAgentTools {
        var preview = fixture.preview
        preview.assemblyPose = nil
        // Faces 0 and 1 own the boxes' display triangles.
        preview.topology = CADTopology(
            vertices: [CADVertex(id: CADFeatureID(kind: .vertex, solidIndex: 0, localIndex: 0), position: [-3, -2, -1]),
                       CADVertex(id: CADFeatureID(kind: .vertex, solidIndex: 1, localIndex: 0), position: [3, 2, 1])],
            edges: [CADEdge(id: side, type: "LINE", length: 2, polyline: [[-3, -2, 1], [-1, -2, 1]], direction: [1, 0, 0]),
                    CADEdge(id: rim, type: "CIRCLE", length: 2 * .pi * 0.5, polyline: [[2.5, 0, 1], [2, 0.5, 1], [1.5, 0, 1]],
                            radius: 0.5, center: [2, 0, 1], axis: [0, 0, 1])],
            faces: [CADFace(id: baseTop, type: "PLANE", area: 8, center: [-2, 0, 1], normal: [0, 0, 1]),
                    CADFace(id: lidTop, type: "PLANE", area: 8, center: [2, 0, 1], normal: [0, 0, 1]),
                    CADFace(id: lidBottom, type: "PLANE", area: 8, center: [2, 0, -1], normal: [0, 0, -1]),
                    CADFace(id: bore, type: "CYLINDER", area: 6.28, center: [2, 0, 0], axis: [0, 0, -1], radius: 0.5)],
            parts: fixture.preview.topology!.parts)
        return try CADAgentTools(directory: fixture.directory, python: "/missing/python", threads: 1, current: fixture.model,
                                 currentPreview: preview, engine: EngineService(), partLayout: PartLayout(nodes: fixture.parts))
    }

    @MainActor
    func testFiltersSelectByPartTypeDirectionSizeAndDistance() async throws {
        let fixture = try DemonstrationToolFixture()
        defer { fixture.remove() }
        let tools = try tools(fixture)
        func ids(_ arguments: [String: Any]) async throws -> [String] {
            let page = try await tools.handle(name: "lad_inspect", arguments: arguments).metadata
            return (page["items"] as? [[String: Any]] ?? []).compactMap { item in
                (item["id"] as? [String: Any]).map { "\($0["kind"]!):\($0["solidIndex"]!):\($0["localIndex"]!)" }
                    ?? (item["solidIndex"] as? Int).map { "solid:\($0)" }
            }
        }
        let faces: [String: Any] = ["kind": "faces"]
        let found1 = try await ids(faces.merging(["types": ["plane"]]) { $1 })
        XCTAssertEqual(found1, [baseTop.id, lidTop.id, lidBottom.id])
        let facing = try await ids(faces.merging(["direction": ["vector": [0, 0, 2]]]) { $1 })
        XCTAssertEqual(facing, [baseTop.id, lidTop.id, bore.id], "Plane normals point along the direction; axes may point either way.")
        let found2 = try await ids(faces.merging(["radius": ["min": 0.4, "max": 0.6]]) { $1 })
        XCTAssertEqual(found2, [bore.id])
        let found3 = try await ids(faces.merging(["area": ["max": 7]]) { $1 })
        XCTAssertEqual(found3, [bore.id])
        let found4 = try await ids(faces.merging(["partIDs": ["lid"], "types": ["PLANE"]]) { $1 })
        XCTAssertEqual(found4, [lidTop.id, lidBottom.id])
        let found5 = try await ids(["kind": "edges", "length": ["max": 2.5]])
        XCTAssertEqual(found5, [side.id])
        let found6 = try await ids(["kind": "edges", "types": ["circle"], "direction": ["vector": [0, 0, -1], "toleranceDegrees": 5]])
        XCTAssertEqual(found6, [rim.id])
        let found7 = try await ids(["kind": "vertices", "partIDs": ["lid"]])
        XCTAssertEqual(found7, ["vertex:1:0"])
        let found8 = try await ids(["kind": "parts", "area": ["min": 1]])
        XCTAssertEqual(found8, ["solid:0", "solid:1"])

        // Near a point, nearest first, by the faces' display triangles.
        let near = try await tools.handle(name: "lad_inspect", arguments: ["kind": "faces", "types": ["PLANE"],
            "near": ["point": [2.5, 0.25, 1.5], "distance": 2.6]]).metadata
        let items = try XCTUnwrap(near["items"] as? [[String: Any]])
        XCTAssertEqual(near["order"] as? String, "nearest first")
        XCTAssertEqual(near["total"] as? Int, 2, "The base is more than 3.5 mm away.")
        XCTAssertEqual(items.compactMap { ($0["id"] as? [String: Any])?["localIndex"] as? Int }, [0, 1])
        let distances = items.compactMap { $0["distance"] as? Double }
        XCTAssertEqual(distances.count, 2)
        XCTAssertEqual(distances[0], 0.5, accuracy: 1e-6, "The lid's top owns its display triangles.")
        XCTAssertEqual(distances[1], (2.5 * 2.5 + 0.25 * 0.25 + 0.5 * 0.5).squareRoot(), accuracy: 1e-6,
                       "A face without triangles is measured to its center.")
        let parts = try await tools.handle(name: "lad_inspect", arguments: ["kind": "parts", "near": ["point": [-2, 0, 3], "distance": 10]]).metadata
        let nearest = try XCTUnwrap(parts["items"] as? [[String: Any]])
        XCTAssertEqual(nearest.compactMap { $0["partID"] as? String }, ["base", "lid"])
        XCTAssertEqual(try XCTUnwrap(nearest.first?["distance"] as? Double), 2, accuracy: 1e-9)

        let invalid: [([String: Any], String)] = [
            (["kind": "vertices", "types": ["PLANE"]], "types"),
            (["kind": "faces", "length": ["max": 1]], "length"),
            (["kind": "summary", "partIDs": ["lid"]], "partIDs"),
            (["kind": "faces", "partIDs": ["gone"]], "gone"),
            (["kind": "faces", "near": ["point": [0, 0, 0]]], "near"),
            (["kind": "faces", "area": ["min": 5, "max": 1]], "area"),
            (["kind": "faces", "area": [:] as [String: Any]], "area"),
            (["kind": "faces", "direction": ["vector": [0, 0, 0]]], "direction"),
            (["kind": "faces", "direction": ["vector": [0, 0, 1], "toleranceDegrees": 120]], "toleranceDegrees"),
            (["kind": "corners"], "Inspect")
        ]
        for (arguments, expected) in invalid {
            do { _ = try await tools.handle(name: "lad_inspect", arguments: arguments); XCTFail("Accepted \(arguments)") }
            catch { XCTAssertTrue(error.localizedDescription.contains(expected), error.localizedDescription) }
        }
    }

    func testGeometryFiltersFollowEachSolidsPlacement() throws {
        let parts = [PartNode(id: "base", name: "Base", solidIndices: [0]), PartNode(id: "lid", name: "Lid", solidIndices: [1])]
        // The lid turned a quarter turn about Y and moved 10 mm along X.
        let placements: CADAgentInspectFilter.Placements = [1: [0, 0, 1, 10, 0, 1, 0, 0, -1, 0, 0, 0, 0, 0, 0, 1]]
        let face = CADFace(id: lidTop, type: "PLANE", area: 8, center: [2, 0, 1], normal: [0, 0, 1])
        let up = try CADAgentInspectFilter(["direction": ["vector": [0, 0, 1]]], kind: "faces", parts: parts)
        let along = try CADAgentInspectFilter(["direction": ["vector": [1, 0, 0]]], kind: "faces", parts: parts)
        XCTAssertTrue(up.matches(face, triangles: nil, placements: [:]).matches)
        XCTAssertFalse(up.matches(face, triangles: nil, placements: placements).matches)
        XCTAssertTrue(along.matches(face, triangles: nil, placements: placements).matches, "The turned face's normal points along +X.")
        // The built center [2, 0, 1] is shown at [11, 0, -2].
        let near = try CADAgentInspectFilter(["near": ["point": [11, 0, -2], "distance": 0.001]], kind: "faces", parts: parts)
        XCTAssertTrue(near.matches(face, triangles: nil, placements: placements).matches)
        XCTAssertFalse(near.matches(face, triangles: nil, placements: [:]).matches)
    }

}
