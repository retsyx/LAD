import AppKit
import XCTest
@testable import LAD

final class CADAgentRenderCameraToolTests: XCTestCase {
    @MainActor
    func testInvalidCameraArgumentsFailBeforeAnyBuildOrImage() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let tools = try CADAgentTools(directory: root, python: "/missing/python", threads: 1, current: nil,
            currentPreview: nil, engine: EngineService())
        let invalid: [[String: Any]] = [
            ["zoom": true], ["zoom": 0], ["zoom": -2], ["zoom": "2"], ["zoom": Double.infinity],
            ["yawDegrees": false], ["elevationDegrees": 91], ["rollDegrees": Double.nan],
            ["cameraPosition": [1, 2]], ["cameraTarget": [1, 2, 3, 4]],
            ["cameraPosition": [true, 1, 2]], ["cameraTarget": [0, Double.infinity, 0]],
            ["cameraPosition": [1, 2, 3], "yawDegrees": 12],
            ["cameraPosition": [1, 2, 3], "cameraTarget": [1, 2, 3]]
        ]
        for input in invalid {
            do { _ = try await tools.handle(name: "lad_render", arguments: input); XCTFail("Invalid camera was accepted: \(input)") }
            catch {
                XCTAssertTrue(error.localizedDescription.lowercased().contains("camera"))
                XCTAssertFalse(error.localizedDescription.contains("Python"), "Validation must precede CAD work.")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("renders").path))
    }

    @MainActor
    func testToolReturnsActualCustomPoseAndExactObservedImage() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let tools = try CADAgentTools(directory: root, python: "/missing/python", threads: 1,
            current: .bracket, currentPreview: box(), engine: EngineService())
        let arguments: [String: Any] = ["view": "front", "projection": "perspective", "yawDegrees": 23.5,
            "elevationDegrees": 31.25, "rollDegrees": 17.0, "zoom": 1.4, "width": 320, "height": 256]
        let result = try await tools.handle(name: "lad_render", arguments: arguments)
        let metadata = try content(result)
        XCTAssertEqual(metadata["customCamera"] as? Bool, true)
        XCTAssertEqual(metadata["view"] as? String, "front", "The preset remains the base view.")
        XCTAssertEqual(metadata["zoom"] as? Double, 1.4)
        let requested = try XCTUnwrap(metadata["cameraParameters"] as? [String: Any])
        XCTAssertEqual(requested["yawDegrees"] as? Double, 23.5)
        let expected = try CADAgentCamera(yawDegrees: 23.5, elevationDegrees: 31.25, rollDegrees: 17, zoom: 1.4)
            .resolved(view: "front", bounds: box().bounds, width: 320, height: 256, orthographic: false)
        let position = try XCTUnwrap(metadata["cameraPosition"] as? [Double])
        for axis in 0..<3 { XCTAssertEqual(position[axis], expected.position[axis], accuracy: 0.00001) }
        XCTAssertEqual(try XCTUnwrap(metadata["cameraDistance"] as? Double), expected.distance, accuracy: 1e-10)
        XCTAssertEqual(metadata["cameraTarget"] as? [Double], [0, 0, 0])
        let path = try XCTUnwrap(metadata["path"] as? String)
        let png = try Data(contentsOf: URL(fileURLWithPath: path))
        XCTAssertEqual(result.image?.data, png)
        XCTAssertEqual(result.image?.path, path)
        XCTAssertEqual(try XCTUnwrap(NSBitmapImageRep(data: png)).pixelsWide, 320)
        XCTAssertEqual(metadata["byteCount"] as? Int, png.count)
    }

    @MainActor
    func testInvalidSectionPlaneFailsBeforeAnyBuildOrImage() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let tools = try CADAgentTools(directory: root, python: "/missing/python", threads: 1,
            current: nil, currentPreview: nil, engine: EngineService())
        let invalid: [Any] = [
            true,
            ["normal": [1, 0, 0]],
            ["point": [0, 0, 0]],
            ["point": [0, 0], "normal": [1, 0, 0]],
            ["point": [0, Double.infinity, 0], "normal": [1, 0, 0]],
            ["point": [1_000_001, 0, 0], "normal": [1, 0, 0]],
            ["point": [0, 0, 0], "normal": [true, 0, 0]],
            ["point": [0, 0, 0], "normal": [Double.nan, 0, 0]],
            ["point": [0, 0, 0], "normal": [0, 0, 0]]
        ]
        for plane in invalid {
            do {
                _ = try await tools.handle(name: "lad_render", arguments: ["sectionPlane": plane])
                XCTFail("Invalid section plane was accepted: \(plane)")
            } catch {
                XCTAssertTrue(error.localizedDescription.localizedCaseInsensitiveContains("section"), error.localizedDescription)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("renders").path))
    }

    @MainActor
    func testToolRendersOnlyTheRequestedSectionInBothProjections() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let preview = box()
        let tools = try CADAgentTools(directory: root, python: "/missing/python", threads: 1,
            current: .bracket, currentPreview: preview, engine: EngineService())
        for projection in ["perspective", "isometric"] {
            var arguments: [String: Any] = [
                "view": "top", "projection": projection, "display": "shaded", "width": 320, "height": 256
            ]
            arguments["sectionPlane"] = ["point": [1.25, 0, 0], "normal": [3, 0, 0]]
            let section = try await tools.handle(name: "lad_render", arguments: arguments)
            let plane = try XCTUnwrap(section.metadata["sectionPlane"] as? [String: Any])
            XCTAssertEqual(plane["point"] as? [Double], [1.25, 0, 0])
            XCTAssertEqual(plane["normal"] as? [Double], [1, 0, 0])

            arguments.removeValue(forKey: "sectionPlane")
            let whole = try await tools.handle(name: "lad_render", arguments: arguments)
            XCTAssertNil(whole.metadata["sectionPlane"])
            XCTAssertEqual(section.metadata["cameraPosition"] as? [Double], whole.metadata["cameraPosition"] as? [Double])

            let rig = try CADAgentCamera().resolved(view: "top", bounds: preview.bounds, width: 320, height: 256,
                                                    orthographic: projection == "isometric").rig
            let retained = rig.project(SIMD3(0.65, 0, 1), width: 320, height: 256)
            let removed = rig.project(SIMD3(2.25, 0, 1), width: 320, height: 256)
            let sectionPNG = try XCTUnwrap(section.image?.data)
            let wholePNG = try XCTUnwrap(whole.image?.data)
            let sectionImage = try XCTUnwrap(NSBitmapImageRep(data: sectionPNG))
            let wholeImage = try XCTUnwrap(NSBitmapImageRep(data: wholePNG))
            let background = SIMD2<Double>(4, 4)
            let sectionBackground = try red(sectionImage, at: background)
            let wholeBackground = try red(wholeImage, at: background)
            XCTAssertGreaterThan(abs(try red(wholeImage, at: retained) - wholeBackground), 0.1, projection)
            XCTAssertGreaterThan(abs(try red(wholeImage, at: removed) - wholeBackground), 0.1, projection)
            XCTAssertGreaterThan(abs(try red(sectionImage, at: retained) - sectionBackground), 0.1, projection)
            XCTAssertEqual(try red(sectionImage, at: removed), sectionBackground, accuracy: 0.02, projection)
        }
    }

    @MainActor
    func testScreenshotRenderArgumentsReproduceTheLiveViewThroughRender() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let preview = twoBoxes()
        let revision = ProjectRevision(model: .bracket, preview: preview)
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let tools = try CADAgentTools(directory: root, python: "/missing/python", threads: 1,
            current: .bracket, currentPreview: preview, engine: EngineService(), viewport: view,
            versions: ProjectVersionContext(revisions: [revision], selectedRevisionID: revision.id))
        let plane = try XCTUnwrap(CADSectionPlane(point: SIMD3(0, 0.5, 0), normal: SIMD3(0, 1, 0),
                                                  cameraRight: SIMD3(1, 0, 0)))
        for projection in [ViewportProjectionMode.perspective, .isometric] {
            view.update(mesh: preview, mode: .shaded, grid: false, command: nil, selectedSolids: [], hiddenSolids: [1],
                        projection: projection, captureContext: ViewportCaptureContext(revisionID: revision.id),
                        sectionEnabled: true)
            while view.isPreparingCaptureResources { try await Task.sleep(for: .milliseconds(5)) }
            try view.configureAgentView(named: "front", camera: CADAgentCamera(rollDegrees: 31, position: [9, -14, 7],
                                                                               target: [0.5, 0, 0]))
            view.configureAgentSection(plane)
            let screenshot = try await tools.handle(name: "lad_screenshot", arguments: [:])
            XCTAssertEqual(screenshot.metadata["artifactID"] as? String, "current")
            XCTAssertEqual(screenshot.metadata["revisionID"] as? String, revision.id.uuidString)
            var arguments = try XCTUnwrap(screenshot.metadata["renderArguments"] as? [String: Any])
            XCTAssertEqual(arguments["solidIndices"] as? [Int], [0])
            XCTAssertEqual(arguments["width"] as? Int, 400)
            XCTAssertEqual(arguments["height"] as? Int, 300)
            arguments["artifactID"] = "current"
            // The agent reads them as JSON.
            let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: arguments))
                as? [String: Any])
            let render = try await tools.handle(name: "lad_render", arguments: sent)
            let live = try XCTUnwrap(screenshot.metadata["cameraTransform"] as? [Double])
            let rendered = try XCTUnwrap(render.metadata["cameraTransform"] as? [Double])
            for index in 0..<16 { XCTAssertEqual(rendered[index], live[index], accuracy: 1e-5, projection.rawValue) }
            XCTAssertEqual(try XCTUnwrap(render.metadata["orthographicScale"] as? Double),
                           try XCTUnwrap(screenshot.metadata["orthographicScale"] as? Double), accuracy: 1e-5)
            XCTAssertEqual(render.metadata["usesOrthographicProjection"] as? Bool, projection == .isometric)
            let liveImage = try XCTUnwrap(screenshot.image?.data)
            let reproduced = try difference(liveImage, try XCTUnwrap(render.image?.data))
            var whole = sent
            whole.removeValue(forKey: "solidIndices")
            whole.removeValue(forKey: "sectionPlane")
            let wholeRender = try await tools.handle(name: "lad_render", arguments: whole)
            let unlike = try difference(liveImage, try XCTUnwrap(wholeRender.image?.data))
            XCTAssertLessThan(reproduced, unlike / 10, "The render must reproduce the live view, \(projection).")
        }

        // Another version, or the printing version, is not the current artifact.
        for context in [ViewportCaptureContext(revisionID: UUID()),
                        ViewportCaptureContext(revisionID: revision.id, printVersion: true)] {
            view.update(mesh: preview, mode: .shaded, grid: false, command: nil, selectedSolids: [], hiddenSolids: [],
                        captureContext: context)
            let screenshot = try await tools.handle(name: "lad_screenshot", arguments: [:])
            XCTAssertNil(screenshot.metadata["artifactID"])
            XCTAssertNotNil(screenshot.metadata["renderArguments"])
        }
    }

    @MainActor
    func testAsBuiltRenderKeepsPartsWhereTheProgramBuiltThem() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let parts = [PartNode(id: "base", name: "Base", solidIndices: [0]), PartNode(id: "lid", name: "Lid", solidIndices: [1])]
        let motion = AssemblyMotion(grounded: ["base"], connectors: [
            .init(id: "a", part: "base", origin: [0, 0, 0], xAxis: [0, 1, 0], zAxis: [1, 0, 0]),
            .init(id: "b", part: "lid", origin: [0, 0, 0], xAxis: [0, 1, 0], zAxis: [1, 0, 0])], joints: [
                .init(id: "slide", name: "Travel", type: .slider, parent: "a", child: "b", limits: [-5, 5])])
        var preview = twoBoxes()
        preview.parts = parts
        preview.assemblyMotion = motion
        preview.assemblyPose = try motion.solve(parts: parts, positions: ["slide": 2])
        let tools = try CADAgentTools(directory: root, python: "/missing/python", threads: 1,
            current: .bracket, currentPreview: preview, engine: EngineService())
        let arguments: [String: Any] = ["view": "top", "display": "shaded", "width": 320, "height": 256]
        let posed = try await tools.handle(name: "lad_render", arguments: arguments)
        XCTAssertEqual((posed.metadata["solidTransforms"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual(posed.metadata["jointPositions"] as? [String: Double], ["slide": 2])
        var request = arguments
        request["asBuilt"] = true
        let built = try await tools.handle(name: "lad_render", arguments: request)
        XCTAssertEqual((built.metadata["solidTransforms"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual(built.metadata["asBuilt"] as? Bool, true)
        XCTAssertNil(built.metadata["jointPositions"])
        XCTAssertNotEqual(built.image?.data, posed.image?.data, "The posed part must move back where it was built.")
        for conflict in [["jointPositions": ["slide": 1]], ["printLayout": true]] as [[String: Any]] {
            do {
                _ = try await tools.handle(name: "lad_render", arguments: request.merging(conflict) { $1 })
                XCTFail("asBuilt was combined with \(conflict)")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("asBuilt"), error.localizedDescription)
            }
        }
    }

    @MainActor
    func testRequestScreenshotKeepsTheViewWhenTheRequestWasMade() async throws {
        let preview = twoBoxes()
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.update(mesh: preview, mode: .shaded, grid: false, command: ViewportCommand(.front), selectedSolids: [],
                    hiddenSolids: [1], captureContext: ViewportCaptureContext())
        while view.isPreparingCaptureResources { try await Task.sleep(for: .milliseconds(5)) }
        let capture = CADAgentRenderer.capture(view: view)
        let request = try await capture.value
        view.update(mesh: preview, mode: .edges, grid: true, command: ViewportCommand(.top), selectedSolids: [],
                    hiddenSolids: [], captureContext: ViewportCaptureContext())
        for (source, expected) in [(CADAgentScreenshotSource.request(capture), "LAD viewport when the user made this request"),
                                   (.request(nil), "LAD offscreen fallback; no viewport was captured when the user made this request")] {
            let root = try directory()
            defer { try? FileManager.default.removeItem(at: root) }
            let tools = try CADAgentTools(directory: root, python: "/missing/python", threads: 1, current: .bracket,
                currentPreview: preview, engine: EngineService(), viewport: view, screenshot: source)
            let screenshot = try await tools.handle(name: "lad_screenshot", arguments: [:])
            XCTAssertEqual(screenshot.metadata["source"] as? String, expected)
            guard case .request(.some) = source else { continue }
            XCTAssertEqual(screenshot.image?.data, request.png)
            XCTAssertEqual(screenshot.metadata["hiddenSolidIndices"] as? [Int], [1])
            XCTAssertEqual(screenshot.metadata["display"] as? String, "shaded")
            XCTAssertNotNil(screenshot.metadata["capturedAt"] as? String)
        }
    }

    /// The mean absolute difference of two equally sized images' sRGB channels.
    private func difference(_ first: Data, _ second: Data) throws -> Double {
        let a = try XCTUnwrap(NSBitmapImageRep(data: first)), b = try XCTUnwrap(NSBitmapImageRep(data: second))
        XCTAssertEqual(a.pixelsWide, b.pixelsWide)
        XCTAssertEqual(a.pixelsHigh, b.pixelsHigh)
        var total = 0.0, count = 0.0
        for y in stride(from: 0, to: min(a.pixelsHigh, b.pixelsHigh), by: 2) {
            for x in stride(from: 0, to: min(a.pixelsWide, b.pixelsWide), by: 2) {
                let p = try XCTUnwrap(a.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                let q = try XCTUnwrap(b.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                total += abs(p.redComponent - q.redComponent) + abs(p.greenComponent - q.greenComponent)
                    + abs(p.blueComponent - q.blueComponent)
                count += 3
            }
        }
        return total / count
    }

    private func twoBoxes() -> PreviewMesh {
        func box(_ x: Double) -> [[Double]] {
            [[x-2,-2,-1],[x,-2,-1],[x,2,-1],[x-2,2,-1],[x-2,-2,1],[x,-2,1],[x,2,1],[x-2,2,1]]
        }
        let faces = [[0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]]
        return PreviewMesh(vertices: box(-1) + box(3), triangles: faces + faces.map { $0.map { $0 + 8 } },
            edges: [], bounds: [-3,-2,-1,3,2,1], volume: 64, area: 112, solids: 2, faces: 12,
            buildSeconds: 0, threads: 1, stepPath: "/session/screenshot-two-boxes",
            triangleSolids: Array(repeating: 0, count: 12) + Array(repeating: 1, count: 12))
    }

    private func red(_ image: NSBitmapImageRep, at point: SIMD2<Double>) throws -> CGFloat {
        let x = Int(point.x.rounded()), y = image.pixelsHigh - Int(point.y.rounded())
        return try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)).redComponent
    }

    private func content(_ result: CADAgentToolResult) throws -> [String: Any] {
        result.metadata
    }

    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-render-camera-tool-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func box() -> PreviewMesh {
        PreviewMesh(vertices: [[-3,-2,-1],[3,-2,-1],[3,2,-1],[-3,2,-1],[-3,-2,1],[3,-2,1],[3,2,1],[-3,2,1]],
            triangles: [[0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]],
            edges: [], bounds: [-3,-2,-1,3,2,1], volume: 48, area: 88, solids: 1, faces: 6,
            buildSeconds: 0, threads: 1, stepPath: "/session/custom-camera-box")
    }
}
