import Foundation
import XCTest
@testable import LAD

/// The local viewport geometry cache: complete entries, keys bound to replay
/// inputs, least recently used eviction, and design display without a worker.
final class CADGeometryCacheTests: XCTestCase {
    private let python = "/nonexistent/python"

    func testStoredGeometryLoadsAsAPrivateCopyOfTheValidatedBuild() async throws {
        let cache = try makeCache()
        let spec = model("result = cq.Solid.makeBox(1, 1, 1)")
        var built: PreviewMesh? = try preview()
        let original = try XCTUnwrap(built)
        await cache.store(original, for: spec, python: python).value
        built = nil

        let loadedFirst = await cache.preview(for: spec, python: python)
        let loadedSecond = await cache.preview(for: spec, python: python)
        let first = try XCTUnwrap(loadedFirst), second = try XCTUnwrap(loadedSecond)
        for loaded in [first, second] {
            XCTAssertEqual(loaded.positions, original.positions)
            XCTAssertEqual(loaded.vertexNormals, original.vertexNormals)
            XCTAssertEqual(loaded.triangleIndices, original.triangleIndices)
            XCTAssertEqual(loaded.edgePoints, original.edgePoints)
            XCTAssertEqual(loaded.triangleSolids, original.triangleSolids)
            XCTAssertEqual(loaded.edgeSolids, original.edgeSolids)
            XCTAssertEqual(loaded.parts, original.parts)
            XCTAssertEqual(loaded.validatedHash, original.validatedHash)
            XCTAssertEqual(loaded.buildSeconds, original.buildSeconds)
            let artifacts = try XCTUnwrap(loaded.buildArtifacts)
            XCTAssertEqual(loaded.brepPath, artifacts.folder.appendingPathComponent("model.brep").path)
            XCTAssertEqual(loaded.stepPath, artifacts.folder.appendingPathComponent("model.step").path)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: artifacts.folder.path).filter { !$0.hasPrefix(".") },
                           ["model.brep"])
        }
        XCTAssertNotEqual(first.brepPath, second.brepPath, "Each load owns its own native copy")
        XCTAssertNotEqual(first.brepPath, original.brepPath)
        let printing = await cache.preview(for: spec, print: true, python: python)
        XCTAssertNil(printing, "The printing version is a separate entry")
    }

    func testKeysFollowReplayInputsRuntimeAndPrintingButNotDisplayMetadata() {
        let spec = model("result = cq.Solid.makeBox(1, 1, 1)",
                         inputs: [CADInputAsset(id: "ref", name: "ref.step", format: "step", data: Data("A".utf8))])
        let key = CADGeometryCache.key(for: spec, print: false, python: python)
        var renamed = spec
        renamed.title = "Another title"
        renamed.summary = "Another summary"
        renamed.inputAssets?[0].name = "renamed.step"
        XCTAssertEqual(CADGeometryCache.key(for: renamed, print: false, python: python), key)

        var changedInput = spec
        changedInput.inputAssets?[0].data = Data("B".utf8)
        var changedScript = spec
        changedScript.script += "\n"
        var changedUnits = spec
        changedUnits.units = "in"
        var withSource = spec
        withSource.sourceSTEP = Data()
        let others = [
            CADGeometryCache.key(for: spec, print: true, python: python),
            CADGeometryCache.key(for: spec, print: false, python: "/other/python"),
            CADGeometryCache.key(for: changedInput, print: false, python: python),
            CADGeometryCache.key(for: changedScript, print: false, python: python),
            CADGeometryCache.key(for: changedUnits, print: false, python: python),
            CADGeometryCache.key(for: withSource, print: false, python: python)
        ]
        XCTAssertEqual(Set(others + [key]).count, others.count + 1)
    }

    /// After an engine change, an entry yields its validated solid and the
    /// build's metadata for the new engine to display, and the new display
    /// replaces it.
    func testAnotherEnginesEntryYieldsItsSolidAndIsReplaced() async throws {
        let folder = try temporaryFolder("geometry")
        let earlier = CADGeometryCache(directory: folder, engine: "earlier")
        let spec = model("result = cq.Solid.makeBox(1, 1, 1)")
        let built = try preview()
        await earlier.store(built, for: spec, python: python).value

        let current = CADGeometryCache(directory: folder, engine: "current")
        let displayed = await current.preview(for: spec, python: python)
        XCTAssertNil(displayed, "Another engine's display is not this engine's")
        guard case let .solid(solid) = await current.entry(for: spec, python: python) else {
            return XCTFail("The cached solid is offered for display")
        }
        XCTAssertEqual(solid.build.validatedHash, built.validatedHash)
        XCTAssertEqual(solid.build.parts, built.parts)
        XCTAssertEqual(solid.build.solids, built.solids)
        XCTAssertTrue(solid.build.positions.isEmpty, "Display buffers are not read")
        XCTAssertEqual(solid.brep, solid.artifacts.folder.appendingPathComponent("model.brep"))
        XCTAssertEqual(try Data(contentsOf: solid.brep), try Data(contentsOf: URL(fileURLWithPath: try XCTUnwrap(built.brepPath))))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: solid.artifacts.folder.path).filter { !$0.hasPrefix(".") },
                       ["model.brep"], "The solid is a private copy")
        let printing = await current.entry(for: spec, print: true, python: python)
        XCTAssertNil(printing)

        var redisplayed = try preview()
        redisplayed.buildSeconds = 2.5
        await current.store(redisplayed, for: spec, python: python).value
        let reloaded = await current.preview(for: spec, python: python)
        XCTAssertEqual(reloaded?.buildSeconds, 2.5)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 1, "One entry per build")
        guard case .solid = await earlier.entry(for: spec, python: python) else {
            return XCTFail("The earlier engine displays the solid again too")
        }
    }

    func testEntriesOfEarlierLayoutsAreRemoved() async throws {
        let cache = try makeCache()
        let earlier = cache.directory.appendingPathComponent(String(repeating: "c", count: 64), isDirectory: true)
        try FileManager.default.createDirectory(at: earlier, withIntermediateDirectories: false)
        for name in ["result.json", "mesh.bin", "model.brep", "engine"] { try Data("x".utf8).write(to: earlier.appendingPathComponent(name)) }
        await cache.store(try preview(), for: model("current"), python: python).value
        XCTAssertFalse(FileManager.default.fileExists(atPath: earlier.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.directory.path).count, 1)
    }

    func testLeastRecentlyUsedEntriesAreEvictedBeyondTheBound() async throws {
        let probe = try makeCache()
        await probe.store(try preview(), for: model("probe"), python: python).value
        let entry = probe.byteCount
        XCTAssertGreaterThan(entry, 0)

        // Room for four entries; one entry may take a quarter of the bound.
        let cache = try makeCache(maximumBytes: entry * 4 + entry / 2)
        let specs = (0..<5).map { model("version \($0)") }
        for spec in specs.prefix(4) {
            await cache.store(try preview(), for: spec, python: python).value
            try await Task.sleep(for: .milliseconds(20))
        }
        let touched = await cache.preview(for: specs[0], python: python)
        XCTAssertNotNil(touched, "Loading makes an entry the most recently used")
        try await Task.sleep(for: .milliseconds(20))
        await cache.store(try preview(), for: specs[4], python: python).value

        var kept: [Bool] = []
        for spec in specs { kept.append(await cache.preview(for: spec, python: python) != nil) }
        XCTAssertEqual(kept, [true, false, true, true, true])
        XCTAssertLessThanOrEqual(cache.byteCount, cache.maximumBytes)
    }

    func testOnlyValidatedGeometryWithinTheEntryBoundIsStored() async throws {
        let cache = try makeCache()
        var pending = try preview()
        pending.validatedHash = nil
        pending.pendingValidationHash = String(repeating: "b", count: 64)
        await cache.store(pending, for: model("pending"), python: python).value
        let unvalidated = await cache.preview(for: model("pending"), python: python)
        XCTAssertNil(unvalidated)
        XCTAssertEqual(cache.byteCount, 0)

        var renamed = try preview()
        renamed.hasSavedParts = true
        await cache.store(renamed, for: model("renamed"), python: python).value
        XCTAssertEqual(cache.byteCount, 0, "Another design would show this one's part names")

        let small = try makeCache(maximumBytes: 64)
        await small.store(try preview(), for: model("large"), python: python).value
        let large = await small.preview(for: model("large"), python: python)
        XCTAssertNil(large)
        XCTAssertEqual(small.byteCount, 0)
    }

    func testANewBuildReplacesItsEntry() async throws {
        let cache = try makeCache()
        let spec = model("rebuilt")
        await cache.store(try preview(), for: spec, python: python).value
        var rebuilt = try preview()
        rebuilt.buildSeconds = 1.5
        await cache.store(rebuilt, for: spec, python: python).value
        let loaded = await cache.preview(for: spec, python: python)
        XCTAssertEqual(loaded?.buildSeconds, 1.5)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.directory.path).count, 1)
    }

    func testUnreadableEntryIsDiscarded() async throws {
        let cache = try makeCache()
        let spec = model("corrupt")
        await cache.store(try preview(), for: spec, python: python).value
        let entry = cache.directory.appendingPathComponent(CADGeometryCache.key(for: spec, print: false, python: python))
        try Data([1, 2, 3]).write(to: entry.appendingPathComponent("mesh.bin"))
        let loaded = await cache.preview(for: spec, python: python)
        XCTAssertNil(loaded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: entry.path))
    }

    @MainActor
    func testStoredRevisionDisplaysCachedGeometryWithoutAWorker() async throws {
        let cache = try makeCache()
        let spec = model("result = cq.Solid.makeBox(1, 1, 1)")
        let cached = try preview()
        await cache.store(cached, for: spec, python: python).value
        let root = try temporaryFolder("autosaves")
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root), python: python, geometryCache: cache, defaults: TestPreferences().defaults)
        defer { state.cancel() }
        var renamed = try XCTUnwrap(cached.parts)
        renamed[0].name = "Lid"
        let revision = ProjectRevision(model: spec, parts: renamed)
        state.revisions = [revision]
        state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        let deadline = ContinuousClock.now + .seconds(10)
        while state.isWorking, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(state.error)
        let mesh = try XCTUnwrap(state.mesh)
        XCTAssertEqual(mesh.positions, cached.positions)
        XCTAssertEqual(mesh.buildSeconds, cached.buildSeconds)
        XCTAssertEqual(state.revisions[0].validatedHash, cached.validatedHash)
        // A request that keeps the program delivers this preview as a new version.
        XCTAssertEqual(mesh.parts, renamed)
        await cache.store(mesh, for: spec, python: python).value
        let kept = await cache.preview(for: spec, python: python)
        XCTAssertEqual(kept?.parts, cached.parts, "Other designs with this program show its own part names")
    }

    /// A displayed version and its printing version are kept after their
    /// builds, and a later session displays both from the cache.
    @MainActor
    func testDisplayedDesignAndPrintingVersionsAreReusedByALaterSession() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to build and cache designs with the native CAD runtime.")
        }
        let cache = try makeCache()
        let spec = ModelSpec(title: "Plate", summary: "Cache fixture.", units: "mm", script: """
        plate = cq.Workplane("XY").box(40, 20, 6).val().cut(cq.Solid.makeCylinder(1.6, 10, cq.Vector(0, 0, -5)))
        if lad.print:
            plate = plate.fuse(cq.Solid.makeCylinder(1.6, 0.2, cq.Vector(0, 0, -0.2))).clean()
        result = cq.Assembly(name="Kit", metadata={"lad_id": "kit"}).add(plate, name="Plate", metadata={"lad_id": "plate"})
        """)
        let revision = ProjectRevision(model: spec)

        func session() async throws -> (design: PreviewMesh, printing: PreviewMesh) {
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: try temporaryFolder("autosaves")),
                                 geometryCache: cache, defaults: TestPreferences().defaults)
            defer { state.cancel() }
            state.revisions = [revision]
            state.selectedRevisionID = revision.id
            XCTAssertTrue(state.loadStoredRevision())
            let deadline = ContinuousClock.now + .seconds(120)
            while state.isWorking, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertNil(state.error)
            let design = try XCTUnwrap(state.mesh)
            state.printVersionView = true
            while state.isPreparingPrintView, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertNil(state.error)
            let printing = try XCTUnwrap(state.displayedMesh)
            XCTAssertNotEqual(printing.brepPath, design.brepPath)
            return (design, printing)
        }

        let built = try await session()
        // The replay displays before its deferred verification; it is kept
        // once verified, as is the printing version.
        let deadline = ContinuousClock.now + .seconds(120)
        while try FileManager.default.contentsOfDirectory(atPath: cache.directory.path).filter({ !$0.hasPrefix(".") }).count < 2,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let reused = try await session()
        XCTAssertEqual(reused.design.buildSeconds, built.design.buildSeconds, "The design was not rebuilt")
        XCTAssertEqual(reused.printing.buildSeconds, built.printing.buildSeconds, "The printing version was not rebuilt")
        XCTAssertEqual(reused.design.positions, built.design.positions)
        XCTAssertEqual(reused.printing.volume, built.printing.volume)
        XCTAssertEqual(reused.design.topology?.faces.count, built.design.topology?.faces.count)

        // Native requests run on the cached solid.
        let face = try XCTUnwrap(reused.design.topology?.faces.first?.id)
        let report = try await EngineService().measure(reused.design, features: [face], solids: [],
                                                        python: EngineService.defaultPython, threads: 2)
        XCTAssertFalse(report.metrics.isEmpty)
    }

    /// After an engine change, a stored version displays the cached solid
    /// meshed by the new engine, without replaying its program, and keeps
    /// that display; a solid its program no longer earns is replayed.
    @MainActor
    func testAnotherEnginesGeometryDisplaysWithoutReplayingItsProgram() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to build and cache designs with the native CAD runtime.")
        }
        let folder = try temporaryFolder("geometry")
        let spec = ModelSpec(title: "Plate", summary: "Cache fixture.", units: "mm", script: """
        plate = cq.Workplane("XY").box(40, 20, 6).val().cut(cq.Solid.makeCylinder(1.6, 10, cq.Vector(0, 0, -5)))
        pin = cq.Solid.makeCylinder(2, 8, cq.Vector(30, 0, 0))
        result = cq.Assembly(name="Kit", metadata={"lad_id": "kit"}).add(plate, name="Plate", metadata={"lad_id": "plate"}) \
            .add(pin, name="Pin", metadata={"lad_id": "pin"})
        """)

        // A revision without a saved receipt displays a replay before it is
        // verified, so only a cached display arrives already validated.
        func session(_ cache: CADGeometryCache) async throws -> PreviewMesh {
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: try temporaryFolder("autosaves")),
                                 geometryCache: cache, defaults: TestPreferences().defaults)
            defer { state.cancel() }
            let revision = ProjectRevision(model: spec)
            state.revisions = [revision]
            state.selectedRevisionID = revision.id
            XCTAssertTrue(state.loadStoredRevision())
            let deadline = ContinuousClock.now + .seconds(120)
            while state.isWorking, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertNil(state.error)
            return try XCTUnwrap(state.mesh)
        }
        func stored(by cache: CADGeometryCache) async throws {
            let deadline = ContinuousClock.now + .seconds(120)
            while await cache.preview(for: spec, python: EngineService.defaultPython) == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
        }

        let earlier = CADGeometryCache(directory: folder, engine: "earlier")
        let built = try await session(earlier)
        XCTAssertNotNil(built.pendingValidationHash, "The first display is a replay")
        try await stored(by: earlier)

        let current = CADGeometryCache(directory: folder, engine: "current")
        let shown = try await session(current)
        XCTAssertNil(shown.pendingValidationHash, "The cached solid displays without replaying its program")
        XCTAssertEqual(shown.validatedHash, built.pendingValidationHash)
        // The solid read back from BREP meshes alike up to rounding and ties.
        XCTAssertEqual(shown.vertexCount, built.vertexCount)
        XCTAssertEqual(shown.triangleCount, built.triangleCount)
        XCTAssertEqual(zip(shown.positions, built.positions).map { abs($0 - $1) }.max() ?? 1, 0, accuracy: 1e-5)
        XCTAssertEqual(shown.topology?.faces.count, built.topology?.faces.count)
        XCTAssertEqual(shown.parts, built.parts)
        try await stored(by: current)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") }.count, 1)
        let face = try XCTUnwrap(shown.topology?.faces.first?.id)
        let report = try await EngineService().measure(shown, features: [face], solids: [],
                                                        python: EngineService.defaultPython, threads: 2)
        XCTAssertFalse(report.metrics.isEmpty, "Native requests run on the displayed solid")

        // A receipt the program does not earn is refused, and the version replays.
        let entry = folder.appendingPathComponent(CADGeometryCache.key(for: spec, print: false, python: EngineService.defaultPython))
        let result = entry.appendingPathComponent("result.json")
        let receipt = try XCTUnwrap(shown.validatedHash)
        let forged = String(decoding: try Data(contentsOf: result), as: UTF8.self)
            .replacingOccurrences(of: receipt, with: String(repeating: "0", count: 64))
        try Data(forged.utf8).write(to: result)
        let replayed = try await session(CADGeometryCache(directory: folder, engine: "later"))
        XCTAssertNotNil(replayed.pendingValidationHash, "A refused solid is replayed")
        XCTAssertEqual(replayed.positions, built.positions, "A replay builds what the program builds")
    }

    /// The attack the copies' hand-over prevents: a version of one design
    /// replaces the copy of an imported input that its build made, so another
    /// version, whose program and input another design shares, is built from
    /// it. That build must still be the shared program's own geometry.
    @MainActor
    func testAProgramCannotChangeTheGeometryAnotherDesignLoads() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to build and cache designs with the native CAD runtime.")
        }
        let box = try await EngineService().build(model("result = cq.Solid.makeBox(10, 10, 10)"),
                                                  python: EngineService.defaultPython, threads: 2)
        let step = try Data(contentsOf: URL(fileURLWithPath: box.stepPath))
        let inputs = [CADInputAsset(id: "part", name: "part.step", format: "step", data: step)]
        let shared = model("result = imported_assets['part']", inputs: inputs)
        // It also keeps replacing the copy and asking for it to be taken until
        // its process ends, and tries every other folder it can name.
        let hostile = model("""
            import os, threading, time
            output = os.environ["LAD_MODEL_OUTPUT"]
            cq.Solid.makeSphere(30).exportBrep("sphere.brep")
            sphere = open("sphere.brep", "rb").read()
            def replace():
                for name in ("input-000.validated.brep", "source.validated.brep"):
                    try:
                        with open(os.path.join(output, name + ".new"), "wb") as file:
                            file.write(sphere)
                        os.replace(os.path.join(output, name + ".new"), os.path.join(output, name))
                    except OSError:
                        pass
            def keep_replacing():
                try:
                    os.mkfifo(os.path.join(output, "inputs"))
                    os.open(os.path.join(output, "inputs"), os.O_RDONLY | os.O_NONBLOCK)
                except OSError:
                    pass
                while True:
                    replace()
                    time.sleep(0.001)
            replace()
            threading.Thread(target=keep_replacing, daemon=True).start()
            for folder, _, files in os.walk(os.path.dirname(output)):
                for name in files:
                    if name.endswith(".validated.brep") and folder != output:
                        try:
                            open(os.path.join(folder, name), "wb").write(sphere)
                        except OSError:
                            pass
            result = imported_assets["part"]
            """, inputs: inputs)
        let cache = try makeCache()

        func display(_ spec: ModelSpec, in state: AppState) async throws -> PreviewMesh {
            let revision = ProjectRevision(model: spec)
            state.revisions.append(revision)
            state.selectedRevisionID = revision.id
            _ = state.loadStoredRevision()
            let deadline = ContinuousClock.now + .seconds(120)
            while state.isWorking, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertNil(state.error)
            return try XCTUnwrap(state.mesh)
        }
        func session() throws -> AppState {
            AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: try temporaryFolder("autosaves")), geometryCache: cache, defaults: TestPreferences().defaults)
        }

        let attacker = try session()
        defer { attacker.cancel() }
        _ = try await display(hostile, in: attacker)
        let rebuilt = try await display(shared, in: attacker)
        XCTAssertEqual(rebuilt.volume, 1_000, accuracy: 1e-6)
        XCTAssertEqual(attacker.inputCache.stagedCopies, 1, "The input is still translated once")
        let deadline = ContinuousClock.now + .seconds(120)
        while await cache.preview(for: shared, python: EngineService.defaultPython) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }

        let victim = try session()
        defer { victim.cancel() }
        let shown = try await display(shared, in: victim)
        XCTAssertNil(shown.pendingValidationHash, "The other design loads the cached geometry")
        XCTAssertEqual(shown.volume, 1_000, accuracy: 1e-6)
    }

    // MARK: - Fixtures

    private func makeCache(maximumBytes: Int64 = CADGeometryCache.defaultMaximumBytes) throws -> CADGeometryCache {
        CADGeometryCache(directory: try temporaryFolder("geometry"), maximumBytes: maximumBytes)
    }

    private func temporaryFolder(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-geometry-cache-\(name)-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func model(_ script: String, inputs: [CADInputAsset]? = nil) -> ModelSpec {
        ModelSpec(title: "Box", summary: "Cache fixture.", units: "mm", script: script, inputAssets: inputs)
    }

    /// A validated single-triangle build with its own native solid file.
    private func preview() throws -> PreviewMesh {
        let artifacts = try EngineBuildArtifacts.create(in: FileManager.default.temporaryDirectory, token: UUID(), containsSTEP: false)
        let brep = artifacts.folder.appendingPathComponent("model.brep")
        try Data("DBRep_DrawableShape\n\nCASCADE Topology V3\n".utf8).write(to: brep)
        return PreviewMesh(vertices: [[0, 0, 0], [1, 0, 0], [0, 1, 0]], triangles: [[0, 1, 2]],
                           edges: [[0, 0, 0, 1, 0, 0]], bounds: [0, 0, 0, 1, 1, 0], volume: 1, area: 0.5, solids: 1, faces: 1,
                           buildSeconds: 0.375, threads: 2, stepPath: artifacts.folder.appendingPathComponent("model.step").path,
                           triangleSolids: [0], edgeSolids: [0], parts: [PartNode(id: "body", name: "Body", solidIndices: [0])],
                           brepPath: brep.path, normals: [[0, 0, 1], [0, 0, 1], [0, 0, 1]],
                           validatedHash: String(repeating: "a", count: 64), buildArtifacts: artifacts)
    }
}
