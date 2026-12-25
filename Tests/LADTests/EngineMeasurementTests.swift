import Foundation
import XCTest
@testable import LAD

final class EngineMeasurementTests: XCTestCase {
    @MainActor
    func testExactMeasurementAndSelectedSTEPUseTheSameSessionTopology() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to verify exact native measurement and selected STEP export.")
        }
        let service = EngineService()
        let spec = ModelSpec(title: "Measurement assembly", summary: "A sphere and a separated block.", units: "mm", script: """
        result = cq.Assembly(name='Assembly', metadata={'lad_id':'assembly'})
        result.add(cq.Solid.makeSphere(2, angleDegrees1=-90, angleDegrees2=90), name='Sphere', metadata={'lad_id':'sphere'})
        result.add(cq.Solid.makeBox(1,1,1).translate((10,0,0)), name='Block', metadata={'lad_id':'block'})
        """)
        let preview = try await service.buildPreview(spec, python: EngineService.defaultPython, threads: 4)
        defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: preview.stepPath).deletingLastPathComponent()) }
        let topology = try XCTUnwrap(preview.topology)
        try CADMeasurements.validateTopology(preview)
        let face = try XCTUnwrap(topology.faces.first { $0.id.solidIndex == 0 && $0.type == "SPHERE" })
        XCTAssertNil(face.perimeter, "A whole sphere has no boundary")
        let vertex = try XCTUnwrap(topology.vertices.first { $0.id.solidIndex == 1 && $0.position == [10, 0, 0] })
        let report = try await service.measure(preview, features: [face.id, vertex.id], solids: [], python: EngineService.defaultPython, threads: 4)
        XCTAssertEqual(try XCTUnwrap(report.metrics.first { $0.id == "pair:distance" }?.values.first), 8, accuracy: 1e-9)
        XCTAssertEqual(report.closestPoints?.count, 2)
        let mixed = try await service.measure(preview, features: [vertex.id], solids: [0], python: EngineService.defaultPython, threads: 4)
        XCTAssertEqual(mixed.features, [vertex.id])
        XCTAssertEqual(mixed.solidIndices, [0])
        XCTAssertEqual(try XCTUnwrap(mixed.metrics.first { $0.id == "pair:distance" }?.values.first), 8, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(mixed.metrics.first { $0.id == "parts:count" }?.values.first), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: preview.stepPath), "Measurement must not create STEP")
        let selected = try await service.exportSTEP(preview, solidIndices: [1], python: EngineService.defaultPython, threads: 4)
        let exported = try await service.previewSTEP(selected, parts: nil, python: EngineService.defaultPython, threads: 2)
        defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: exported.stepPath).deletingLastPathComponent()) }
        XCTAssertEqual(exported.solids, 1)
        XCTAssertEqual(exported.volume, 1, accuracy: 1e-9)
        for (actual, expected) in zip(exported.bounds, [10.0, 0, 0, 11, 1, 1]) { XCTAssertEqual(actual, expected, accuracy: 1e-6) }
        XCTAssertNotNil(exported.brepPath, "Imported STEP must retain the native topology used by its metadata")
        let importedFace = try XCTUnwrap(exported.topology?.faces.first)
        let local = try await service.measure(exported, features: [importedFace.id], solids: [], python: "/nonexistent/python", threads: 1)
        XCTAssertEqual(try XCTUnwrap(local.metrics.first { $0.id.hasSuffix(":area") }?.values.first), 1, accuracy: 1e-9)
        try FileManager.default.removeItem(atPath: try XCTUnwrap(preview.brepPath))
        let cached = try await service.exportSTEP(preview, solidIndices: [1], python: "/nonexistent/python", threads: 1)
        XCTAssertEqual(cached, selected)
    }

    /// A crown of 0.1 mm over 1 m has a radius of 1,250 m and its center as far below.
    @MainActor
    func testAnAlmostFlatArcBuildsImportsAndMeasures() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to build and measure an almost flat arc.")
        }
        let radius = (500.0 * 500 + 0.1 * 0.1) / (2 * 0.1), length = 2 * radius * asin(500 / radius)
        let model = ModelSpec(title: "Crowned plate", summary: "A plate with a slight crown.", units: "mm", script: """
        import math
        R = (500 ** 2 + 0.1 ** 2) / (2 * 0.1)
        half = math.degrees(math.asin(500 / R))
        crown = cq.Edge.makeCircle(R, cq.Vector(0, 20.1 - R, 0), cq.Vector(0, 0, 1), 90 - half, 90 + half)
        right, left = crown.startPoint(), crown.endPoint()
        corners = [left, cq.Vector(-500, 0, 0), cq.Vector(500, 0, 0), right]
        sides = [cq.Edge.makeLine(a, b) for a, b in zip(corners, corners[1:])]
        result = cq.Workplane(obj=cq.Solid.extrudeLinear(cq.Wire.assembleEdges([crown, *sides]), [], cq.Vector(0, 0, 50)))
        """)
        let service = EngineService(), python = EngineService.defaultPython
        let built = try await service.buildPreview(model, python: python, threads: 2)
        let step = try await service.exportSTEP(built, python: python, threads: 2)
        let imported = try await service.previewSTEP(step, parts: nil, python: python, threads: 2)
        defer { for preview in [built, imported] { try? FileManager.default.removeItem(at: URL(fileURLWithPath: preview.stepPath).deletingLastPathComponent()) } }
        for (name, preview) in [("built", built), ("imported", imported)] {
            let topology = try XCTUnwrap(preview.topology)
            let arcs = topology.edges.filter { $0.type == "CIRCLE" }
            XCTAssertEqual(arcs.count, 2, name)
            let arc = try XCTUnwrap(arcs.first { abs($0.startPoint?[2] ?? 1) < 1e-9 }, name)
            let report = try await service.measure(preview, features: [arc.id], solids: [], python: python, threads: 2)
            func value(_ report: CADMeasurementReport, _ key: String) throws -> [Double] {
                try XCTUnwrap(report.metrics.first { $0.id == key }, "\(name) \(key)").values
            }
            XCTAssertEqual(try value(report, arc.id.id + ":radius")[0], radius, accuracy: 1e-6, name)
            for (coordinate, exact) in zip(try value(report, arc.id.id + ":center"), [0, 20.1 - radius, 0]) {
                XCTAssertEqual(coordinate, exact, accuracy: 1e-6, name)
            }
            XCTAssertEqual(try value(report, arc.id.id + ":length")[0], length, accuracy: 1e-6, name)
            XCTAssertEqual(try value(report, arc.id.id + ":chord")[0], 1_000, accuracy: 1e-6, name)
            // The arcs are 50 apart, and each is nearest to the bottom at its ends.
            let bottom = try XCTUnwrap(topology.faces.first { $0.normal.map { $0[1] < -0.99 } == true }, name)
            for (other, distance) in [(try XCTUnwrap(arcs.first { $0.id != arc.id }).id, 50.0), (bottom.id, 20)] {
                let pair = try await service.measure(preview, features: [arc.id, other], solids: [], python: python, threads: 2)
                XCTAssertEqual(try value(pair, "pair:distance")[0], distance, accuracy: 1e-6, name)
            }

            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-flat-arc-\(UUID())")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: folder) }
            let tools = try CADAgentTools(directory: folder, python: python, threads: 2, current: model, currentPreview: preview, engine: service)
            let page = try await tools.handle(name: "lad_inspect", arguments: ["kind": "edges", "types": ["CIRCLE"],
                "near": ["point": [0, 20.1, 0], "distance": 1]]).metadata
            let items = try XCTUnwrap(page["items"] as? [[String: Any]])
            XCTAssertEqual(items.count, 1, name)
            XCTAssertEqual(try XCTUnwrap(items.first?["radius"] as? Double), radius, accuracy: 1e-6, name)
            XCTAssertEqual(try XCTUnwrap(items.first?["center"] as? [Double])[1], 20.1 - radius, accuracy: 1e-6, name)
        }
    }

    @MainActor
    func testInvalidSelectedExportFailsBeforeAnyNativeProcess() async throws {
        let preview = PreviewMesh(vertices: [], triangles: [], edges: [], bounds: [0, 0, 0, 1, 1, 1], volume: 1,
                                  area: 6, solids: 1, faces: 6, buildSeconds: 0, threads: 1, stepPath: "/unregistered/model.step")
        let selections: [Set<Int>] = [[], [-1], [1]]
        for selection in selections {
            do {
                _ = try await EngineService().exportSTEP(preview, solidIndices: selection, python: "/nonexistent/python", threads: 1)
                XCTFail("Invalid selections must be rejected before resolving a runtime or reading an artifact")
            } catch {
                XCTAssertEqual(error.localizedDescription, "Select at least one available part to export.")
            }
        }
    }
}
