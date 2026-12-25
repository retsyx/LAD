import AppKit
import Foundation
import XCTest
@testable import LAD

final class CADAgentToolsTests: XCTestCase {
    func testWorkspaceRejectsTraversalLinksAndKeepsAtomicWritesInsideItsRoot() throws {
        let root = temporary(), outside = temporary()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        let workspace = try CADAgentWorkspace(directory: root)
        let original = outside.appendingPathComponent("original.txt")
        try Data("unchanged".utf8).write(to: original)
        XCTAssertThrowsError(try workspace.url("../escape.txt"))
        XCTAssertThrowsError(try workspace.read(original.path, maximumBytes: 100))
        XCTAssertThrowsError(try workspace.url("bad\0path"))
        let symlink = root.appendingPathComponent("symlink.txt")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: original)
        XCTAssertThrowsError(try workspace.read("symlink.txt", maximumBytes: 100))
        let hardlink = root.appendingPathComponent("hardlink.txt")
        try FileManager.default.linkItem(at: original, to: hardlink)
        XCTAssertThrowsError(try workspace.read("hardlink.txt", maximumBytes: 100))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linked"), withDestinationURL: outside)
        XCTAssertThrowsError(try workspace.write(Data("unsafe".utf8), path: "linked/changed.txt"))
        // Atomic output replaces a workspace link itself; it never follows the
        // link into the external source and changes its bytes.
        _ = try workspace.write(Data("workspace output".utf8), path: "symlink.txt")
        XCTAssertEqual(try Data(contentsOf: original), Data("unchanged".utf8))
        XCTAssertEqual(try workspace.read("symlink.txt", maximumBytes: 100), Data("workspace output".utf8))
        let nested = try workspace.write(Data("nested".utf8), path: "artifacts/a/metadata.txt")
        XCTAssertTrue(nested.path.hasPrefix(workspace.root.path + "/"))
        XCTAssertEqual(try workspace.read(nested.path, maximumBytes: 100), Data("nested".utf8))
        _ = try workspace.write(Data(), path: "requirements.txt")
        XCTAssertThrowsError(try workspace.read("requirements.txt", maximumBytes: 100))
        XCTAssertEqual(try workspace.read("requirements.txt", maximumBytes: 100, allowEmpty: true), Data())
    }

    @MainActor
    func testADeliveredBuildKeepsItsProgramAndInputsWithTheResponsesDescription() throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let native = root.appendingPathComponent("model.brep")
        try Data("DBRep_DrawableShape\n".utf8).write(to: native)
        let input = CADInputAsset(id: "input", name: "input.obj", format: "obj", data: Data("source".utf8))
        let model = ModelSpec(title: "Current", summary: "Current shape", units: "mm", script: "result=imported_assets['input']", inputAssets: [input])
        let preview = PreviewMesh(vertices: [], triangles: [], edges: [], bounds: [0,0,0,1,1,1], volume: 1,
                                  area: 6, solids: 1, faces: 6, buildSeconds: 0, threads: 1,
                                  stepPath: root.appendingPathComponent("model.step").path, brepPath: native.path)
        let tools = try CADAgentTools(directory: root, python: "/missing/python", threads: 1, current: model,
                                      currentPreview: preview, engine: EngineService())
        let delivered = try tools.deliveredCandidate(artifactID: "current", title: "Renamed", summary: "New prose",
                                                     reorganizePartIDs: ["lid"])
        XCTAssertEqual(delivered.model.script, model.script)
        XCTAssertEqual(delivered.model.inputAssets, [input])
        XCTAssertEqual(delivered.model.title, "Renamed")
        XCTAssertEqual(delivered.model.summary, "New prose")
        XCTAssertEqual(delivered.model.reorganizePartIDs, ["lid"])
        XCTAssertEqual(delivered.preview?.brepPath, native.path)
        XCTAssertThrowsError(try tools.deliveredCandidate(artifactID: "never-built", title: "Renamed", summary: "New prose",
                                                          reorganizePartIDs: nil))
        XCTAssertThrowsError(try tools.deliveredCandidate(artifactID: "current", title: "", summary: "New prose",
                                                          reorganizePartIDs: nil), "The response's description is validated.")
        try FileManager.default.removeItem(at: native)
        let evicted = try tools.deliveredCandidate(artifactID: "current", title: "Renamed", summary: "New prose",
                                                   reorganizePartIDs: nil)
        XCTAssertNil(evicted.preview, "The caller builds a delivered program again when its display cache was evicted.")
        XCTAssertEqual(evicted.model.script, model.script)
    }

    @MainActor
    func testToolArgumentsFailBeforeRuntimeAndFinalReuseRequiresMatchingConstruction() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let native = root.appendingPathComponent("model.brep")
        try Data("DBRep_DrawableShape\n".utf8).write(to: native)
        let first = CADInputAsset(id: "input", name: "input.obj", format: "obj", data: Data("source".utf8))
        let model = ModelSpec(title: "Current", summary: "Current shape", units: "mm", script: "result=imported_assets['input']", inputAssets: [first])
        let preview = PreviewMesh(vertices: [], triangles: [], edges: [], bounds: [0,0,0,1,1,1], volume: 1,
                                  area: 6, solids: 1, faces: 6, buildSeconds: 0, threads: 1,
                                  stepPath: root.appendingPathComponent("model.step").path, brepPath: native.path)
        let tools = try CADAgentTools(directory: root, python: "/missing/python", threads: 1, current: model,
                                      currentPreview: preview, engine: EngineService())
        let summary = try content(try await tools.handle(name: "lad_inspect", arguments: [:]))
        XCTAssertEqual(summary["artifactID"] as? String, "current")
        XCTAssertEqual(summary["solids"] as? Int, 1)
        XCTAssertEqual(try tools.resolveAssets(ids: ["input"]), [first])
        XCTAssertThrowsError(try tools.resolveAssets(ids: ["missing"]))
        XCTAssertThrowsError(try tools.resolveAssets(ids: ["input", "input"]))
        var renamed = model; renamed.title = "Renamed"; renamed.summary = "New prose"
        XCTAssertNotNil(tools.validatedPreview(for: renamed), "Metadata edits need no extra CAD build")
        renamed.script = "result=cq.Solid.makeBox(2,2,2)"
        XCTAssertNil(tools.validatedPreview(for: renamed))
        for (name, args) in [("unknown", [:]), ("lad_build", ["programPath": "/outside/file.py"]),
                             ("lad_runtime", ["unexpected": true]), ("lad_render", ["width": true]) ] as [(String,[String:Any])] {
            do { _ = try await tools.handle(name: name, arguments: args); XCTFail("Invalid tool call must fail") }
            catch { XCTAssertFalse(error.localizedDescription.contains("Python runtime not found")) }
        }
        tools.cancel()
        do { _ = try await tools.handle(name: "lad_inspect", arguments: [:]); XCTFail("Stopped tools must not run") }
        catch is CancellationError {} catch { XCTFail("Unexpected cancellation error: \(error)") }
    }

    @MainActor
    func testPreviewReusePreservesTheInsertionOrderAvailableToPythonPrograms() throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let native = root.appendingPathComponent("model.brep")
        try Data("DBRep_DrawableShape\n".utf8).write(to: native)
        let first = CADInputAsset(id: "first", name: "one.obj", format: "obj", data: Data("first input".utf8))
        let second = CADInputAsset(id: "second", name: "two.obj", format: "obj", data: Data("second input".utf8))
        let model = ModelSpec(title: "First input", summary: "Iterates complete Python input dictionary.", units: "mm",
                              script: "result = next(iter(imported_assets.values()))", inputAssets: [first, second])
        let preview = PreviewMesh(vertices: [], triangles: [], edges: [], bounds: [0,0,0,1,1,1], volume: 1,
                                  area: 6, solids: 1, faces: 6, buildSeconds: 0, threads: 1,
                                  stepPath: root.appendingPathComponent("model.step").path, brepPath: native.path)
        let tools = try CADAgentTools(directory: root, python: "/missing/python", threads: 1, current: model,
                                      currentPreview: preview, engine: EngineService())
        XCTAssertNotNil(tools.validatedPreview(for: model))
        var reordered = model
        reordered.inputAssets = [second, first]
        XCTAssertNil(tools.validatedPreview(for: reordered), "The same program can select a different shape after dictionary insertion order changes.")
        var renamed = model
        renamed.title = "Metadata change"
        renamed.inputAssets?[0].name = "renamed source.obj"
        XCTAssertNotNil(tools.validatedPreview(for: renamed), "Provenance names and prose do not affect the injected geometry.")
    }

    /// Foundation raises an exception Swift cannot catch, which stops the main
    /// queue for good, when it writes anything but a JSON array or object.
    @MainActor
    func testMeasureRejectsFeaturesThatAreNotAListAndTreatsNullAsNone() async throws {
        let fixture = try DemonstrationToolFixture()
        defer { fixture.remove() }
        let tools = try fixture.tools()
        func failure(_ features: Any?) async -> String? {
            var arguments: [String: Any] = ["solidIndices": [0]]
            arguments["features"] = features
            do { _ = try await tools.handle(name: "lad_measure", arguments: arguments); return nil }
            catch { return error.localizedDescription }
        }
        let list = #"[{"kind":"face","solidIndex":1,"localIndex":0}]"#
        for features in [7, true, "face", list, ["kind": "face", "solidIndex": 1, "localIndex": 0], [1], ["face"], [NSNull()],
                         [["kind": "face"]], [["kind": "face", "solidIndex": "1", "localIndex": 0]]] as [Any] {
            let message = await failure(features)
            XCTAssertEqual(message, "List the features to measure as {kind, solidIndex, localIndex} from lad_inspect.", "\(features)")
        }
        for features in [nil, NSNull(), [Any]()] as [Any?] {
            let message = await failure(features)
            XCTAssertNil(message, "The whole part is measured.")
        }
    }

    @MainActor
    func testNativeAgentBuildInspectMeasureRenderExportAndPortableExternalImport() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to exercise the complete native agent CAD tool interface.")
        }
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let program = """
        loft = cq.Workplane('XY').circle(2).workplane(offset=5).circle(3).loft()
        result = cq.Assembly(name='Test', metadata={'lad_id':'test'})
        result.add(loft, name='Loft', metadata={'lad_id':'loft'})
        result.add(cq.Solid.makeBox(1,1,1).translate((10,0,0)), name='Block', metadata={'lad_id':'block'})
        """
        try Data(program.utf8).write(to: root.appendingPathComponent("program.py"))
        let engine = EngineService()
        let tools = try CADAgentTools(directory: root, python: EngineService.defaultPython, threads: 4,
                                      current: nil, currentPreview: nil, engine: engine)
        let runtime = try content(try await tools.handle(name: "lad_runtime", arguments: [:]))
        XCTAssertEqual(runtime["pythonExecutable"] as? String, EngineService.defaultPython)
        XCTAssertNotNil((runtime["runtime"] as? [String: Any])?["cadquery"])
        let built = try content(try await tools.handle(name: "lad_build", arguments: ["programPath": "program.py", "title": "Loft and block"]))
        let id = try XCTUnwrap(built["artifactID"] as? String)
        XCTAssertEqual(built["solids"] as? Int, 2)
        let retained = try XCTUnwrap(tools.validatedPreview(for: ModelSpec(title: "Final title", summary: "Final text", units: "mm", script: program)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: retained.stepPath), "Speculative tools must defer STEP")
        let inspected = try content(try await tools.handle(name: "lad_inspect", arguments: ["artifactID": id, "kind": "vertices", "solidIndices": [1], "limit": 2]))
        let vertices = try XCTUnwrap(inspected["items"] as? [[String: Any]])
        XCTAssertEqual(vertices.count, 2)
        XCTAssertTrue(try XCTUnwrap(inspected["hasMore"] as? Bool))
        let features = vertices.compactMap { $0["id"] as? [String: Any] }
        let report = try content(try await tools.handle(name: "lad_measure", arguments: ["artifactID": id, "features": features, "solidIndices": []]))
        XCTAssertTrue(try XCTUnwrap(report["metrics"] as? [[String: Any]]).contains { $0["id"] as? String == "pair:distance" })
        let valid = try content(try await tools.handle(name: "lad_validate", arguments: ["artifactID": id]))
        XCTAssertEqual(valid["valid"] as? Bool, true)
        let image = try await tools.handle(name: "lad_render", arguments: ["artifactID": id, "view": "front", "width": 400, "height": 300])
        let imageMetadata = try content(image)
        let imagePath = try XCTUnwrap(image.image?.path)
        XCTAssertEqual(imageMetadata["path"] as? String, imagePath)
        let png = try Data(contentsOf: URL(fileURLWithPath: imagePath))
        XCTAssertEqual(image.image?.data, png)
        XCTAssertEqual(imageMetadata["byteCount"] as? Int, png.count)
        XCTAssertEqual((imageMetadata["sha256"] as? String)?.count, 64)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertEqual(bitmap.pixelsWide, 400); XCTAssertEqual(bitmap.pixelsHigh, 300)
        let exported = try content(try await tools.handle(name: "lad_export_step", arguments: ["artifactID": id, "solidIndices": [1], "path": "exports/block.step"]))
        let exportedPath = try XCTUnwrap(exported["path"] as? String)
        XCTAssertTrue(exportedPath.hasPrefix(try EngineArtifact.canonicalDirectory(root).path + "/"))
        let imported = try content(try await tools.handle(name: "lad_import", arguments: ["path": exportedPath]))
        let assetID = try XCTUnwrap(imported["assetID"] as? String)
        XCTAssertEqual(imported["solids"] as? Int, 1)
        let assets = try tools.resolveAssets(ids: [assetID])
        XCTAssertEqual(assets.count, 1)
        let replay = ModelSpec(title: "Portable block", summary: "Replay external input", units: "mm",
                               script: "result = imported_assets['\(assetID)']", inputAssets: assets)
        let rebuilt = try await engine.buildPreview(replay, python: EngineService.defaultPython, threads: 2)
        XCTAssertEqual(rebuilt.solids, 1); XCTAssertEqual(rebuilt.volume, 1, accuracy: 1e-9)
        XCTAssertEqual(rebuilt.bounds[0], 10, accuracy: 1e-6)
        let duplicate = try content(try await tools.handle(name: "lad_import", arguments: ["path": exportedPath]))
        XCTAssertEqual(duplicate["assetID"] as? String, assetID, "An identical external file gets one content identity")
        let unknown = root.appendingPathComponent("empty.obj")
        try Data("v 0 0 0\n".utf8).write(to: unknown)
        do { _ = try await tools.handle(name: "lad_import", arguments: ["path": unknown.path]); XCTFail("An empty external mesh must not become a design") }
        catch { XCTAssertTrue(error.localizedDescription.contains("closed mesh")) }
    }

    @MainActor
    func testOnlyImportValidatesInputsAndDesignsTrustTheirSavedInputs() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to exercise native input validation.")
        }
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        // A box with intact geometry whose edge representation on one face is
        // displaced: only exact validation rejects it.
        let path = root.appendingPathComponent("reference.brep")
        let script = """
        import sys
        import cadquery as cq
        from OCP.BRep import BRep_Builder, BRep_Tool
        from OCP.gp import gp_Vec2d
        box = cq.Solid.makeBox(2, 3, 4)
        face = box.Faces()[0]
        edge = face.Edges()[0]
        curve = BRep_Tool.CurveOnSurface_s(edge.wrapped, face.wrapped, 0., 0.)
        BRep_Builder().UpdateEdge(edge.wrapped, curve.Translated(gp_Vec2d(1e-3, 0)), face.wrapped, 1e-7)
        box.exportBrep(sys.argv[1])
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: EngineService.defaultPython)
        process.arguments = ["-c", script, path.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let engine = EngineService()
        let tools = try CADAgentTools(directory: root, python: EngineService.defaultPython, threads: 2,
                                      current: nil, currentPreview: nil, engine: engine)
        do {
            _ = try await tools.handle(name: "lad_import", arguments: ["path": path.path])
            XCTFail("Importing must validate the input")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("input_asset"), error.localizedDescription)
        }
        let data = try Data(contentsOf: path)
        let asset = CADInputAsset(id: "asset-reference", name: "reference.brep", format: "brep", data: data)
        let saved = ModelSpec(title: "Saved input", summary: "A design's saved input.", units: "mm",
                              script: "assert imported_assets['asset-reference'].Volume() > 0\nresult = cq.Solid.makeBox(1, 1, 1)",
                              inputAssets: [asset])
        let preview = try await engine.buildPreview(saved, python: EngineService.defaultPython, threads: 2)
        XCTAssertEqual(preview.volume, 1, accuracy: 1e-9, "A design's saved inputs are not validated again.")
    }

    @MainActor
    func testAgentImportsSTLAndReplaysWithoutOriginalFile() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to exercise native STL import.")
        }
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        // A pre-existing closed tetrahedron, independent of any LAD-generated geometry.
        let triangles = [
            [[0, 0, 0], [0, 3, 0], [2, 0, 0]],
            [[0, 0, 0], [2, 0, 0], [0, 0, 4]],
            [[2, 0, 0], [0, 3, 0], [0, 0, 4]],
            [[0, 3, 0], [0, 0, 0], [0, 0, 4]]
        ]
        let text = "solid reference\n" + triangles.map { triangle in
            "facet normal 0 0 0\nouter loop\n" + triangle.map {
                "vertex \($0[0]) \($0[1]) \($0[2])\n"
            }.joined() + "endloop\nendfacet\n"
        }.joined() + "endsolid reference\n"
        let bytes = Data(text.utf8)
        let path = root.appendingPathComponent("reference.STL")
        try bytes.write(to: path)
        let engine = EngineService()
        let tools = try CADAgentTools(directory: root, python: EngineService.defaultPython, threads: 2,
                                      current: nil, currentPreview: nil, engine: engine)
        let imported = try content(try await tools.handle(name: "lad_import", arguments: ["path": path.path]))
        let id = try XCTUnwrap(imported["assetID"] as? String)
        XCTAssertEqual(imported["format"] as? String, "stl")
        XCTAssertEqual(imported["solids"] as? Int, 1)
        XCTAssertTrue((imported["fidelity"] as? String)?.contains("faceted") == true)
        let assets = try tools.resolveAssets(ids: [id])
        XCTAssertEqual(assets.first?.data, bytes)
        try FileManager.default.removeItem(at: path)
        let model = ModelSpec(title: "STL reference", summary: "Portable mesh input", units: "mm",
                              script: "result = imported_assets['\(id)']", inputAssets: assets)
        let preview = try await engine.buildPreview(model, python: EngineService.defaultPython, threads: 2)
        XCTAssertEqual(preview.solids, 1)
        XCTAssertEqual(preview.volume, 4, accuracy: 1e-7)
    }

    @MainActor
    func testAgentReviewsCandidatesWhileTheyVerifyAndLearnsOfFailures() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to exercise background candidate verification.")
        }
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let defective = """
        from OCP.BRep import BRep_Builder, BRep_Tool
        from OCP.gp import gp_Vec2d
        result = cq.Solid.makeBox(2,3,4)
        face = result.Faces()[0]
        edge = face.Edges()[0]
        curve = BRep_Tool.CurveOnSurface_s(edge.wrapped, face.wrapped, 0., 0.)
        BRep_Builder().UpdateEdge(edge.wrapped, curve.Translated(gp_Vec2d(0.001,0)), face.wrapped, 1e-7)
        """
        try Data(defective.utf8).write(to: root.appendingPathComponent("defective.py"))
        try Data("result = cq.Solid.makeBox(2,3,4)".utf8).write(to: root.appendingPathComponent("valid.py"))
        let engine = EngineService()
        let tools = try CADAgentTools(directory: root, python: EngineService.defaultPython, threads: 2,
                                      current: nil, currentPreview: nil, engine: engine)
        let built = try await tools.handle(name: "lad_build", arguments: ["programPath": "defective.py", "title": "Defective"])
        let id = try XCTUnwrap(built.metadata["artifactID"] as? String)
        XCTAssertNotNil(built.metadata["verification"], "The candidate is reviewable while its exact checks run.")
        let candidate = try XCTUnwrap(tools.validatedPreview(for: ModelSpec(title: "Defective", summary: "Defective", units: "mm",
                                                                          script: defective)))
        _ = await engine.startVerification(candidate, python: EngineService.defaultPython, threads: 2)?.result
        try await Task.sleep(for: .milliseconds(200))
        let next = try await tools.handle(name: "lad_build", arguments: ["programPath": "valid.py", "title": "Valid"])
        let failures = try XCTUnwrap(next.metadata["verificationFailures"] as? [[String: Any]])
        XCTAssertEqual(failures.map { $0["artifactID"] as? String }, [id])
        XCTAssertTrue((failures[0]["error"] as? String)?.contains("BRepCheck_InvalidCurveOnSurface") == true)
        let valid = try XCTUnwrap(next.metadata["artifactID"] as? String)
        let passed = try await tools.handle(name: "lad_validate", arguments: ["artifactID": valid])
        XCTAssertEqual(passed.metadata["valid"] as? Bool, true)
        XCTAssertNil(passed.metadata["verificationFailures"], "Each failure is reported once.")
        do { _ = try await tools.handle(name: "lad_validate", arguments: ["artifactID": id]); XCTFail("A failed candidate is not valid") }
        catch { XCTAssertTrue(error.localizedDescription.contains("BRepCheck_InvalidCurveOnSurface"), error.localizedDescription) }
        do { _ = try await tools.committableCandidate(artifactID: id, summary: "A part."); XCTFail("A failed candidate cannot be committed") }
        catch { XCTAssertTrue(error.localizedDescription.contains("BRepCheck_InvalidCurveOnSurface"), error.localizedDescription) }
        let committed = try await tools.committableCandidate(artifactID: valid, summary: "A box.")
        XCTAssertNotNil(committed.preview.validatedHash, "A committed candidate carries its validation receipt.")
    }

    /// Main actor work that was already waiting when a call began runs before
    /// the call goes on with a file it reads or writes elsewhere.
    @MainActor
    func testImportReadsAndHashesItsFileAwayFromTheMainActor() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("solid reference\nendsolid reference\n".utf8).write(to: root.appendingPathComponent("reference.stl"))
        var events = [String]()
        let library = ProjectLibraryConnection(library: { ProjectLibrary() }, update: { _ in }, reserveFiles: { added, _ in
            events += added.map { "read \($0.value)" }
        })
        func tools() throws -> CADAgentTools {
            try CADAgentTools(directory: root, python: "/missing/python", threads: 1, current: nil, currentPreview: nil,
                              engine: EngineService(), library: library)
        }
        func call(_ tools: CADAgentTools, beside other: @escaping @MainActor (Task<Void, Error>) -> Void) async -> Error? {
            let call = Task { @MainActor in _ = try await tools.handle(name: "lad_import", arguments: ["path": "reference.stl"]) }
            let waiting = Task { @MainActor in other(call) }
            await waiting.value
            do { try await call.value; return nil } catch { return error }
        }
        _ = await call(try tools()) { _ in events.append("other work") }
        XCTAssertEqual(events, ["other work", "read 35"])

        // Canceled meanwhile, by its task or with all the agent's work, it
        // takes nothing in.
        events = []
        var failure = await call(try tools()) { $0.cancel() }
        XCTAssertTrue(failure is CancellationError, "\(String(describing: failure))")
        let canceled = try tools()
        failure = await call(canceled) { _ in canceled.cancel() }
        XCTAssertTrue(failure is CancellationError, "\(String(describing: failure))")
        XCTAssertEqual(events, [])
    }

    @MainActor
    func testExportWritesItsFileAwayFromTheMainActor() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for a native export.")
        }
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = ModelSpec(title: "Box", summary: "A box", units: "mm", script: "result=cq.Workplane().box(2,3,4)")
        let engine = EngineService()
        let preview = try await engine.buildPreview(model, python: EngineService.defaultPython, threads: 2)
        let tools = try CADAgentTools(directory: root, python: EngineService.defaultPython, threads: 2, current: model,
                                      currentPreview: preview, engine: engine)
        _ = try await tools.handle(name: "lad_export_step", arguments: ["path": "first.step"])
        // The engine has this file's bytes ready, so all that is left is to write them.
        var events = [String]()
        let call = Task { @MainActor in
            _ = try await tools.handle(name: "lad_export_step", arguments: ["path": "second.step"])
            events.append("exported")
        }
        let waiting = Task { @MainActor in events.append("other work") }
        await waiting.value
        try await call.value
        XCTAssertEqual(events, ["other work", "exported"])
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("second.step")), try Data(contentsOf: root.appendingPathComponent("first.step")))
    }

    @MainActor
    func testImportAcceptsJustTheNamesADesignCanBeSavedWith() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("solid reference\nendsolid reference\n".utf8).write(to: root.appendingPathComponent("reference.stl"))
        let tools = try CADAgentTools(directory: root, python: "/missing/python", threads: 1, current: nil, currentPreview: nil,
                                      engine: EngineService())
        func failure(_ name: Any) async -> String {
            do { _ = try await tools.handle(name: "lad_import", arguments: ["path": "reference.stl", "name": name]); return "" }
            catch { return error.localizedDescription }
        }
        func isSaved(_ name: String) -> Bool {
            let asset = CADInputAsset(id: "asset", name: name, format: "stl", data: Data("solid".utf8))
            return (try? ProjectStore.validateInputAssets([asset])) != nil
        }
        // 漢 takes 3 bytes.
        for name in ["Heat-set insert", "M3: vis à tête.stl", "نمی\u{200C}خواهم", String(repeating: "x", count: 256), String(repeating: "漢", count: 85)] {
            let message = await failure(name)
            XCTAssertFalse(message.contains("‘name’"), message)
            XCTAssertTrue(isSaved(name), name)
        }
        for (name, reason) in [("1/4-20 heat-set insert", "a slash"), ("a/\u{301}b", "a slash"), ("inserts\\M3", "a backslash"),
                               ("two\nlines", "control character"), ("nul\0", "control character"), ("", "blank"), (" \u{200D}", "blank"),
                               (".", "folder"), ("..", "folder"), (String(repeating: "x", count: 257), "257 bytes"),
                               (String(repeating: "漢", count: 86), "258 bytes")] {
            let message = await failure(name)
            XCTAssertTrue(message.contains("‘name’") && message.contains(reason), "\(name.debugDescription): \(message)")
            XCTAssertFalse(isSaved(name), name.debugDescription)
        }
        for value in [5, NSNull(), ["a"]] as [Any] {
            let message = await failure(value)
            XCTAssertTrue(message.contains("‘name’"), message)
        }
    }

    @MainActor
    func testAFileOfAnyNameIsImportedUnderOneItsDesignCanBeSavedWith() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to exercise native input import.")
        }
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        func box(_ size: Int) -> Data {
            let vertices = (0..<8).map { "v \($0 & 1) \($0 >> 1 & 1) \(($0 >> 2) * size)\n" }.joined()
            return Data((vertices + [[1,3,4],[1,4,2],[5,6,8],[5,8,7],[1,2,6],[1,6,5],[3,7,8],[3,8,4],[1,5,7],[1,7,3],[2,4,8],[2,8,6]]
                .map { "f \($0[0]) \($0[1]) \($0[2])\n" }.joined()).utf8)
        }
        let engine = EngineService()
        let tools = try CADAgentTools(directory: root, python: EngineService.defaultPython, threads: 2,
                                      current: nil, currentPreview: nil, engine: engine)
        // Finder lets a name be 255 characters long, however many bytes they take.
        let long = String(repeating: "漢", count: 250)
        let cases: [(file: String, name: String?, expected: String)] = [
            ("part: left.obj", nil, "part: left.obj"), ("1\\4 insert.OBJ", nil, "1-4 insert.OBJ"),
            ("\(long).obj", nil, String(repeating: "漢", count: 73) + ".obj"), ("sub/1\\2.obj", "Same", "Same"), ("other.obj", "Same", "Same")]
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: false)
        var ids = [String]()
        for (index, item) in cases.enumerated() {
            let data = box(index + 1)
            XCTAssertTrue(FileManager.default.createFile(atPath: root.path + "/" + item.file, contents: data))
            var arguments = ["path": item.file]
            arguments["name"] = item.name
            let imported = try content(try await tools.handle(name: "lad_import", arguments: arguments))
            XCTAssertEqual(imported["name"] as? String, item.expected)
            ids.append(try XCTUnwrap(imported["assetID"] as? String))
        }
        // Two inputs may have the same name: a design knows them by their IDs.
        XCTAssertEqual(Set(ids).count, cases.count)
        let assets = try tools.resolveAssets(ids: ids)
        XCTAssertEqual(assets.map(\.name), cases.map(\.expected))
        let model = ModelSpec(title: "Inputs", summary: "Every input", units: "mm",
                              script: "result=cq.Workplane().box(1,1,1)", inputAssets: assets)
        let revision = ProjectRevision(model: model)
        let file = root.appendingPathComponent("Inputs.lad")
        try ProjectStore.write(LADProject(messages: [], revisions: [revision], selectedRevisionID: revision.id), to: file)
        XCTAssertEqual(try ProjectStore.read(from: file).revisions.first?.model.inputAssets, assets)
    }

    private func content(_ result: CADAgentToolResult) throws -> [String: Any] {
        result.metadata
    }
    private func temporary() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-agent-test-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
