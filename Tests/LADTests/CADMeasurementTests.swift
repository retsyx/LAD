import Foundation
import XCTest
@testable import LAD

final class CADMeasurementTests: XCTestCase {
    @MainActor
    func testVertexPairIsExactAndImmediateWithoutNativeArtifactOrRuntime() async throws {
        let mesh = preview()
        let report = try await EngineService().measure(mesh, features: [id(.vertex, 0), id(.vertex, 2)], solids: [],
                                                       python: "/nonexistent/python", threads: 1)
        XCTAssertEqual(try values(report, "pair:distance"), [5])
        XCTAssertEqual(try values(report, "pair:delta"), [3, 4, 0])
        XCTAssertEqual(report.closestPoints, [[0, 0, 0], [3, 4, 0]])
        XCTAssertEqual(report.metrics.first?.label, "Vertex 1 · Coordinates X, Y, Z")
    }

    func testThreeOrderedVerticesReportTheMiddleAngleAndTriangleGeometry() throws {
        let report = try CADMeasurements.report(preview(), features: [id(.vertex, 0), id(.vertex, 1), id(.vertex, 2)], solids: [])
        XCTAssertEqual(try values(report, "triangle:angle").first!, 90, accuracy: 1e-9)
        XCTAssertEqual(try values(report, "triangle:area"), [6])
        XCTAssertEqual(try values(report, "triangle:perimeter"), [12])
        XCTAssertEqual(try values(report, "triangle:sides"), [3, 4, 5])
        let collinear = [CADVertex(id: id(.vertex, 0), position: [0, 0, 0]),
                         CADVertex(id: id(.vertex, 1), position: [1, 0, 0]),
                         CADVertex(id: id(.vertex, 2), position: [2, 0, 0])]
        var mesh = preview()
        mesh.topology?.vertices = collinear
        let flat = try CADMeasurements.report(mesh, features: collinear.map(\.id), solids: [])
        XCTAssertEqual(try values(flat, "triangle:area"), [0])
        XCTAssertEqual(try values(flat, "triangle:angle").first!, 180, accuracy: 1e-9)
    }

    func testAnalyticEdgesAndFacesExposePropertiesAndAccurateTotals() throws {
        let circle = try CADMeasurements.report(preview(), features: [id(.edge, 0)], solids: [])
        XCTAssertEqual(try values(circle, "edge:0:0:radius"), [2])
        XCTAssertEqual(try values(circle, "edge:0:0:diameter"), [4])
        XCTAssertEqual(try values(circle, "edge:0:0:sweep"), [360])
        let edges = try CADMeasurements.report(preview(), features: [id(.edge, 1), id(.edge, 2)], solids: [])
        XCTAssertEqual(try values(edges, "edges:totalLength"), [7])
        let faces = try CADMeasurements.report(preview(), features: [id(.face, 0), id(.face, 1)], solids: [])
        XCTAssertEqual(try values(faces, "faces:totalArea").first!, 12 + 8 * .pi, accuracy: 1e-9)
        XCTAssertEqual(try values(faces, "faces:totalPerimeter"), [34])
        XCTAssertEqual(try values(faces, "face:0:1:diameter"), [4])
        XCTAssertFalse(faces.metrics.contains { $0.id == "face:0:1:normal" }, "A curved face must not claim a constant plane normal")
    }

    func testAFaceWithoutABoundaryHasNoPerimeter() throws {
        // What the engine reports for a whole sphere.
        let sphere = try JSONDecoder().decode(CADFace.self, from: Data("""
            {"id": {"kind": "face", "solidIndex": 0, "localIndex": 1}, "type": "SPHERE", "area": 36, "center": [0, 0, 0], "radius": 2, "diameter": 4}
            """.utf8))
        var mesh = preview()
        mesh.topology?.faces[1] = sphere
        XCTAssertNoThrow(try CADMeasurements.validateTopology(mesh))
        let alone = try CADMeasurements.report(mesh, features: [id(.face, 1)], solids: [])
        XCTAssertEqual(try values(alone, "face:0:1:area"), [36])
        XCTAssertFalse(alone.metrics.contains { $0.label.localizedCaseInsensitiveContains("perimeter") })
        let both = try CADMeasurements.report(mesh, features: [id(.face, 0), id(.face, 1)], solids: [])
        XCTAssertEqual(try values(both, "faces:totalPerimeter"), [14])
        mesh.topology?.faces[0] = sphere
        mesh.topology?.faces[0].id.localIndex = 0
        let round = try CADMeasurements.report(mesh, features: [id(.face, 0), id(.face, 1)], solids: [])
        XCTAssertEqual(try values(round, "faces:totalArea"), [72])
        XCTAssertFalse(round.metrics.contains { $0.label.localizedCaseInsensitiveContains("perimeter") })
    }

    func testSelectedPartTotalsUseOriginalCoordinatesAndVolumeWeightedCentroid() throws {
        var mesh = preview()
        mesh.solids = 2
        mesh.topology?.parts.append(CADPart(solidIndex: 1, area: 6, volume: 1, bounds: [10, 0, 0, 11, 1, 1], centroid: [10.5, 0.5, 0.5]))
        let report = try CADMeasurements.report(mesh, features: [], solids: [0, 1])
        XCTAssertEqual(try values(report, "parts:count"), [2])
        XCTAssertEqual(try values(report, "parts:volume"), [61])
        XCTAssertEqual(try values(report, "parts:area"), [100])
        XCTAssertEqual(try values(report, "parts:size"), [11, 4, 5])
        let centroid = try values(report, "parts:centroid")
        XCTAssertEqual(centroid[0], (1.5 * 60 + 10.5) / 61, accuracy: 1e-9)
        XCTAssertEqual(centroid[1], (2 * 60 + 0.5) / 61, accuracy: 1e-9)
        XCTAssertEqual(centroid[2], (2.5 * 60 + 0.5) / 61, accuracy: 1e-9)
    }

    func testInvalidTopologyReferencesAndZeroVolumeNeverProduceMeasurements() throws {
        XCTAssertThrowsError(try CADMeasurements.report(preview(), features: [id(.face, 99)], solids: []))
        XCTAssertThrowsError(try CADMeasurements.report(preview(), features: [], solids: [1]))
        XCTAssertThrowsError(try CADMeasurements.report(preview(), features: [], solids: []))
        var mesh = preview()
        mesh.topology?.parts[0].volume = 0
        XCTAssertThrowsError(try CADMeasurements.report(mesh, features: [], solids: [0]))
    }

    func testTopologyValidationChecksRenderMappingsAndNativeOwnership() throws {
        let original = preview()
        try CADMeasurements.validateTopology(original)
        var invalid = original
        invalid.triangleFaces = [100]
        XCTAssertThrowsError(try CADMeasurements.validateTopology(invalid))
        invalid = original
        invalid.edgeFeatures = []
        XCTAssertThrowsError(try CADMeasurements.validateTopology(invalid))
        invalid = original
        invalid.topology?.edges[0].id.localIndex = 9
        XCTAssertThrowsError(try CADMeasurements.validateTopology(invalid))
        invalid = original
        invalid.topology?.vertices[0].position = [.nan, 0, 0]
        XCTAssertThrowsError(try CADMeasurements.validateTopology(invalid))
    }

    func testNumbersTooLargeToCalculateWithAreRefused() throws {
        let original = preview()
        func assertRefused(_ name: String, _ change: (inout CADTopology) -> Void) {
            var invalid = original
            change(&invalid.topology!)
            XCTAssertThrowsError(try CADMeasurements.validateTopology(invalid), name)
        }
        for huge in [2e6, 1e155, 1e200, .greatestFiniteMagnitude, .infinity, .nan] {
            for axis in 0..<3 {
                assertRefused("part minimum \(huge)") { $0.parts[0].bounds[axis] = -huge }
                assertRefused("part maximum \(huge)") { $0.parts[0].bounds[axis + 3] = huge }
                assertRefused("centroid \(huge)") { $0.parts[0].centroid[axis] = huge }
            }
        }
        assertRefused("reversed part bounds") { $0.parts[0].bounds = [3, 0, 0, 0, 4, 5] }
        for huge in [1e25, 1e200, .greatestFiniteMagnitude, .infinity, .nan] {
            assertRefused("part volume \(huge)") { $0.parts[0].volume = huge }
            assertRefused("part area \(huge)") { $0.parts[0].area = huge }
            assertRefused("edge length \(huge)") { $0.edges[0].length = huge }
            assertRefused("edge radius \(huge)") { $0.edges[0].radius = huge }
            assertRefused("edge diameter \(huge)") { $0.edges[0].diameter = huge }
            assertRefused("edge major radius \(huge)") { $0.edges[0].majorRadius = huge }
            assertRefused("edge minor radius \(huge)") { $0.edges[0].minorRadius = huge }
            assertRefused("face area \(huge)") { $0.faces[1].area = huge }
            assertRefused("face perimeter \(huge)") { $0.faces[1].perimeter = huge }
            assertRefused("face radius \(huge)") { $0.faces[1].radius = huge }
            assertRefused("face diameter \(huge)") { $0.faces[1].diameter = huge }
            assertRefused("face major radius \(huge)") { $0.faces[1].majorRadius = huge }
            assertRefused("face minor radius \(huge)") { $0.faces[1].minorRadius = huge }
            var invalid = original
            invalid.volume = huge
            XCTAssertThrowsError(try ProjectStore.validatePreview(invalid), "volume \(huge)")
            invalid = original
            invalid.area = huge
            XCTAssertThrowsError(try ProjectStore.validatePreview(invalid), "area \(huge)")
        }

        // The largest box the coordinate limit has room for, and a nearly flat curve.
        var large = original
        large.topology!.parts[0].bounds = [-1e6, -1e6, -1e6, 1e6, 1e6, 1e6]
        large.topology!.parts[0].volume = 8e18
        large.topology!.parts[0].area = 2.4e13
        large.topology!.faces[1].radius = 1e12
        XCTAssertNoThrow(try CADMeasurements.validateTopology(large))
    }

    func testTheCenterOfAnAlmostFlatArcIsFarFromTheDesign() throws {
        // A crown of 0.1 over 1,000: the radius is (500² + 0.1²) / 0.2.
        let radius = 1_250_000.05, center = [0, 20.1 - 1_250_000.05, 0]
        var mesh = preview()
        mesh.topology!.edges[0] = CADEdge(id: id(.edge, 0), type: "CIRCLE", length: 1_000.0000266666, polyline: [[-500, 20, 0], [0, 20.1, 0], [500, 20, 0]],
                                          radius: radius, diameter: 2 * radius, center: center, axis: [0, 0, 1], startPoint: [-500, 20, 0],
                                          endPoint: [500, 20, 0], middle: [0, 20.1, 0], sweepDegrees: 0.0458366, closed: false)
        XCTAssertNoThrow(try CADMeasurements.validateTopology(mesh))
        let report = try CADMeasurements.report(mesh, features: [id(.edge, 0)], solids: [])
        XCTAssertEqual(try values(report, "edge:0:0:radius"), [radius])
        XCTAssertEqual(try values(report, "edge:0:0:center"), center)
        XCTAssertEqual(try values(report, "edge:0:0:chord"), [1_000])

        func assertRefused(_ name: String, _ change: (inout CADTopology) -> Void) {
            var invalid = mesh
            change(&invalid.topology!)
            XCTAssertThrowsError(try CADMeasurements.validateTopology(invalid), name)
        }
        // What lies on the geometry stays within the coordinates of a design.
        assertRefused("start") { $0.edges[0].startPoint = center }
        assertRefused("end") { $0.edges[0].endPoint = center }
        assertRefused("middle") { $0.edges[0].middle = center }
        assertRefused("polyline") { $0.edges[0].polyline[1] = center }
        assertRefused("vertex") { $0.vertices[0].position = center }
        assertRefused("face") { $0.faces[1].center = center }
        for huge in [1e25, 1e200, .infinity, .nan] {
            for axis in 0..<3 { assertRefused("center \(huge)") { $0.edges[0].center![axis] = huge } }
        }
        assertRefused("two coordinates") { $0.edges[0].center = [0, 0] }
    }

    func testFeaturesAreFoundInAnyOrder() throws {
        // As a build lists them, and as they are measured in a pose.
        let built = CADTopology(
            vertices: (0..<3).flatMap { solid in (0..<4).map { CADVertex(id: id(.vertex, $0, solid: solid), position: [Double(solid), Double($0), 0]) } },
            edges: (0..<3).flatMap { solid in (0..<5).map { CADEdge(id: id(.edge, $0, solid: solid), type: "LINE", length: Double(10 * solid + $0), polyline: []) } },
            faces: (0..<3).flatMap { solid in (0..<6).map { CADFace(id: id(.face, $0, solid: solid), type: "PLANE", area: Double(10 * solid + $0), center: [0, 0, 0]) } },
            parts: [])
        var posed = built
        posed.vertices = [7, 2, 11, 0].map { built.vertices[$0] }
        posed.edges = built.edges.reversed()
        posed.faces = [5, 17, 3, 12, 8].map { built.faces[$0] }
        var one = built
        one.edges = [built.edges[7]]
        for (name, topology) in [("built", built), ("posed", posed), ("one edge", one), ("none", CADTopology(vertices: [], edges: [], faces: [], parts: []))] {
            for solid in -1...3 {
                for local in -1...6 {
                    let vertex = id(.vertex, local, solid: solid), edge = id(.edge, local, solid: solid), face = id(.face, local, solid: solid)
                    XCTAssertEqual(topology.vertex(for: vertex)?.position, topology.vertices.first { $0.id == vertex }?.position, name)
                    XCTAssertEqual(topology.edge(for: edge)?.length, topology.edges.first { $0.id == edge }?.length, name)
                    XCTAssertEqual(topology.face(for: face)?.area, topology.faces.first { $0.id == face }?.area, name)
                    XCTAssertEqual([vertex, edge, face].map(topology.contains),
                                   [topology.vertices.map(\.id).contains(vertex), topology.edges.map(\.id).contains(edge), topology.faces.map(\.id).contains(face)], name)
                    XCTAssertNil(topology.vertex(for: edge)); XCTAssertNil(topology.edge(for: face)); XCTAssertNil(topology.face(for: vertex))
                }
            }
        }
    }

    func testFindingAFeatureOfADenseDesignDoesNotGoThroughTheOthers() {
        let count = 200_000, prototype = preview().topology!.edges[1]
        let topology = CADTopology(vertices: [], edges: (0..<count).map { index in
            var edge = prototype
            edge.id = id(.edge, index)
            return edge
        }, faces: [], parts: [])
        // Going through them would take many times the limit.
        let deadline = ContinuousClock.now + .seconds(2)
        var found = 0
        while found < 2_000, ContinuousClock.now < deadline {
            XCTAssertTrue(topology.contains(id(.edge, count - 1 - found)))
            found += 1
        }
        XCTAssertEqual(found, 2_000)
    }

    func testTopologyAndMeasurementsAreNeverEmbeddedInProjectArchives() throws {
        let revision = ProjectRevision(model: .bracket, preview: preview())
        let project = LADProject(messages: [], revisions: [revision], selectedRevisionID: revision.id, projectID: UUID())
        let compressed = try ProjectStore.encode(project)
        let manifest = String(decoding: try ProjectZIP.decode(compressed), as: UTF8.self)
        for forbidden in ["topology", "triangleFaces", "edgeFeatures", "polyline", "brepPath", "closestPoints"] {
            XCTAssertFalse(manifest.contains("\"\(forbidden)\""), forbidden)
        }
        XCTAssertNil(try ProjectStore.decode(compressed).revisions[0].preview)
    }

    func testDenseFacetedInputRetainsEveryNativeFaceAndMeasurement() throws {
        // A dense STL produces one separately addressable native face per
        // triangle. Reuse display vertices while exercising the full mapping.
        let count = 152_164
        var mesh = preview()
        let prototype = try XCTUnwrap(mesh.topology?.faces.first)
        mesh.faces = count
        mesh.triangles = Array(repeating: [0, 1, 2], count: count)
        mesh.triangleFaces = Array(0..<count)
        mesh.triangleSolids = Array(repeating: 0, count: count)
        mesh.topology?.faces = (0..<count).map { index in
            var face = prototype
            face.id = id(.face, index)
            return face
        }
        XCTAssertNoThrow(try ProjectStore.validatePreview(mesh))
        XCTAssertNoThrow(try CADMeasurements.validateTopology(mesh))
        let last = id(.face, count - 1)
        let report = try CADMeasurements.report(mesh, features: [last], solids: [])
        XCTAssertEqual(report.features, [last])
        XCTAssertEqual(try values(report, last.id + ":area"), [prototype.area])

        var invalid = mesh
        invalid.topology?.faces[count - 1].id.localIndex = count
        XCTAssertThrowsError(try CADMeasurements.validateTopology(invalid), "Native identities must remain contiguous.")
        invalid = mesh
        invalid.triangleFaces?[count - 1] = count
        XCTAssertThrowsError(try CADMeasurements.validateTopology(invalid), "Every triangle must reference a native face.")
        invalid = mesh
        invalid.triangleSolids?[count - 1] = 1
        XCTAssertThrowsError(try CADMeasurements.validateTopology(invalid), "Face mappings must retain their original part ownership.")
    }

    func testNativeFaceMetadataRemainsBoundedByPreviewTriangleBudget() throws {
        var mesh = preview()
        let prototype = try XCTUnwrap(mesh.topology?.faces.first)
        mesh.topology?.faces = (0...1_000_000).map { index in
            var face = prototype
            face.id = id(.face, index)
            return face
        }
        XCTAssertThrowsError(try CADMeasurements.validateTopology(mesh))
    }

    func testMeshedCurvesCanExceedOldPerEdgeSamplingLimitWithinTotalBudget() throws {
        var mesh = preview()
        mesh.topology?.edges[0].polyline = (0...512).map { index in
            let angle = Double(index) * 2 * .pi / 512
            return [2 * cos(angle), 2 * sin(angle), 0]
        }
        XCTAssertNoThrow(try CADMeasurements.validateTopology(mesh))

        // The same global bound applies to all edge polygons together.
        mesh.topology?.edges[0].polyline = Array(repeating: [1, 0, 0], count: 125_001)
        mesh.topology?.edges[1].polyline = Array(repeating: [1, 0, 0], count: 125_001)
        mesh.topology?.edges[2].polyline = []
        XCTAssertNoThrow(try CADMeasurements.validateTopology(mesh))
        mesh.topology?.edges[2].polyline = [[0, 0, 0], [0, 1, 0]]
        XCTAssertThrowsError(try CADMeasurements.validateTopology(mesh))
    }

    func testMeasurementFormattingKeepsAreaVolumeAnglesAndVectorsDistinct() {
        XCTAssertEqual(CADMeasurementMetric(id: "area", label: "Area", values: [12.5], unit: .area).formattedValue, "12.5 mm²")
        XCTAssertEqual(CADMeasurementMetric(id: "volume", label: "Volume", values: [6], unit: .volume).formattedValue, "6 mm³")
        XCTAssertEqual(CADMeasurementMetric(id: "angle", label: "Angle", values: [90], unit: .angle).formattedValue, "90°")
        XCTAssertEqual(CADMeasurementMetric(id: "vector", label: "Point", values: [-0.00000001, 3, 4], unit: .length).formattedValue, "0, 3, 4 mm")
    }

    func testPaneRoundsEachCoordinateAndHoverPreservesFullPrecision() {
        let position = CADMeasurementMetric(id: "position", label: "Point", values: [1.234567891, -0.005, -1e-8], unit: .length)
        XCTAssertEqual(position.displayValue, "1.23, 0, 0 mm")
        XCTAssertEqual(position.fullPrecisionValue, "1.234567891, -0.005, -1e-08 mm")

        let angle = CADMeasurementMetric(id: "angle", label: "Angle", values: [12.6789], unit: .angle)
        XCTAssertEqual(angle.displayValue, "12.68°")
        XCTAssertEqual(angle.fullPrecisionValue, "12.6789°")
    }

    private func id(_ kind: CADFeatureKind, _ index: Int, solid: Int = 0) -> CADFeatureID { CADFeatureID(kind: kind, solidIndex: solid, localIndex: index) }

    private func values(_ report: CADMeasurementReport, _ key: String) throws -> [Double] {
        try XCTUnwrap(report.metrics.first { $0.id == key }, key).values
    }

    private func preview() -> PreviewMesh {
        let topology = CADTopology(
            vertices: [CADVertex(id: id(.vertex, 0), position: [0, 0, 0]),
                       CADVertex(id: id(.vertex, 1), position: [3, 0, 0]),
                       CADVertex(id: id(.vertex, 2), position: [3, 4, 0])],
            edges: [CADEdge(id: id(.edge, 0), type: "CIRCLE", length: 4 * .pi, polyline: [[2, 0, 0], [-2, 0, 0]],
                            radius: 2, diameter: 4, center: [0, 0, 0], axis: [0, 0, 1], sweepDegrees: 360, closed: true),
                    CADEdge(id: id(.edge, 1), type: "LINE", length: 3, polyline: [[0, 0, 0], [3, 0, 0]], direction: [1, 0, 0], startPoint: [0, 0, 0], endPoint: [3, 0, 0]),
                    CADEdge(id: id(.edge, 2), type: "LINE", length: 4, polyline: [[3, 0, 0], [3, 4, 0]], direction: [0, 1, 0])],
            faces: [CADFace(id: id(.face, 0), type: "PLANE", area: 12, center: [1.5, 2, 0], normal: [0, 0, 1], perimeter: 14),
                    CADFace(id: id(.face, 1), type: "CYLINDER", area: 8 * .pi, center: [3, 3, 2], axis: [0, 0, 1], radius: 2, perimeter: 20, diameter: 4)],
            parts: [CADPart(solidIndex: 0, area: 94, volume: 60, bounds: [0, 0, 0, 3, 4, 5], centroid: [1.5, 2, 2.5])])
        return PreviewMesh(vertices: [[0, 0, 0], [3, 0, 0], [3, 4, 0]], triangles: [[0, 1, 2]], edges: [[0, 0, 0, 3, 0, 0]],
                           bounds: [-2, -2, 0, 5, 5, 5], volume: 60, area: 94, solids: 1, faces: 2,
                           buildSeconds: 0, threads: 1, stepPath: "/session/model.step", triangleSolids: [0], edgeSolids: [0],
                           topology: topology, triangleFaces: [0], edgeFeatures: [1])
    }
}
