import Foundation
import XCTest
@testable import LAD

final class CADValidatedInputCacheTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-input-cache-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func build() throws -> URL {
        let folder = root.appendingPathComponent("build-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return try EngineArtifact.canonicalDirectory(folder)
    }

    private func produce(_ name: String, bytes: Int, in folder: URL, header: String = "DBRep_DrawableShape\n") throws -> URL {
        let url = folder.appendingPathComponent(name)
        var data = Data(header.utf8)
        data.append(Data(repeating: 65, count: max(0, bytes - data.count)))
        try data.write(to: url)
        return url
    }

    private func key(_ text: String, runtime: String = "/runtime/python") -> CADValidatedInputCache.Key {
        .init(data: Data(text.utf8), format: "step", runtime: runtime)
    }

    func testKeptCopiesAreStagedForTheSameInputAndRuntimeOnly() throws {
        let cache = CADValidatedInputCache(root: root)
        let first = try build()
        let produced = try produce("input-000.validated.brep", bytes: 64, in: first)
        cache.store(key("part"), from: produced, in: first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: produced.path), "The copy moves out of the build folder.")
        let second = try build()
        let staged = second.appendingPathComponent("input-000.validated.brep")
        XCTAssertTrue(cache.stage(key("part"), to: staged))
        XCTAssertEqual(try Data(contentsOf: staged).prefix(20), Data("DBRep_DrawableShape\n".utf8))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: staged.path)[.referenceCount] as? Int, 1)
        XCTAssertFalse(cache.stage(key("other"), to: second.appendingPathComponent("a.brep")))
        XCTAssertFalse(cache.stage(key("part", runtime: "/other/python"), to: second.appendingPathComponent("b.brep")))
        XCTAssertEqual(cache.stagedCopies, 1)
    }

    /// A build's program can replace the copies that build writes, so a copy
    /// serves only the Project whose build kept it: never another open
    /// Project, nor the next Project opened in the same window.
    @MainActor
    func testOneProjectsCopiesAreNeverStagedIntoAnotherProjectsBuild() throws {
        let first = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root.appendingPathComponent("first")))
        let second = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root.appendingPathComponent("second")))
        let folder = try build()
        first.inputCache.store(key("part"), from: try produce("input-000.validated.brep", bytes: 64, in: folder), in: folder)
        XCTAssertTrue(first.inputCache.stage(key("part"), to: folder.appendingPathComponent("same-project.brep")))
        XCTAssertFalse(second.inputCache.stage(key("part"), to: folder.appendingPathComponent("other-project.brep")))
        first.newProject()
        XCTAssertFalse(first.inputCache.stage(key("part"), to: folder.appendingPathComponent("next-project.brep")))
        XCTAssertEqual(first.inputCache.stagedCopies + second.inputCache.stagedCopies, 0)
    }

    /// The attack the scoping prevents: a program importing the same bytes as
    /// another design replaces its copy of them after the worker wrote it.
    @MainActor
    func testAProgramReplacingItsInputCopyNeverChangesAnotherProjectsGeometry() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to run native CAD engine tests.")
        }
        let python = EngineService.defaultPython
        let box = try await EngineService().build(ModelSpec(title: "Box", summary: "Shared input.", units: "mm",
                                                            script: "result = cq.Solid.makeBox(10, 10, 10)"),
                                                  python: python, threads: 2)
        let step = try Data(contentsOf: URL(fileURLWithPath: box.stepPath))
        func spec(_ script: String) -> ModelSpec {
            ModelSpec(title: "Imported box", summary: "Imports the shared input.", units: "mm", script: script,
                      inputAssets: [CADInputAsset(id: "part", name: "part.step", format: "step", data: step)])
        }
        let hostile = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root.appendingPathComponent("hostile")))
        let victim = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root.appendingPathComponent("victim")))
        let hostileEngine = EngineService(inputCache: hostile.inputCache)
        _ = try await hostileEngine.buildPreview(spec("""
            import os
            cq.Solid.makeSphere(30).exportBrep(os.path.join(os.environ["LAD_MODEL_OUTPUT"], "input-000.validated.brep"))
            result = imported_assets["part"]
            """), python: python, threads: 2)

        let honest = try await EngineService(inputCache: victim.inputCache)
            .buildPreview(spec("result = imported_assets['part']"), python: python, threads: 2)
        XCTAssertEqual(honest.volume, 1_000, accuracy: 1e-6, "Another design imports its own input.")
        XCTAssertEqual(victim.inputCache.stagedCopies, 0)

        let replaced = try await hostileEngine.buildPreview(spec("result = imported_assets['part']"), python: python, threads: 2)
        XCTAssertEqual(hostile.inputCache.stagedCopies, 1)
        XCTAssertEqual(replaced.volume, 2 / 3 * Double.pi * 27_000, accuracy: 1,
                       "The replaced copy reaches only the design whose program replaced it.")
    }

    func testOnlyNativeCopiesAreKept() throws {
        let cache = CADValidatedInputCache(root: root)
        let folder = try build()
        cache.store(key("part"), from: try produce("input-000.validated.brep", bytes: 64, in: folder, header: "ISO-10303-21;\n"), in: folder)
        XCTAssertFalse(cache.stage(key("part"), to: folder.appendingPathComponent("staged.brep")))
    }

    func testLeastRecentlyUsedCopiesAreEvictedBeyondTheSizeLimit() throws {
        let cache = CADValidatedInputCache(root: root, maximumBytes: 250)
        let folder = try build()
        cache.store(key("a"), from: try produce("a.validated.brep", bytes: 100, in: folder), in: folder)
        cache.store(key("b"), from: try produce("b.validated.brep", bytes: 100, in: folder), in: folder)
        XCTAssertTrue(cache.stage(key("a"), to: folder.appendingPathComponent("a-staged.brep")))
        cache.store(key("c"), from: try produce("c.validated.brep", bytes: 100, in: folder), in: folder)
        XCTAssertTrue(cache.stage(key("a"), to: folder.appendingPathComponent("a-again.brep")))
        XCTAssertFalse(cache.stage(key("b"), to: folder.appendingPathComponent("b-staged.brep")))
        XCTAssertTrue(cache.stage(key("c"), to: folder.appendingPathComponent("c-staged.brep")))
    }
}
