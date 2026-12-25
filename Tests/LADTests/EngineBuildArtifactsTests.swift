import Darwin
import Foundation
import XCTest
@testable import LAD

final class EngineBuildArtifactsTests: XCTestCase {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-artifact-owner-test-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func preview(artifacts: EngineBuildArtifacts) -> PreviewMesh {
        var preview = PreviewMesh(vertices: [], triangles: [], edges: [], bounds: [0, 0, 0, 1, 1, 1],
            volume: 1, area: 6, solids: 1, faces: 6, buildSeconds: 0, threads: 1,
            stepPath: artifacts.folder.appendingPathComponent("model.step").path,
            brepPath: artifacts.folder.appendingPathComponent("model.brep").path)
        preview.buildArtifacts = artifacts
        return preview
    }

    private func waitForRemoval(_ folder: URL) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            if !FileManager.default.fileExists(atPath: folder.path) { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("CAD scratch files remained after their last session owner was released: \(folder.path)")
    }

    func testPreviewCopiesRetainArtifactsAndCodableDoesNotGrantOwnership() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        var owner: EngineBuildArtifacts? = try .create(in: root, token: UUID(), containsSTEP: false)
        let folder = try XCTUnwrap(owner?.folder)
        var first: PreviewMesh? = preview(artifacts: try XCTUnwrap(owner))
        var second = first
        let data = try JSONEncoder().encode(try XCTUnwrap(first))
        let decoded = try JSONDecoder().decode(PreviewMesh.self, from: data)
        XCTAssertNil(decoded.buildArtifacts)
        owner = nil
        first = nil
        XCTAssertNotNil(second?.buildArtifacts)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertEqual(EngineBuildArtifacts.removeAbandoned(in: root), 0)
        second = nil
        try await waitForRemoval(folder)
        XCTAssertEqual(decoded.brepPath, folder.appendingPathComponent("model.brep").path)
    }

    func testNestedFolderKeepsItsParentUntilReleased() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        var parent: EngineBuildArtifacts? = try .create(in: root, token: UUID(), containsSTEP: false)
        let outer = try XCTUnwrap(parent?.folder)
        var child: EngineBuildArtifacts? = try .create(inside: try XCTUnwrap(parent), token: UUID())
        XCTAssertEqual(try XCTUnwrap(child).folder.deletingLastPathComponent().path, outer.path)
        parent = nil
        XCTAssertEqual(EngineBuildArtifacts.removeAbandoned(in: root), 0, "A request folder keeps its worker's scratch root.")
        child = nil
        try await waitForRemoval(outer)
    }

    func testWorkerInheritedLeasePreventsCleanupAfterHostOwnerIsReleased() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        var owner: EngineBuildArtifacts? = try .create(in: root, token: UUID(), containsSTEP: false)
        let folder = try XCTUnwrap(owner?.folder)
        let input = try XCTUnwrap(owner).workerInput()
        let worker = Process()
        worker.executableURL = URL(fileURLWithPath: "/bin/sleep")
        worker.arguments = ["30"]
        worker.standardInput = input
        try worker.run()
        defer { if worker.isRunning { worker.terminate(); worker.waitUntilExit() } }
        try input.close()
        owner = nil
        XCTAssertEqual(EngineBuildArtifacts.removeAbandoned(in: root), 0,
                       "A worker that outlives LAD still owns its build directory.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        worker.terminate()
        worker.waitUntilExit()
        _ = EngineBuildArtifacts.removeAbandoned(in: root)
        try await waitForRemoval(folder)
    }

    /// A process LAD starts as a build's last owner lets go shares the build's
    /// lease for a moment. The folder goes once the lease is free.
    func testAFolderWhoseLeaseIsHeldAsItIsReleasedGoesOnceTheLeaseIsFree() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        var owner: EngineBuildArtifacts? = try .create(in: root, token: UUID(), containsSTEP: false)
        let folder = try XCTUnwrap(owner?.folder)
        let held = try XCTUnwrap(owner).workerInput()
        owner = nil
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path), "A held lease keeps its folder.")
        try held.close()
        try await waitForRemoval(folder)
    }

    /// Whatever a program did to its files, LAD deletes them all and nothing
    /// outside the folder changes.
    func testFoldersThatResistDeletionAreRemovedWithoutFollowingLinks() async throws {
        let root = try directory()
        defer { HostileFolder.remove(root) }
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let kept = outside.appendingPathComponent("kept")
        try Data("kept".utf8).write(to: kept)
        XCTAssertEqual(chmod(outside.path, 0o500), 0)
        XCTAssertEqual(chflags(kept.path, UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(kept.path, 0); chmod(outside.path, 0o700) }

        func litter(_ folder: URL) throws {
            let manager = FileManager.default
            let hidden = folder.appendingPathComponent("hidden"), inner = hidden.appendingPathComponent("inner")
            try manager.createDirectory(at: inner, withIntermediateDirectories: true)
            let locked = inner.appendingPathComponent("locked")
            try Data(count: 10).write(to: locked)
            try manager.linkItem(at: locked, to: folder.appendingPathComponent("second name"))
            try manager.createSymbolicLink(at: folder.appendingPathComponent("folder link"), withDestinationURL: outside)
            try manager.createSymbolicLink(at: inner.appendingPathComponent("file link"), withDestinationURL: kept)
            try HostileFolder.nest(in: hidden)
            XCTAssertEqual(chflags(locked.path, UInt32(UF_IMMUTABLE)), 0)
            XCTAssertEqual(chmod(inner.path, 0), 0)
            XCTAssertEqual(chflags(inner.path, UInt32(UF_APPEND)), 0)
            XCTAssertEqual(chmod(hidden.path, 0o300), 0)
        }
        var owner: EngineBuildArtifacts? = try .create(in: root, token: UUID(), containsSTEP: false)
        let folder = try XCTUnwrap(owner?.folder)
        try litter(folder)
        try Data(count: 1).write(to: folder.appendingPathComponent("model.brep"))
        owner?.discardAll(except: ["model.brep"])
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)), ["model.brep", ".lad-build-lease"])
        try litter(folder)
        owner = nil
        try await waitForRemoval(folder)

        XCTAssertEqual(try Data(contentsOf: kept), Data("kept".utf8))
        var info = stat()
        XCTAssertEqual(lstat(kept.path, &info), 0)
        XCTAssertEqual(info.st_flags & UInt32(UF_IMMUTABLE), UInt32(UF_IMMUTABLE))
        XCTAssertEqual(lstat(outside.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o500)
    }

    /// LAD can quit during a removal. What is left then must still have its
    /// marker, or no later cleanup removes it.
    func testARemovalDeletesTheMarkerLast() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        for _ in 0..<20 {
            var owner: EngineBuildArtifacts? = try .create(in: root, token: UUID(), containsSTEP: false)
            let folder = try XCTUnwrap(owner?.folder)
            for number in 0..<200 { try Data().write(to: folder.appendingPathComponent("file-\(number)")) }
            let marker = folder.appendingPathComponent(".lad-build-lease").path
            XCTAssertTrue(FileManager.default.fileExists(atPath: marker))
            owner = nil
            let deadline = ContinuousClock.now + .seconds(20)
            while access(marker, F_OK) == 0, ContinuousClock.now < deadline {}
            XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [], [])
        }
    }

    func testUnmarkedAndSymlinkedDirectoriesArePreserved() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("LAD-build-\(UUID())")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let external = root.appendingPathComponent("unrelated")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: false)
        let link = root.appendingPathComponent("LAD-build-\(UUID())")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)
        XCTAssertEqual(EngineBuildArtifacts.removeAbandoned(in: root), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: external.path))
    }

    @MainActor
    func testPreparationAndRuntimeFailuresReleasePartiallyWrittenBuilds() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = EngineService(temporaryDirectory: root)
        let source = Data("ISO-10303-21;\nEND-ISO-10303-21;\n".utf8)
        let spec = ModelSpec(title: "Failure", summary: "Partially staged input", units: "mm", script: "result = None",
            sourceSTEP: source, inputAssets: [CADInputAsset(id: "invalid", name: "input.obj", format: "obj", data: Data())])
        do {
            _ = try await engine.buildPreview(spec, python: "/missing/python", threads: 1)
            XCTFail("The invalid input must fail during staging.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("imported geometry input")) }
        do {
            _ = try await engine.runtimeInfo(python: "/usr/bin/false", threads: 1)
            XCTFail("The worker must fail before returning runtime metadata.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("could not inspect")) }
        for folder in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            try await waitForRemoval(folder)
        }
    }

    @MainActor
    func testCancellationBeforeLaunchReleasesScratchDirectory() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = EngineService(temporaryDirectory: root)
        let task = Task { try await engine.buildPreview(.bracket, python: "/missing/python", threads: 1) }
        task.cancel()
        do { _ = try await task.value; XCTFail("The canceled build must not launch.") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        for folder in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            try await waitForRemoval(folder)
        }
    }

    @MainActor
    func testNativePreviewSurvivesServiceReleaseUntilItsLastCopyIsDiscarded() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to verify native artifact lifetime.")
        }
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        var engine: EngineService? = EngineService(temporaryDirectory: root)
        var first: PreviewMesh? = try await engine!.buildPreview(.bracket, python: EngineService.defaultPython, threads: 2)
        let folder = try XCTUnwrap(first?.buildArtifacts?.folder)
        var second = first
        engine = nil
        first = nil
        // A validated preview carries its own trusted native ownership, even
        // when another service exports it after the producing service closes.
        let exported = try await EngineService(temporaryDirectory: root).exportSTEP(
            try XCTUnwrap(second), python: EngineService.defaultPython, threads: 2)
        XCTAssertTrue(exported.starts(with: Data("ISO-10303-21;".utf8)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        second = nil
        try await waitForRemoval(folder)
        for remaining in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            try await waitForRemoval(remaining)
        }
    }

    @MainActor
    func testNativeCancellationStopsWorkerBeforeRemovingItsDirectory() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to verify native worker cancellation.")
        }
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = EngineService(temporaryDirectory: root)
        let spec = ModelSpec(title: "Cancellation", summary: "Wait until explicitly canceled", units: "mm", script: """
        from pathlib import Path
        import os, time
        Path(os.environ['LAD_MODEL_OUTPUT']).joinpath('started').write_text('ready')
        time.sleep(30)
        result = cq.Solid.makeBox(1, 1, 1)
        """)
        let task = Task { try await engine.buildPreview(spec, python: EngineService.defaultPython, threads: 2) }
        var runningFolder: URL?
        for _ in 0..<150 {
            let folders = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            if let folder = folders.first(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent("started").path) }) {
                runningFolder = folder
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        task.cancel()
        do { _ = try await task.value; XCTFail("The running worker must be canceled.") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        let folder = try XCTUnwrap(runningFolder, "The worker must have entered its generated program before cancellation.")
        try await waitForRemoval(folder)
    }
}
