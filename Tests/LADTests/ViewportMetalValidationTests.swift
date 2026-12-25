import Foundation
import Metal
import XCTest
@testable import LAD

/// Metal draws many invalid passes as intended, on one Mac or in one version.
/// Its validation names them, but only in a process that starts with it.
final class ViewportMetalValidationTests: XCTestCase {
    private static let validates = "LAD_VALIDATES_METAL"

    /// Draws every display with every kind of highlight, partly transparent
    /// parts, a section and overlapping parts, in a process where Metal
    /// checks LAD's calls and shaders. The test runs itself in that process.
    @MainActor
    func testEveryKindOfFrameIsValidMetal() async throws {
        if ProcessInfo.processInfo.environment[Self.validates] != nil { return try await drawEveryKindOfFrame() }
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal is required to validate its use.") }
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("validation.log")
        XCTAssertTrue(FileManager.default.createFile(atPath: log.path, contents: nil))
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["-XCTest", "LADTests.ViewportMetalValidationTests/testEveryKindOfFrameIsValidMetal",
                             Bundle(for: Self.self).bundlePath]
        // Errors are logged instead of ending the process, so that all of them show.
        var checks = [Self.validates: "1", "MTL_DEBUG_LAYER": "1", "MTL_DEBUG_LAYER_ERROR_MODE": "nslog"]
        // The graphics device of a virtual machine may not be able to check shaders.
        let checksShaders = !Self.isVirtualMachine
        if checksShaders { checks.merge(["MTL_SHADER_VALIDATION": "1", "MTL_SHADER_VALIDATION_REPORT_TO_STDERR": "1"]) { $1 } }
        process.environment = ProcessInfo.processInfo.environment.merging(checks) { $1 }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = try FileHandle(forWritingTo: log)
        let ended = expectation(description: "The process has ended.")
        process.terminationHandler = { _ in ended.fulfill() }
        try process.run()
        await fulfillment(of: [ended], timeout: 120)
        if process.isRunning { process.terminate() }
        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(process.terminationReason, .exit)
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertTrue(lines.contains { $0.hasSuffix("Metal API Validation Enabled") }, "Metal must check the calls.")
        XCTAssertEqual(lines.contains { $0.hasSuffix("Metal GPU Validation Enabled") }, checksShaders, "Metal must check the shaders.")
        XCTAssertTrue(lines.contains(Self.finished), "Every frame must have been drawn.")
        // Each error starts with one of two titles; the line after it says what is wrong.
        let errors = lines.indices.filter { index in
            lines[index].contains("Invalid Metal usage")
                || lines[index].contains(" Validation") && !lines[index].hasSuffix("Validation Enabled")
        }.map { index in
            (lines[index].components(separatedBy: "] ").last ?? "") + ": " + lines.dropFirst(index + 1).prefix(1).joined()
        }
        XCTAssertEqual(Set(errors), [])
    }

    private static let finished = "LAD drew every kind of frame."

    private static var isVirtualMachine: Bool {
        var value: Int32 = 0, size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.hv_vmm_present", &value, &size, nil, 0) == 0 && value != 0
    }

    @MainActor
    private func drawEveryKindOfFrame() async throws {
        let mesh = overlappingBoxes()
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 480, height: 360))
        view.preparesRendererResources = false
        func feature(_ kind: CADFeatureKind, _ index: Int, solid: Int) -> CADFeatureID {
            CADFeatureID(kind: kind, solidIndex: solid, localIndex: index)
        }
        let agent = CADAgentHighlight(groups: [.init(solids: [2], features: [feature(.edge, 0, solid: 1), feature(.face, 1, solid: 0)])])
        // Nothing, one small highlight, and a large with a small one, each
        // through the same passes as the frame before it.
        let highlights: [(parts: Set<Int>, features: [CADFeatureID], agent: CADAgentHighlight)] = [
            ([], [], .init()), ([], [feature(.edge, 0, solid: 2)], .init()), ([], [], agent),
            ([0], [feature(.face, 1, solid: 2), feature(.edge, 0, solid: 1), feature(.vertex, 0, solid: 0)], agent)
        ]
        let passes = try CADViewportPasses(device: try XCTUnwrap(MTLCreateSystemDefaultDevice()))
        let plane = try XCTUnwrap(CADSectionPlane(point: SIMD3(0, 0, 0), normal: SIMD3(0, -1, 0), cameraRight: SIMD3(1, 0, 0)))
        for mode in ViewportDisplayMode.allCases {
            for alpha in [1, 0.4] {
                for (parts, features, agent) in highlights {
                    for sectioned in [false, true] {
                        view.update(mesh: mesh, mode: mode, grid: true, command: nil, selectedSolids: parts, hiddenSolids: [],
                                    solidColors: [0: PartColor(red: 0.8, green: 0.2, blue: 0.2, alpha: alpha)],
                                    selectedFeatures: features, agentHighlight: agent, sectionEnabled: sectioned)
                        try view.configureAgentView(named: "isometric")
                        if sectioned { view.configureAgentSection(plane) }
                        let prepared = try await view.waitForCaptureResources(until: .now + .seconds(20))
                        XCTAssertTrue(prepared && view.hasRenderableGeometry)
                        let capture = try CADViewportCapture(view: view, width: 480, height: 360)
                        XCTAssertEqual(capture.frame.hasUserHighlights, !parts.isEmpty || !features.isEmpty)
                        XCTAssertEqual(capture.frame.hasAgentHighlights, agent != .init())
                        XCTAssertEqual(capture.frame.partialOpacity, alpha < 1 && (mode == .shaded || mode == .edges))
                        _ = try CADViewportCapture.image(of: capture.frame, source: capture.source, passes: passes)
                    }
                }
            }
        }
        FileHandle.standardError.write(Data("\(Self.finished)\n".utf8))
    }

    /// Three boxes with topology: a large one, one that overlaps it, and a small one apart.
    private func overlappingBoxes() -> PreviewMesh {
        let boxes: [(low: SIMD3<Double>, high: SIMD3<Double>)] = [
            (SIMD3(-4, -3, -2), SIMD3(2, 3, 2)), (SIMD3(1, -1, -1), SIMD3(4, 1, 1)), (SIMD3(5, 2, 1), SIMD3(5.5, 2.5, 1.5))
        ]
        let triangles = [[0, 2, 1], [0, 3, 2], [4, 5, 6], [4, 6, 7], [0, 1, 5], [0, 5, 4],
                         [1, 2, 6], [1, 6, 5], [2, 3, 7], [2, 7, 6], [3, 0, 4], [3, 4, 7]]
        let normals: [[Double]] = [[0, 0, -1], [0, 0, 1], [0, -1, 0], [1, 0, 0], [0, 1, 0], [-1, 0, 0]]
        var vertices = [[Double]](), edges = [[Double]]()
        var topology = CADTopology(vertices: [], edges: [], faces: [], parts: [])
        for (solid, box) in boxes.enumerated() {
            let (a, b) = (box.low, box.high), center = (a + b) / 2, size = b - a
            let corners = [[a.x, a.y, a.z], [b.x, a.y, a.z], [b.x, b.y, a.z], [a.x, b.y, a.z],
                           [a.x, a.y, b.z], [b.x, a.y, b.z], [b.x, b.y, b.z], [a.x, b.y, b.z]]
            vertices += corners
            edges.append(corners[4] + corners[5])
            topology.edges.append(CADEdge(id: CADFeatureID(kind: .edge, solidIndex: solid, localIndex: 0), type: "LINE",
                                          length: size.x, polyline: [corners[4], corners[5]]))
            topology.vertices.append(CADVertex(id: CADFeatureID(kind: .vertex, solidIndex: solid, localIndex: 0), position: corners[6]))
            for (index, normal) in normals.enumerated() {
                let place = center + SIMD3(normal[0], normal[1], normal[2]) * size / 2
                topology.faces.append(CADFace(id: CADFeatureID(kind: .face, solidIndex: solid, localIndex: index), type: "PLANE",
                                              area: 1, center: [place.x, place.y, place.z], normal: normal))
            }
            topology.parts.append(CADPart(solidIndex: solid, area: 1, volume: 1, bounds: [a.x, a.y, a.z, b.x, b.y, b.z],
                                          centroid: [center.x, center.y, center.z]))
        }
        var mesh = PreviewMesh(vertices: vertices, triangles: (0..<3).flatMap { solid in triangles.map { $0.map { $0 + solid * 8 } } },
                               edges: edges, bounds: [-4, -3, -2, 5.5, 3, 2], volume: 1, area: 1, solids: 3, faces: 18,
                               buildSeconds: 0, threads: 1, stepPath: "/tmp/viewport-metal-validation.step",
                               triangleSolids: (0..<36).map { $0 / 12 }, edgeSolids: [0, 1, 2])
        mesh.topology = topology
        mesh.triangleFaces = (0..<36).map { $0 / 2 }
        return mesh
    }
}
