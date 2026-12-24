import Foundation
import XCTest
@testable import LAD

/// Opt-in tests need the local CAD runtime and permission to start macOS's
/// sandbox, so ordinary swift test remains independent of native dependencies.
final class EngineServiceTests: XCTestCase {
    @MainActor
    func testCandidateValidationSurvivesFinalMetadataAndProjectRoundtrip() async throws {
        try requireRuntime()
        let candidate = ModelSpec(title: "Candidate", summary: "Build-time description", units: "mm",
                                  script: "result = cq.Solid.makeBox(2,3,4)")
        let engine = EngineService()
        let built = try await engine.buildPreview(candidate, python: EngineService.defaultPython, threads: 2)
        let hash = try XCTUnwrap(built.validatedHash)
        var final = candidate
        final.title = "Final design title"
        final.summary = "A different final description after reviewing the validated candidate."
        let revision = ProjectRevision(model: final, validatedHash: hash)
        let project = LADProject(messages: [], revisions: [revision], selectedRevisionID: revision.id)
        let saved = try ProjectStore.decode(ProjectStore.encode(project)).revisions[0]
        let replay = try await engine.buildPreview(saved.model, python: EngineService.defaultPython, threads: 2,
                                                  validatedHash: saved.validatedHash)
        XCTAssertEqual(replay.validatedHash, hash,
                       "Changing only final presentation metadata must not invalidate the reviewed candidate.")
        XCTAssertEqual(replay.volume, built.volume)
        XCTAssertEqual(replay.bounds, built.bounds)
    }

    @MainActor
    func testLaterBuildsReuseValidatedCopiesOfUnchangedInputs() async throws {
        try requireRuntime()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-input-cache-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = CADValidatedInputCache(root: root)
        let reference = try await EngineService().build(.bracket, python: EngineService.defaultPython, threads: 2)
        let step = try Data(contentsOf: URL(fileURLWithPath: reference.stepPath))
        let engine = EngineService(inputCache: cache)
        func build(_ offset: Int) async throws -> PreviewMesh {
            try await engine.buildPreview(ModelSpec(title: "Inputs", summary: "Imported inputs.", units: "mm",
                script: "result = cq.Compound.makeCompound([imported_model, imported_assets['part'].translate((\(offset), 0, 0))])",
                sourceSTEP: step, sourceName: "source.step",
                inputAssets: [CADInputAsset(id: "part", name: "part.step", format: "step", data: step)]),
                python: EngineService.defaultPython, threads: 2)
        }
        let first = try await build(200)
        XCTAssertEqual(cache.stagedCopies, 0)
        let second = try await build(300)
        XCTAssertEqual(cache.stagedCopies, 2, "Both unchanged inputs reuse their validated copies.")
        XCTAssertEqual(second.solids, first.solids)
        XCTAssertEqual(second.faces, first.faces)
        XCTAssertEqual(second.volume, first.volume, accuracy: 1e-6)
        XCTAssertEqual(second.bounds[3], first.bounds[3] + 100, accuracy: 1e-6)
        let folder = URL(fileURLWithPath: try XCTUnwrap(second.brepPath)).deletingLastPathComponent()
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)), ["model.brep", ".lad-build-lease"])
    }

    @MainActor
    func testDeferredVerificationDisplaysFirstThenEarnsTheFullBuildReceipt() async throws {
        try requireRuntime()
        let spec = ModelSpec(title: "Deferred", summary: "Displays before acceptance.", units: "mm",
                             script: "result = cq.Solid.makeBox(2,3,4)")
        let engine = EngineService()
        let preview = try await engine.buildPreview(spec, python: EngineService.defaultPython, threads: 2, verifyLater: true)
        XCTAssertNil(preview.validatedHash, "An unverified preview carries no validation receipt.")
        let pending = try XCTUnwrap(preview.pendingValidationHash)
        let face = try XCTUnwrap(preview.topology?.faces.first?.id)
        let report = try await engine.measure(preview, features: [face], solids: [], python: EngineService.defaultPython, threads: 2)
        XCTAssertFalse(report.metrics.isEmpty, "A displayed candidate can be measured while it verifies.")
        let verified = try await engine.verified(preview, python: EngineService.defaultPython, threads: 2)
        XCTAssertEqual(verified.validatedHash, pending)
        XCTAssertNil(verified.pendingValidationHash)
        XCTAssertEqual(verified.brepPath, preview.brepPath)
        let full = try await EngineService().buildPreview(spec, python: EngineService.defaultPython, threads: 2)
        XCTAssertEqual(full.validatedHash, pending, "Verification earns the receipt of a fully checked build.")
    }

    @MainActor
    func testDeferredVerificationRejectsADisplayedDefectAsARepairableDesignFailure() async throws {
        try requireRuntime()
        let spec = ModelSpec(title: "Invalid edge curve", summary: "A 0.001 mm curve defect exceeds the numerical tolerance.",
                             units: "mm", script: """
        from OCP.BRep import BRep_Builder, BRep_Tool
        from OCP.gp import gp_Vec2d
        result = cq.Solid.makeBox(2,3,4)
        face = result.Faces()[0]
        edge = face.Edges()[0]
        curve = BRep_Tool.CurveOnSurface_s(edge.wrapped, face.wrapped, 0., 0.)
        BRep_Builder().UpdateEdge(edge.wrapped, curve.Translated(gp_Vec2d(0.001,0)), face.wrapped, 1e-7)
        """)
        let engine = EngineService()
        let preview = try await engine.buildPreview(spec, python: EngineService.defaultPython, threads: 2, verifyLater: true)
        XCTAssertEqual(preview.solids, 1, "The defect does not prevent reviewing the design.")
        for _ in 0..<2 {
            do {
                _ = try await engine.verified(preview, python: EngineService.defaultPython, threads: 2)
                XCTFail("A design that fails its exact checks must never earn a receipt.")
            } catch let failure as EngineBuildFailure {
                XCTAssertTrue(failure.isRepairable)
                let report = EngineFailureDiagnostic.repairText(for: failure)
                XCTAssertTrue(report.contains("BRepCheck_InvalidCurveOnSurface"), report)
                XCTAssertTrue(report.contains("Geometry scope: native_candidate"), report)
            }
        }
    }

    @MainActor
    func testPreparedBuildWorkersServeLaterBuildsInsideTheSandbox() async throws {
        try requireRuntime()
        let canary = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-private-canary-\(UUID().uuidString).txt")
        try Data("private canary".utf8).write(to: canary)
        defer { try? FileManager.default.removeItem(at: canary) }
        let probe = ModelSpec(title: "Isolated CAD program", summary: "Sandbox verification box.", units: "mm",
                              script: try Self.sandboxProbe(canary))
        let engine = EngineService()
        func prepared() async throws {
            let deadline = ContinuousClock.now + .seconds(60)
            while !engine.hasPreparedBuildWorker, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(engine.hasPreparedBuildWorker)
        }
        engine.prepareBuildWorker(python: EngineService.defaultPython)
        try await prepared()
        let first = try await engine.buildPreview(probe, python: EngineService.defaultPython, threads: 2)
        XCTAssertEqual(engine.preparedBuilds, 1)
        XCTAssertEqual(first.volume, 1_000, accuracy: 1e-6)
        try await prepared()
        let second = try await engine.buildPreview(probe, python: EngineService.defaultPython, threads: 2, verifyLater: true)
        XCTAssertEqual(engine.preparedBuilds, 2, "Each finished build prepares the next build's worker.")
        let verified = try await engine.verified(second, python: EngineService.defaultPython, threads: 2)
        XCTAssertEqual(verified.validatedHash, first.validatedHash)
        let folder = URL(fileURLWithPath: try XCTUnwrap(second.brepPath)).deletingLastPathComponent()
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)), ["model.brep", ".lad-build-lease"])
    }

    @MainActor
    func testDecodedBuildRetainsOnlyNativeOutputs() async throws {
        try requireRuntime()
        let spec = ModelSpec(title: "Scratch cleanup", summary: "Imported inputs and requests are temporary.", units: "mm",
                             script: "result = cq.Solid.makeBox(2,3,4)")
        let preview = try await EngineService().buildPreview(spec, python: EngineService.defaultPython, threads: 2)
        let folder = URL(fileURLWithPath: try XCTUnwrap(preview.brepPath)).deletingLastPathComponent()
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
        XCTAssertEqual(names, ["model.brep", ".lad-build-lease"],
                       "Requests, results, logs and staged inputs are not reused after decoding")
    }

    @MainActor
    func testPreviewDefersSTEPThenExportsAndReusesExactSessionBytes() async throws {
        try requireRuntime()
        let spec = ModelSpec(title: "Deferred STEP assembly", summary: "Located exact solids, retaining STEP only for export.", units: "mm", script: """
        result = cq.Assembly(name='Case', metadata={'lad_id':'case'})
        result.add(cq.Solid.makeBox(7,8,2), name='Base', metadata={'lad_id':'base'})
        result.add(cq.Solid.makeCylinder(2,3), name='Post', loc=cq.Location((20,5,2)), metadata={'lad_id':'post'})
        """)
        let service = EngineService()
        let preview = try await service.buildPreview(spec, python: EngineService.defaultPython, threads: 4)
        XCTAssertEqual(preview.normals?.count, preview.vertices.count,
                       "The native worker must deliver exact surface normals with its preview.")
        let brep = URL(fileURLWithPath: try XCTUnwrap(preview.brepPath))
        defer { try? FileManager.default.removeItem(at: brep.deletingLastPathComponent()) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: preview.stepPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: brep.path))
        XCTAssertNotNil(preview.runtime)
        XCTAssertEqual(preview.parts?.first?.id, "case")
        let data = try await service.exportSTEP(preview, python: EngineService.defaultPython, threads: 4)
        XCTAssertTrue(String(decoding: data.prefix(128), as: UTF8.self).hasPrefix("ISO-10303-21;"))
        // A repeated export needs neither the native artifact nor a runtime.
        try FileManager.default.removeItem(at: brep)
        let cached = try await service.exportSTEP(preview, python: "/nonexistent/python", threads: 1)
        XCTAssertEqual(cached, data)
        let shared = try await EngineService().exportSTEP(preview, python: "/nonexistent/python", threads: 1)
        XCTAssertEqual(shared, data, "Every engine shares one bounded export cache.")
        let imported = try await EngineService().previewSTEP(data, parts: preview.parts,
                                                            python: EngineService.defaultPython, threads: 2)
        defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: imported.stepPath).deletingLastPathComponent()) }
        XCTAssertEqual(imported.solids, preview.solids)
        XCTAssertEqual(imported.volume, preview.volume, accuracy: 0.00001)
        XCTAssertEqual(imported.parts, preview.parts)
        for (actual, expected) in zip(imported.bounds, preview.bounds) {
            XCTAssertEqual(actual, expected, accuracy: 0.00001)
        }
    }

    @MainActor
    func testExportRejectsUnregisteredNativeArtifactBeforeLaunchingPython() async throws {
        let preview = PreviewMesh(vertices: [], triangles: [], edges: [], bounds: [0,0,0,1,1,1], volume: 1,
                                  area: 1, solids: 1, faces: 6, buildSeconds: 0, threads: 1,
                                  stepPath: "/unrelated/model.step", brepPath: "/unrelated/model.brep")
        do {
            _ = try await EngineService().exportSTEP(preview, python: "/nonexistent/python", threads: 1)
            XCTFail("An unregistered artifact must never be read or sent to Python")
        } catch EngineExportError.nativeArtifactUnavailable {
            // AppState can rebuild an evicted model instead of losing export.
        }
    }

    @MainActor
    func testActualNativePCBSTEPPreview() async throws {
        guard let path = ProcessInfo.processInfo.environment["LAD_TEST_NATIVE_STEP"] else { throw XCTSkip("Set LAD_TEST_NATIVE_STEP to a native KiCad STEP export for the complete import check.") }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let spec = ModelSpec(title: "Native PCB", summary: "Exact native KiCad assembly.", units: "mm", script: "result = imported_model", sourceSTEP: data, sourceName: "pcb.step")
        let mesh = try await EngineService().build(spec, python: EngineService.defaultPython, threads: 2)
        XCTAssertGreaterThan(mesh.solids, 1)
        XCTAssertGreaterThan(mesh.faces, 10)
        XCTAssertGreaterThan(mesh.volume, 0)
        XCTAssertEqual(mesh.triangleSolids?.count, mesh.triangles.count)
    }

    @MainActor
    func testNativeSTEPSourceSupportsLaterScriptRefinement() async throws {
        try requireRuntime()
        let original = try await EngineService().build(.bracket, python: EngineService.defaultPython, threads: 2)
        let data = try Data(contentsOf: URL(fileURLWithPath: original.stepPath))
        let spec = ModelSpec(title: "Refined native model", summary: "Original exact geometry translated by 100 mm.", units: "mm", script: "result = imported_model.translate((100, 0, 0))", sourceSTEP: data, sourceName: "source.step")
        let moved = try await EngineService().build(spec, python: EngineService.defaultPython, threads: 2)
        XCTAssertEqual(moved.volume, original.volume, accuracy: 0.001)
        XCTAssertEqual(moved.bounds[0], original.bounds[0] + 100, accuracy: 0.0001)
        XCTAssertEqual(moved.solids, original.solids)
    }

    @MainActor
    func testSavedSTEPRegeneratesPreviewWithStablePartOwnershipAndExactBytes() async throws {
        try requireRuntime()
        let program = """
        shared = cq.Solid.makeBox(3, 4, 5)
        enclosure = cq.Assembly(name='Case', loc=cq.Location((10, 0, 0)), metadata={'lad_id':'case'})
        enclosure.add(shared, name='Base', metadata={'lad_id':'base'})
        enclosure.add(shared, name='Lid', loc=cq.Location((0, 0, 20)), metadata={'lad_id':'lid'})
        pcb = cq.Compound.makeCompound([cq.Solid.makeBox(7, 8, 1), cq.Solid.makeCylinder(2, 3).translate((2, 3, 1))])
        result = cq.Assembly(name='Product', loc=cq.Location((100, -40, 15), (0, 0, 1), 90))
        result.add(enclosure)
        result.add(pcb, name='PCB', loc=cq.Location((40, 0, 0)), metadata={'lad_id':'pcb'})
        """
        let spec = ModelSpec(title: "Saved assembly", summary: "Named parts with nested locations and multiple PCB solids.", units: "mm", script: program)
        let service = EngineService()
        let original = try await service.build(spec, python: EngineService.defaultPython, threads: 2)
        let step = try Data(contentsOf: URL(fileURLWithPath: original.stepPath))
        // No ModelSpec, Python program, source asset, or original build folder
        // is supplied to the regeneration path.
        try FileManager.default.removeItem(at: URL(fileURLWithPath: original.stepPath).deletingLastPathComponent())
        let regenerated = try await service.previewSTEP(step, parts: original.parts, python: EngineService.defaultPython, threads: 4)
        defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: regenerated.stepPath).deletingLastPathComponent()) }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: regenerated.stepPath)), step)
        XCTAssertEqual(regenerated.parts, original.parts)
        XCTAssertEqual(regenerated.solids, 4)
        XCTAssertEqual(regenerated.threads, 4)
        XCTAssertEqual(regenerated.volume, original.volume, accuracy: 0.0001)
        func bounds(_ mesh: PreviewMesh, owner: Int) -> [Double] {
            let vertices = zip(mesh.triangles, mesh.triangleSolids ?? []).filter { $0.1 == owner }
                .flatMap { triangle, _ in triangle.map { mesh.vertices[$0] } }
            return (0..<3).map { axis in vertices.map { $0[axis] }.min()! } +
                (0..<3).map { axis in vertices.map { $0[axis] }.max()! }
        }
        for owner in 0..<original.solids {
            for (actual, expected) in zip(bounds(regenerated, owner: owner), bounds(original, owner: owner)) {
                XCTAssertEqual(actual, expected, accuracy: 0.0001)
            }
        }
    }

    @MainActor
    func testPreviewRejectsInvalidSTEPBeforeLaunchingPython() async throws {
        do {
            _ = try await EngineService().previewSTEP(Data("invalid STEP".utf8), parts: nil, python: "/nonexistent/python", threads: 2)
            XCTFail("Invalid STEP data should be rejected before launching the CAD process")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("STEP design is invalid"))
        }
    }

    /// A program that fails unless the sandbox denies an unrelated file, a
    /// subprocess and the network; it then builds a 10 mm cube.
    private static func sandboxProbe(_ canary: URL) throws -> String {
        // JSON quoting is also valid for this generated Python string literal.
        let encoder = JSONEncoder(); encoder.outputFormatting = [.withoutEscapingSlashes]
        let literal = String(decoding: try encoder.encode(canary.path), as: UTF8.self)
        return """
        import os, socket, subprocess
        try:
            open(\(literal)).read()
        except PermissionError:
            pass
        else:
            raise RuntimeError('unrelated file was readable')
        try:
            subprocess.run(['/bin/echo', 'should not run'], check=True)
        except (PermissionError, OSError):
            pass
        else:
            raise RuntimeError('external process was executable')
        sock = None
        try:
            sock = socket.socket()
            sock.connect(('127.0.0.1', 9))
        except PermissionError:
            pass
        except OSError as error:
            if error.errno not in (1, 13):
                raise RuntimeError('network was not sandbox denied: ' + str(error))
        else:
            raise RuntimeError('network was allowed')
        finally:
            if sock is not None:
                sock.close()
        assert not any(key in os.environ for key in ['OPENAI_API_KEY', 'CODEX_API_KEY', 'AWS_SECRET_ACCESS_KEY'])
        result = cq.Workplane('XY').box(10, 10, 10)
        """
    }

    private func requireRuntime() throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to verify the installed native CAD runtime and macOS sandbox.")
        }
    }

    @MainActor
    func testSandboxedCadQueryAndDirectOpenCascadeAssembly() async throws {
        try requireRuntime()
        let source = ResourcePaths.root.appendingPathComponent("Examples/lofted-shell.json")
        let spec = try JSONDecoder().decode(ModelSpec.self, from: Data(contentsOf: source))
        let mesh = try await EngineService().build(spec, python: EngineService.defaultPython, threads: 2)
        XCTAssertEqual(mesh.solids, 2)
        XCTAssertGreaterThan(mesh.volume, 125)
        XCTAssertEqual(Set(mesh.triangleSolids ?? []), Set([0, 1]))
        let step = try String(contentsOfFile: mesh.stepPath, encoding: .utf8)
        XCTAssertTrue(step.hasPrefix("ISO-10303-21;"))
    }

    @MainActor
    func testASmallPartFarFromTheOriginBuildsAndImports() async throws {
        try requireRuntime()
        // Float32 display coordinates round outward here by 0.0001 to 0.00022 mm.
        let program = """
        part = cq.Workplane('XY').box(20, 12, 5).edges('|Z').fillet(2).faces('>Z').workplane().hole(4)
        result = part.translate((8100.000268, -3000.000134, 0))
        """
        let spec = ModelSpec(title: "Vehicle bracket", summary: "A bracket kept in vehicle coordinates.", units: "mm", script: program)
        let engine = EngineService()
        let mesh = try await engine.build(spec, python: EngineService.defaultPython, threads: 2)
        for (actual, expected) in zip(mesh.bounds, [8090.000268, -3006.000134, -2.5, 8110.000268, -2994.000134, 2.5]) {
            XCTAssertEqual(actual, expected, accuracy: 1e-6)
        }
        let step = try Data(contentsOf: URL(fileURLWithPath: mesh.stepPath))
        let imported = try await engine.previewSTEP(step, parts: mesh.parts, python: EngineService.defaultPython, threads: 2)
        XCTAssertEqual(imported.solids, 1)
    }

    /// The app counts characters as their reader does, so a vowel sign or the
    /// parts of a joined emoji add nothing to a title.
    @MainActor
    func testADesignLADSavesBuildsWhateverItsTitleSummaryAndInputNamesHold() async throws {
        try requireRuntime()
        let tetrahedron = "v 0 0 0\nv 6 0 0\nv 0 6 0\nv 0 0 6\nf 1 3 2\nf 1 2 4\nf 1 4 3\nf 2 3 4\n"
        let spec = ModelSpec(title: String(repeating: "\u{928}\u{93F}", count: 160),
                             summary: String(repeating: "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}", count: 6_000),
                             units: "mm", script: "result = imported_assets['external']",
                             inputAssets: [CADInputAsset(id: "external", name: String(repeating: "n", count: 252) + ".obj",
                                                         format: "obj", data: Data(tetrahedron.utf8))])
        XCTAssertNoThrow(try ProjectStore.validateModel(spec))
        let mesh = try await EngineService().build(spec, python: EngineService.defaultPython, threads: 2)
        XCTAssertEqual(mesh.volume, 36, accuracy: 1e-9)
    }

    @MainActor
    func testPreviewRejectsCurveDefectAboveNumericalTolerance() async throws {
        try requireRuntime()
        let program = """
        from OCP.BRep import BRep_Builder, BRep_Tool
        from OCP.gp import gp_Vec2d
        result = cq.Solid.makeBox(2,3,4)
        face = result.Faces()[0]
        edge = face.Edges()[0]
        curve = BRep_Tool.CurveOnSurface_s(edge.wrapped, face.wrapped, 0., 0.)
        BRep_Builder().UpdateEdge(edge.wrapped, curve.Translated(gp_Vec2d(0.001,0)), face.wrapped, 1e-7)
        """
        let spec = ModelSpec(title: "Invalid edge curve", summary: "A 0.001 mm curve defect exceeds the 0.0001 mm numerical tolerance.",
                             units: "mm", script: program)
        do {
            _ = try await EngineService().buildPreview(spec, python: EngineService.defaultPython, threads: 2)
            XCTFail("The candidate must fail before a preview can be accepted or saved.")
        } catch {
            let diagnostic = error.localizedDescription
            XCTAssertTrue(diagnostic.contains("OpenCascade geometry validation failed"), diagnostic)
            XCTAssertTrue(diagnostic.contains("BRepCheck_InvalidCurveOnSurface"), diagnostic)
            XCTAssertTrue(diagnostic.contains("BRepCheck_InvalidSameParameterFlag"), diagnostic)
            XCTAssertTrue(diagnostic.contains("Geometry scope: native_candidate"), diagnostic)
            XCTAssertTrue(diagnostic.contains("bounds (mm):"), diagnostic)
            XCTAssertTrue(diagnostic.contains("edge tolerance:"), diagnostic)
            XCTAssertTrue(diagnostic.contains("max curve-on-surface discrepancy:"), diagnostic)
            XCTAssertFalse(diagnostic.contains("Geometry scope: step_readback"), diagnostic)
        }
    }

    @MainActor
    func testRoundedSlotsSurvivePreviewExportSTEPReadbackAndPortableReplay() async throws {
        try requireRuntime()
        let engine = EngineService()
        for radius in [1, 3] {
            let spec = ModelSpec(title: "Rounded slot with \(radius) mm corners",
                                 summary: "Exact rounded-slot construction accepted within the numerical tolerance.",
                                 units: "mm", script: roundedSlotProgram(radius: radius))
            let preview = try await engine.buildPreview(spec, python: EngineService.defaultPython, threads: 2)
            XCTAssertEqual(preview.solids, 1)
            XCTAssertGreaterThan(preview.volume, 0)
            XCTAssertFalse(preview.triangles.isEmpty)
            XCTAssertTrue(preview.topology?.faces.contains {
                $0.type == "CYLINDER" && abs(($0.radius ?? -1) - Double(radius)) <= 1e-6
            } == true, "The requested \(radius) mm analytic corner radius must remain in the accepted geometry.")
            let receipt = try XCTUnwrap(preview.validatedHash)

            let step = try await engine.exportSTEP(preview, python: EngineService.defaultPython, threads: 2)
            XCTAssertTrue(step.starts(with: Data("ISO-10303-21;".utf8)))
            let transferred = try await engine.previewSTEP(step, parts: preview.parts, python: EngineService.defaultPython, threads: 2)
            XCTAssertEqual(transferred.solids, preview.solids)
            XCTAssertEqual(transferred.volume, preview.volume, accuracy: max(1e-6, preview.volume * 1e-6))
            for (actual, expected) in zip(transferred.bounds, preview.bounds) {
                XCTAssertEqual(actual, expected, accuracy: 1e-4)
            }

            let revision = ProjectRevision(model: spec, validatedHash: receipt)
            let project = LADProject(messages: [], revisions: [revision], selectedRevisionID: revision.id)
            let saved = try XCTUnwrap(ProjectStore.decode(ProjectStore.encode(project)).revisions.first)
            XCTAssertEqual(saved.model.script, spec.script)
            XCTAssertNil(saved.preview)
            let replay = try await engine.buildPreview(saved.model, python: EngineService.defaultPython, threads: 2,
                                                      validatedHash: saved.validatedHash)
            XCTAssertEqual(replay.validatedHash, receipt)
            XCTAssertEqual(replay.solids, preview.solids)
            XCTAssertEqual(replay.volume, preview.volume, accuracy: 1e-7)
            XCTAssertEqual(replay.bounds, preview.bounds)
        }
    }

    @MainActor
    func testSTEPReadbackRejectsDiscrepancyAboveNumericalTolerance() async throws {
        try requireRuntime()
        // Scaling is confined to this regression fixture. The actual-size
        // radius-three construction above must pass without changing shape.
        let spec = ModelSpec(title: "Oversized STEP discrepancy", summary: "A transferred curve defect above the design's own tolerance must remain rejected.",
                             units: "mm", script: roundedSlotProgram(radius: 3, scale: 3_000))
        do {
            _ = try await EngineService().buildPreview(spec, python: EngineService.defaultPython, threads: 2)
            XCTFail("STEP readback with a genuine above-tolerance curve discrepancy must not be accepted.")
        } catch {
            let diagnostic = error.localizedDescription
            for required in ["Design failed STEP verification before acceptance", "Geometry scope: step_readback",
                             "BRepCheck_InvalidCurveOnSurface", "BRepCheck_InvalidSameParameterFlag", "bounds (mm):",
                             "edge tolerance:", "max curve-on-surface discrepancy:", " at [",
                             "STEP readback indices must not be used as selections in the original design."] {
                XCTAssertTrue(diagnostic.contains(required), diagnostic)
            }
            XCTAssertFalse(diagnostic.contains("Geometry scope: native_candidate"), diagnostic)
            XCTAssertEqual((error as? EngineBuildFailure)?.kind, .design, "A rejected STEP readback is a repairable design failure.")
            let repair = EngineFailureDiagnostic.repairText(for: error)
            XCTAssertTrue(repair.contains("Geometry scope: step_readback"), repair)
            XCTAssertTrue(repair.contains("max curve-on-surface discrepancy:"), repair)
        }
    }

    private func roundedSlotProgram(radius: Int, scale: Int = 1) -> String {
        let program = """
        sphere = cq.Solid.makeSphere(50, angleDegrees1=-90, angleDegrees2=90).rotate((0,0,0),(1,0,0),-55)
        cutter = (cq.Workplane('XZ').center(0,-19.75).sketch().rect(15,8.5)
                  .vertices().fillet(\(radius)).finalize().extrude(200).val())
        result = sphere.cut(cutter).clean()
        assert result.isValid()
        """
        return scale == 1 ? program : program + "\nresult = result.scale(\(scale))\n"
    }

    @MainActor
    func testScriptSandboxBlocksUnrelatedFilesAndProcessExecution() async throws {
        try requireRuntime()
        let canary = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-private-canary-\(UUID().uuidString).txt")
        try Data("private canary".utf8).write(to: canary)
        defer { try? FileManager.default.removeItem(at: canary) }
        let program = try Self.sandboxProbe(canary)
        let spec = ModelSpec(title: "Isolated CAD program", summary: "Sandbox verification box.", units: "mm", script: program)
        let mesh = try await EngineService().build(spec, python: EngineService.defaultPython, threads: 2)
        XCTAssertEqual(mesh.solids, 1)
        XCTAssertEqual(mesh.volume, 1_000, accuracy: 0.001)
    }
}
