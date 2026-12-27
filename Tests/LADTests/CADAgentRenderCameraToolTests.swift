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
        XCTAssertEqual(try XCTUnwrap(metadata["cameraDistance"] as? Double), expected.rig.distance, accuracy: 1e-10)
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
    func testASectionSaysWhenItsOverlapsAreNotMarked() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let cut: [String: Any] = ["point": [0, 0, 0], "normal": [1, 0, 0]]
        func tools(_ preview: PreviewMesh) throws -> CADAgentTools {
            try CADAgentTools(directory: root, python: "/missing/python", threads: 1, current: .bracket, currentPreview: preview,
                              engine: EngineService())
        }
        // Too many crossings to find their overlaps.
        let gratings = try tools(SectionTestParts.gratings().preview("/session/gratings"))
        var arguments: [String: Any] = ["view": "right", "sectionPlane": cut, "width": 320, "height": 256]
        let section = try await gratings.handle(name: "lad_render", arguments: arguments)
        XCTAssertNotNil(section.metadata["sectionPlane"])
        let report = try XCTUnwrap(section.metadata["sectionOverlaps"] as? String)
        XCTAssertTrue(report.contains("may still overlap"), report)
        arguments["solidIndices"] = [0]
        let alone = try await gratings.handle(name: "lad_render", arguments: arguments)
        XCTAssertNil(alone.metadata["sectionOverlaps"], "One part alone overlaps nothing.")
        arguments = ["view": "right", "width": 320, "height": 256]
        let whole = try await gratings.handle(name: "lad_render", arguments: arguments)
        XCTAssertNil(whole.metadata["sectionOverlaps"])

        let staged = try await gratings.handle(name: "lad_demonstrate", arguments: ["title": "Crossing", "steps": [
            ["caption": "Two gratings."], ["section": cut], ["section": "off"]]])
        let steps = try XCTUnwrap(staged.metadata["steps"] as? [[String: Any]])
        XCTAssertEqual(steps.map { $0["sectionOverlaps"] as? String }, [nil, report, nil])

        // Overlaps that are marked need no words.
        arguments["sectionPlane"] = cut
        let marked = try await tools(SectionTestParts.enclosure(120).parts.preview("/session/enclosure"))
            .handle(name: "lad_render", arguments: arguments)
        XCTAssertNotNil(marked.metadata["sectionPlane"])
        XCTAssertNil(marked.metadata["sectionOverlaps"])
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
    func testRequestViewScreenshotAndRenderReproduceTheUsersView() async throws {
        let parts = [PartNode(id: "base", name: "Base", solidIndices: [0]), PartNode(id: "lid", name: "Lid", solidIndices: [1])]
        var preview = twoBoxes()
        preview.parts = parts
        let revision = ProjectRevision(model: .bracket, preview: preview, parts: parts)
        let live = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let plane = try XCTUnwrap(CADSectionPlane(point: SIMD3(0, 0.5, 0), normal: SIMD3(0, 1, 0), cameraRight: SIMD3(1, 0, 0)))
        for projection in [ViewportProjectionMode.perspective, .isometric] {
            let root = try directory()
            defer { try? FileManager.default.removeItem(at: root) }
            live.update(mesh: preview, mode: .shaded, grid: false, command: nil, selectedSolids: [0], hiddenSolids: [1],
                        projection: projection, sectionEnabled: true)
            while live.isPreparingCaptureResources { try await Task.sleep(for: .milliseconds(5)) }
            try live.configureAgentView(named: "front", camera: CADAgentCamera(rollDegrees: 31, position: [9, -14, 7],
                                                                               target: [0.5, 0, 0]))
            live.configureAgentSection(plane)
            let seen = try await CADAgentRenderer.captureWithMetadata(view: live)
            let view = ProjectRequestView.capture(revisionID: revision.id, preview: preview, nodes: parts, selectedSolids: [0],
                selectedNodeIDs: [], selectedFeatures: [], hiddenSolids: [1], hiddenPartIDs: ["lid"],
                viewport: live.requestViewport())
            let tools = try CADAgentTools(directory: root, python: "/missing/python", threads: 1, current: .bracket,
                currentPreview: preview, engine: EngineService(), requestViews: [view],
                versions: ProjectVersionContext(revisions: [revision], selectedRevisionID: revision.id))
            let screenshot = try await tools.handle(name: "lad_screenshot", arguments: ["requestView": view.id.uuidString])
            XCTAssertEqual(screenshot.metadata["artifactID"] as? String, "current")
            XCTAssertEqual(screenshot.metadata["source"] as? String, "The user's viewport when the request was made")
            let report = try XCTUnwrap(screenshot.metadata["requestView"] as? [String: Any])
            XCTAssertEqual(report["id"] as? String, view.id.uuidString)
            XCTAssertEqual(Set(report["applied"] as? [String] ?? []), ["camera", "hiddenParts", "section", "selection"])
            XCTAssertNil(report["unmapped"])
            XCTAssertEqual(screenshot.metadata["hiddenSolidIndices"] as? [Int], [1])
            XCTAssertEqual(screenshot.metadata["selectedSolidIndices"] as? [Int], [0])
            let liveCamera = try XCTUnwrap(seen.metadata["cameraTransform"] as? [Double])
            let shownCamera = try XCTUnwrap(screenshot.metadata["cameraTransform"] as? [Double])
            for index in 0..<16 { XCTAssertEqual(shownCamera[index], liveCamera[index], accuracy: 1e-5, projection.rawValue) }
            let shownImage = try XCTUnwrap(screenshot.image?.data)
            let reproduced = try difference(seen.png, shownImage)

            let render = try await tools.handle(name: "lad_render",
                                                arguments: ["requestView": view.id.uuidString, "artifactID": "current"])
            XCTAssertLessThan(try difference(shownImage, try XCTUnwrap(render.image?.data)), 0.001,
                              "lad_render through the view draws the screenshot's image.")
            let whole = try await tools.handle(name: "lad_render", arguments: ["requestView": view.id.uuidString,
                "artifactID": "current", "omit": ["section", "hiddenParts", "selection"]])
            let wholeReport = try XCTUnwrap(whole.metadata["requestView"] as? [String: Any])
            XCTAssertEqual(wholeReport["applied"] as? [String], ["camera"])
            XCTAssertLessThan(reproduced, try difference(seen.png, try XCTUnwrap(whole.image?.data)) / 10,
                              "The screenshot must reproduce the user's view, \(projection).")
        }
    }

    @MainActor
    func testRequestViewSelectionHighlightsRenderOffscreen() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let face = CADFeatureID(kind: .face, solidIndex: 0, localIndex: 0)
        let edge = CADFeatureID(kind: .edge, solidIndex: 0, localIndex: 0)
        var preview = PreviewMesh(vertices: [[-10, -10, 0], [10, -10, 0], [10, 10, 0], [-10, 10, 0]],
                                  triangles: [[0, 1, 2], [0, 2, 3]], edges: [[-10, -10, 0, 10, -10, 0]],
                                  bounds: [-10, -10, 0, 10, 10, 0], volume: 1, area: 400, solids: 1, faces: 1,
                                  buildSeconds: 0, threads: 1, stepPath: "/session/request-view-highlights",
                                  triangleSolids: [0, 0], edgeSolids: [0])
        preview.topology = CADTopology(vertices: [],
            edges: [CADEdge(id: edge, type: "LINE", length: 20, polyline: [[-10, -10, 0], [10, -10, 0]])],
            faces: [CADFace(id: face, type: "PLANE", area: 400, center: [0, 0, 0], normal: [0, 0, 1])], parts: [])
        preview.triangleFaces = [0, 0]
        preview.edgeFeatures = [0]
        let revision = ProjectRevision(model: .bracket, preview: preview)
        let view = ProjectRequestView.capture(revisionID: revision.id, preview: preview, nodes: [], selectedSolids: [],
            selectedNodeIDs: [], selectedFeatures: [face, edge], viewport: ProjectRequestViewport(width: 320, height: 256,
            scale: 1, display: .edges, grid: false, orthographic: true, target: [0, 0, 0], yaw: -.pi / 2,
            elevation: .pi / 2 - 0.00001, roll: 0, distance: 40))
        let tools = try CADAgentTools(directory: root, python: "/missing/python", threads: 1, current: .bracket,
            currentPreview: preview, engine: EngineService(), requestViews: [view],
            versions: ProjectVersionContext(revisions: [revision], selectedRevisionID: revision.id))
        let shown = try await tools.handle(name: "lad_screenshot", arguments: ["requestView": view.id.uuidString])
        let features = try XCTUnwrap(shown.metadata["selectedFeatures"] as? [[String: Any]])
        XCTAssertEqual(features.compactMap { $0["id"] as? String }, [face.id, edge.id])
        let plain = try await tools.handle(name: "lad_render", arguments: ["requestView": view.id.uuidString,
            "artifactID": "current", "omit": ["selection"]])
        XCTAssertGreaterThan(try difference(try XCTUnwrap(shown.image?.data), try XCTUnwrap(plain.image?.data)), 0.001,
                             "The selected face and edge must be highlighted.")
    }

    @MainActor
    func testRequestViewMapsPartsAndJointsToOtherGeometryAndReportsTheRest() async throws {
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
        preview.assemblyPose = try motion.solve(parts: parts)
        // The user looked at an older version with other geometry.
        let older = ProjectRevision(model: ModelSpec(title: "Older", summary: "", units: "mm", script: "result = None"),
                                    parts: parts)
        let feature = CADFeatureID(kind: .face, solidIndex: 1, localIndex: 4)
        var view = ProjectRequestView(revisionID: older.id, jointPositions: ["slide": -1, "gone": 3],
                                      hiddenSolids: [1, 2], hiddenPartIDs: ["lid", "gone"])
        view.parts = [ProjectSelectedPart(partID: "lid", name: "Lid", path: ["Lid"], solidIndex: 1)]
        view.features = [ProjectSelectedFeature(id: feature, partID: "lid", partName: "Lid", partPath: ["Lid"])]
        let tools = try CADAgentTools(directory: root, python: "/missing/python", threads: 1, current: .bracket,
            currentPreview: preview, engine: EngineService(), requestViews: [view],
            versions: ProjectVersionContext(revisions: [older], selectedRevisionID: nil))
        let render = try await tools.handle(name: "lad_render", arguments: ["requestView": view.id.uuidString,
            "artifactID": "current", "width": 320, "height": 256])
        let report = try XCTUnwrap(render.metadata["requestView"] as? [String: Any])
        XCTAssertEqual(Set(report["applied"] as? [String] ?? []), ["hiddenParts", "pose", "selection"])
        let unmapped = try XCTUnwrap(report["unmapped"] as? [String: [String]])
        XCTAssertEqual(unmapped, ["hiddenParts": ["gone"], "features": [feature.id], "joints": ["gone"]])
        XCTAssertEqual(render.metadata["hiddenSolidIndices"] as? [Int], [1])
        XCTAssertEqual(render.metadata["selectedSolidIndices"] as? [Int], [1])
        XCTAssertEqual((render.metadata["jointPositions"] as? [String: Double])?["slide"], -1)
    }

    @MainActor
    func testRequestViewArgumentsAndExternalLiveCapture() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let preview = twoBoxes()
        let revision = ProjectRevision(model: .bracket, preview: preview)
        let view = ProjectRequestView(revisionID: revision.id)
        let versions = ProjectVersionContext(revisions: [revision], selectedRevisionID: revision.id)
        let tools = try CADAgentTools(directory: root, python: "/missing/python", threads: 1, current: .bracket,
            currentPreview: preview, engine: EngineService(), requestViews: [view], versions: versions)
        let failures: [(String, [String: Any], String)] = [
            ("lad_screenshot", [:], view.id.uuidString),
            ("lad_screenshot", ["requestView": UUID().uuidString], "not available"),
            ("lad_render", ["requestView": view.id.uuidString], "artifactID"),
            ("lad_render", ["artifactID": "current", "omit": ["camera"]], "omit"),
            ("lad_render", ["requestView": view.id.uuidString, "artifactID": "current", "omit": ["colors"]], "omit")
        ]
        for (tool, arguments, expected) in failures {
            do {
                _ = try await tools.handle(name: tool, arguments: arguments)
                XCTFail("\(tool) accepted \(arguments)")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(expected), error.localizedDescription)
            }
        }

        // An external task's screenshot records the bound window's view now.
        let external = root.appendingPathComponent("external")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        let now = ProjectRequestView(revisionID: revision.id, capturedAt: Date(timeIntervalSinceReferenceDate: 805_000_000.9998), hiddenSolids: [1])
        let live = try CADAgentTools(directory: external, python: "/missing/python", threads: 1, current: .bracket,
            currentPreview: preview, engine: EngineService(), liveView: { (now, nil) }, versions: versions)
        let screenshot = try await live.handle(name: "lad_screenshot", arguments: [:])
        XCTAssertEqual(screenshot.metadata["source"] as? String, "The user's viewport now")
        let report = try XCTUnwrap(screenshot.metadata["requestView"] as? [String: Any])
        XCTAssertEqual(report["id"] as? String, now.id.uuidString)
        XCTAssertEqual(report["capturedAt"] as? String, "2026-07-06T03:06:40Z", "Written as in the view's file.")
        let render = try await live.handle(name: "lad_render", arguments: ["requestView": now.id.uuidString, "artifactID": "current"])
        XCTAssertEqual(render.metadata["hiddenSolidIndices"] as? [Int], [1])
    }

    @MainActor
    func testScreenshotBuildsAnOlderVersionsPrintingVersionAsTheUserSawIt() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to build a request view's version and printing version.")
        }
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let older = ProjectRevision(model: ModelSpec(title: "Plate", summary: "A plate with a printing tab.", units: "mm", script: """
        plate = cq.Workplane("XY").box(40, 20, 6).val()
        if lad.print:
            plate = plate.fuse(cq.Solid.makeBox(4, 4, 1, cq.Vector(-2, -2, 3))).clean()
        result = plate
        """))
        let view = ProjectRequestView(revisionID: older.id, printVersion: true,
            viewport: ProjectRequestViewport(width: 320, height: 256, scale: 1, display: .shaded, grid: false,
                orthographic: false, target: [0, 0, 0], yaw: -0.8, elevation: 0.6, roll: 0, distance: 90))
        let tools = try CADAgentTools(directory: root, python: EngineService.defaultPython, threads: 2, current: .bracket,
            currentPreview: nil, engine: EngineService(), requestViews: [view],
            versions: ProjectVersionContext(revisions: [older], selectedRevisionID: nil))
        let screenshot = try await tools.handle(name: "lad_screenshot", arguments: ["requestView": view.id.uuidString])
        XCTAssertNotEqual(screenshot.metadata["artifactID"] as? String, "current")
        XCTAssertEqual(screenshot.metadata["asBuilt"] as? Bool, true)
        XCTAssertEqual((screenshot.metadata["requestView"] as? [String: Any])?["applied"] as? [String], ["camera", "pose"])
        XCTAssertNotNil(screenshot.image)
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
