import CryptoKit
import Foundation
import XCTest
@testable import LAD

@_silgen_name("flock")
private func lockTestFile(_ descriptor: Int32, _ operation: Int32) -> Int32

final class CADRuntimeManagerTests: XCTestCase {
    func testManifestRejectsTraversalAndIncompatibleArchitecture() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        for (identifier, architecture) in [("../outside", CADRuntimePayload.hostArchitecture),
                                            ("..", CADRuntimePayload.hostArchitecture), ("valid", "unsupported")] {
            try writeManifest(in: folder, identifier: identifier, architecture: architecture)
            XCTAssertThrowsError(try CADRuntimePayload.load(from: folder))
        }
        try writeManifest(in: folder)
        XCTAssertEqual(try CADRuntimePayload.load(from: folder).identifier, "test-runtime")
    }

    func testIntegrityFailureNeverPublishesAnInstallation() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeManifest(in: folder)
        try Data("invalid archive".utf8).write(to: folder.appendingPathComponent("payload.tar.gz"))
        let root = folder.appendingPathComponent("Runtimes")
        let stale = root.appendingPathComponent(".install-\(UUID())")
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        try Data("interrupted extraction".utf8).write(to: stale.appendingPathComponent("partial-runtime"))
        let unrelated = root.appendingPathComponent(".install-user-data")
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: false)
        XCTAssertThrowsError(try CADRuntimeInstaller.install(payloadDirectory: folder, installationRoot: root)) { error in
            XCTAssertTrue(error.localizedDescription.contains("integrity check"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("test-runtime").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), [".install-user-data", ".install.lock"])
    }

    @MainActor
    func testPreparationFailureIsObservableAndCanBeRetried() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let manager = CADRuntimeManager(payloadDirectory: folder, installationRoot: folder.appendingPathComponent("Runtimes"))
        XCTAssertEqual(manager.phase, .idle)
        for _ in 0..<2 {
            do {
                _ = try await manager.ensureReady()
                XCTFail("A missing payload must fail closed")
            } catch {
                guard case .failed(let message) = manager.phase else { return XCTFail("Failure must be visible") }
                XCTAssertTrue(message.contains("bundled CAD runtime"))
            }
        }
    }

    @MainActor
    func testCanceledConsumerDoesNotBeginPreparationOrValidateAnOverride() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let manager = CADRuntimeManager(payloadDirectory: folder, installationRoot: folder.appendingPathComponent("Runtimes"))
        let preparation = Task { try await manager.ensureReady() }
        preparation.cancel()
        do { _ = try await preparation.value; XCTFail("A canceled consumer must not prepare a runtime") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(manager.phase, .idle)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        let resolution = Task { try await CADRuntimeManager.resolvePython("/missing/python") }
        resolution.cancel()
        do { _ = try await resolution.value; XCTFail("Cancellation must precede override validation") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
    }

    @MainActor
    func testOnlyThePackagedAppInstallsRuntimesAmongTheUsersFiles() throws {
        let user = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first).path + "/"
        XCTAssertFalse(CADRuntimeManager.defaultInstallationRoot.path.hasPrefix(user))
        XCTAssertFalse(EngineService.defaultPython.hasPrefix(user))

        let resources = try temporaryFolder()
        let former = ProcessInfo.processInfo.environment["LAD_ROOT"]
        setenv("LAD_ROOT", resources.path, 1)
        defer {
            if let former { setenv("LAD_ROOT", former, 1) } else { unsetenv("LAD_ROOT") }
            try? FileManager.default.removeItem(at: resources)
        }
        XCTAssertFalse(CADRuntimeManager.defaultInstallationRoot.path.hasPrefix(user))
        let packaged = resources.appendingPathComponent("CADRuntime", isDirectory: true)
        try FileManager.default.createDirectory(at: packaged, withIntermediateDirectories: false)
        try writeManifest(in: packaged)
        XCTAssertEqual(CADRuntimeManager.bundledPayloadDirectory.path, packaged.path)
        XCTAssertEqual(CADRuntimeManager.defaultInstallationRoot.path, user + "LAD/Runtimes")
    }

    @MainActor
    func testOfflineInstallationCoalescesAndSurvivesPayloadRemoval() async throws {
        let payload = CADRuntimeManager.bundledPayloadDirectory
        guard FileManager.default.fileExists(atPath: payload.appendingPathComponent("manifest.json").path) else {
            throw XCTSkip("Run Scripts/setup.sh to prepare the standalone CAD payload")
        }
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let copiedPayload = folder.appendingPathComponent("payload with spaces")
        try FileManager.default.createDirectory(at: copiedPayload, withIntermediateDirectories: true)
        for name in ["manifest.json", "payload.tar.gz"] {
            try FileManager.default.copyItem(at: payload.appendingPathComponent(name), to: copiedPayload.appendingPathComponent(name))
        }
        let root = folder.appendingPathComponent("Application Support/Runtimes")
        let manager = CADRuntimeManager(payloadDirectory: copiedPayload, installationRoot: root)
        async let first = manager.ensureReady()
        async let second = manager.ensureReady()
        let paths = try await [first, second]
        XCTAssertEqual(paths[0], paths[1])
        XCTAssertEqual(manager.phase, .ready)
        let python = URL(fileURLWithPath: paths[0])
        let installed = python.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bytecodeMarker = installed.appendingPathComponent(".bytecode-ready")
        XCTAssertTrue(FileManager.default.fileExists(atPath: bytecodeMarker.path))
        let version = try CADRuntimePayload.load(from: payload).pythonVersion.split(separator: ".").prefix(2).joined(separator: ".")
        let caches = installed.appendingPathComponent("python/lib/python\(version)/site-packages/cadquery/__pycache__")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: caches.path).contains { $0.hasPrefix("__init__.") && $0.hasSuffix(".pyc") })
        let config = try String(contentsOf: installed.appendingPathComponent("venv/pyvenv.cfg"))
        XCTAssertTrue(config.contains(installed.appendingPathComponent("python/bin").path))
        XCTAssertFalse(config.contains(".install-"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".install-") }, [])
        // A new process/manager must reuse a complete installation without its
        // archive, network, source checkout interpreter or environment setup.
        try FileManager.default.removeItem(at: copiedPayload.appendingPathComponent("payload.tar.gz"))
        // An installation whose bytecode an earlier version of LAD prepared is
        // completed offline.
        let hash = try CADRuntimePayload.load(from: payload).sha256
        try "1:\(hash)".write(to: bytecodeMarker, atomically: true, encoding: .utf8)
        let scipy = installed.appendingPathComponent("python/lib/python\(version)/site-packages/scipy/__pycache__")
        try FileManager.default.removeItem(at: scipy)
        let reopened = CADRuntimeManager(payloadDirectory: copiedPayload, installationRoot: root)
        let reopenedPath = try await reopened.ensureReady()
        XCTAssertEqual(reopenedPath, paths[0])
        XCTAssertEqual(try String(contentsOf: bytecodeMarker, encoding: .utf8), "2:\(hash)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: scipy.path))
        // No worker compiles a module of the runtime, whatever the engine imports.
        let process = Process(), output = Pipe()
        process.executableURL = python
        process.arguments = ["-I", "-B", "-c", """
        import ast, importlib, sys, sysconfig
        from importlib.util import cache_from_source
        from pathlib import Path
        library = Path(sysconfig.get_path("stdlib"))
        for file in library.rglob("*.py"):
            if not {"test", "tests"} & set(file.relative_to(library).parts[:-1]):
                assert Path(cache_from_source(str(file))).exists(), f"No bytecode for {file}"
        compiled = []
        sys.addaudithook(lambda event, args: compiled.append(args[1]) if event == "compile" and str(args[1]).endswith(".py") else None)
        engine = Path(sys.argv[1])
        own = {file.stem for file in engine.glob("*.py")}
        for file in sorted(engine.glob("*.py")):
            for node in ast.walk(ast.parse(file.read_text())):
                if isinstance(node, ast.Import):
                    names = [(name.name, None) for name in node.names]
                elif isinstance(node, ast.ImportFrom) and not node.level:
                    names = [(node.module, name.name) for name in node.names]
                else:
                    continue
                for module, member in names:
                    if module.split(".")[0] in own: continue
                    imported = importlib.import_module(module)
                    if member and not hasattr(imported, member): importlib.import_module(f"{module}.{member}")
        assert "scipy" in sys.modules and "cadquery" in sys.modules
        assert not compiled, compiled
        print(sys.base_prefix)
        print(sys.modules["cadquery"].__file__)
        """, ResourcePaths.root.appendingPathComponent("Engine").path]
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardOutput = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        for line in text.split(separator: "\n") {
            let resolved = URL(fileURLWithPath: String(line)).resolvingSymlinksInPath().path
            XCTAssertTrue(resolved.hasPrefix(installed.resolvingSymlinksInPath().path), text)
        }
    }

    func testAnInstallationInterruptedWhileItsBytecodeIsWrittenIsKept() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        // This interpreter makes the environment, and then lists what is
        // installed when it is asked to write the bytecode.
        let bin = folder.appendingPathComponent("python/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let python = bin.appendingPathComponent("python3")
        try Data("""
        #!/bin/sh
        if [ "$4" = venv ]; then
            for last; do :; done
            mkdir -p "$last/bin" && cp "$0" "$last/bin/python"
        else
            ls -A > installed.txt
        fi
        """.utf8).write(to: python)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        let archive = folder.appendingPathComponent("payload.tar.gz"), tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-czf", archive.path, "-C", folder.path, "python"]
        try tar.run()
        tar.waitUntilExit()
        let hash = SHA256.hash(data: try Data(contentsOf: archive)).map { String(format: "%02x", $0) }.joined()
        try writeManifest(in: folder, sha256: hash)
        let root = folder.appendingPathComponent("Runtimes")
        _ = try CADRuntimeInstaller.install(payloadDirectory: folder, installationRoot: root)
        let installed = root.appendingPathComponent("test-runtime"), seen = installed.appendingPathComponent("installed.txt")
        XCTAssertTrue(try String(contentsOf: seen, encoding: .utf8).split(separator: "\n").contains(".ready"))
        // The next start needs no archive to write what is still missing.
        for file in [archive, seen, installed.appendingPathComponent(".bytecode-ready")] { try FileManager.default.removeItem(at: file) }
        _ = try CADRuntimeInstaller.install(payloadDirectory: folder, installationRoot: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: seen.path))
    }

    /// `Scripts/test.sh` runs this test before the others, to install the runtime.
    @MainActor
    func testTheRuntimeOfTheTestsIsReady() async throws {
        let python = try await CADRuntimeManager.shared.ensureReady()
        XCTAssertEqual(python, EngineService.defaultPython)
    }

    @MainActor
    func testManagedRuntimeBuildsMeasuresAndExportsInsideNativeSandbox() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 outside an enclosing sandbox to verify the managed runtime")
        }
        let python = try await CADRuntimeManager.shared.ensureReady()
        XCTAssertEqual(python, EngineService.defaultPython)
        XCTAssertTrue(python.hasPrefix(CADRuntimeManager.defaultInstallationRoot.path))
        let engine = EngineService()
        let program = """
        cq.Sketch().segment((0,0),(10,0),tag='line').constrain('line','Fixed',None).solve()
        base = cq.Workplane('XY').box(20,15,6).edges('|Z').fillet(1)
        result = base.faces('>Z').workplane().text('L',3,0.5,combine=True)
        """
        let spec = ModelSpec(title: "Runtime verification", summary: "Fillet, solved sketch and native font construction.", units: "mm", script: program)
        let preview = try await engine.buildPreview(spec, python: python, threads: 2)
        XCTAssertEqual(preview.solids, 1)
        XCTAssertGreaterThan(preview.volume, 1700)
        let feature = try XCTUnwrap(preview.topology?.faces.first)
        let vertex = try XCTUnwrap(preview.topology?.vertices.first)
        let report = try await engine.measure(preview, features: [feature.id, vertex.id], solids: [], python: python, threads: 2)
        XCTAssertFalse(report.metrics.isEmpty)
        XCTAssertNotNil(report.metrics.first { $0.id == "pair:distance" })
        let step = try await engine.exportSTEP(preview, python: python, threads: 2)
        let imported = try await engine.previewSTEP(step, parts: preview.parts, python: python, threads: 2)
        XCTAssertEqual(imported.volume, preview.volume, accuracy: 1e-5)
        let workspace = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let tools = try CADAgentTools(directory: workspace, python: python, threads: 2, current: nil, currentPreview: nil, engine: engine)
        let metadata = try await tools.handle(name: "lad_runtime", arguments: [:]).metadata
        XCTAssertEqual(metadata["pythonExecutable"] as? String, python)
        let server = CADAgentBridge.codexServer(workspace: workspace, python: python,
                                                server: ResourcePaths.root.appendingPathComponent("Engine/agent_server.py"))
        XCTAssertTrue((server["command"] as? String)?.contains("venv/bin/python") == true)
    }

    func testSupersededRuntimesAreReclaimedExceptCurrentPreviousAndInUse() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = folder.appendingPathComponent("Runtimes")
        let now = Date()
        for (name, age) in [("current", 0.0), ("previous", 3600.0), ("older", 7200.0), ("held", 10_800.0), ("oldest", 14_400.0)] {
            try fakeRuntime(name, in: root, lastUsed: now.addingTimeInterval(-age))
        }
        let unrelated = root.appendingPathComponent(".install-user-data")
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: false)
        // Another process using a superseded runtime holds its shared use lock.
        let held = Darwin.open(root.appendingPathComponent("held/.in-use").path, O_RDWR | O_CREAT, 0o600)
        XCTAssertEqual(lockTestFile(held, LOCK_SH), 0)
        CADRuntimeInstaller.pruneSuperseded(installationRoot: root, current: "current")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(),
                       [".install-user-data", ".install.lock", "current", "held", "previous"])
        Darwin.close(held)
        CADRuntimeInstaller.pruneSuperseded(installationRoot: root, current: "current")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(),
                       [".install-user-data", ".install.lock", "current", "previous"])
    }

    func testInstallationRetainsItsRuntimeAndFinishesInterruptedReclaims() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeManifest(in: folder)
        let root = folder.appendingPathComponent("Runtimes")
        let runtime = try fakeRuntime("test-runtime", in: root, lastUsed: Date(timeIntervalSince1970: 0))
        let interrupted = root.appendingPathComponent(".superseded-\(UUID())")
        try FileManager.default.createDirectory(at: interrupted, withIntermediateDirectories: false)
        let python = try CADRuntimeInstaller.install(payloadDirectory: folder, installationRoot: root)
        XCTAssertEqual(URL(fileURLWithPath: python).resolvingSymlinksInPath(), runtime.appendingPathComponent("venv/bin/python").resolvingSymlinksInPath())
        XCTAssertFalse(FileManager.default.fileExists(atPath: interrupted.path))
        let used = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: runtime.appendingPathComponent(".last-used").path)[.modificationDate] as? Date)
        XCTAssertGreaterThan(used, Date().addingTimeInterval(-60))
        let probe = Darwin.open(runtime.appendingPathComponent(".in-use").path, O_RDWR)
        defer { Darwin.close(probe) }
        XCTAssertNotEqual(lockTestFile(probe, LOCK_EX | LOCK_NB), 0, "The installing process must hold its runtime")
        // A newer build keeps its own runtime and a more recently used one;
        // this process's runtime survives because it is still in use.
        try fakeRuntime("newer", in: root, lastUsed: Date())
        try fakeRuntime("recent", in: root, lastUsed: Date().addingTimeInterval(3600))
        CADRuntimeInstaller.pruneSuperseded(installationRoot: root, current: "newer")
        XCTAssertTrue(FileManager.default.fileExists(atPath: runtime.path))
    }

    @discardableResult
    private func fakeRuntime(_ name: String, in root: URL, lastUsed: Date) throws -> URL {
        let runtime = root.appendingPathComponent(name)
        let bin = runtime.appendingPathComponent("venv/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let python = bin.appendingPathComponent("python")
        try Data("#!/bin/sh\n".utf8).write(to: python)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        let hash = String(repeating: "0", count: 64)
        for (marker, contents) in [(".ready", hash), (".bytecode-ready", "2:\(hash)")] {
            let url = runtime.appendingPathComponent(marker)
            try contents.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: lastUsed], ofItemAtPath: url.path)
        }
        try FileManager.default.setAttributes([.modificationDate: lastUsed], ofItemAtPath: runtime.path)
        return runtime
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-runtime-test-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    private func writeManifest(in folder: URL, identifier: String = "test-runtime", architecture: String = CADRuntimePayload.hostArchitecture,
                               sha256: String = String(repeating: "0", count: 64)) throws {
        let payload = CADRuntimePayload(formatVersion: 1, identifier: identifier, architecture: architecture,
                                        pythonVersion: "3.11.18", archive: "payload.tar.gz", sha256: sha256)
        try JSONEncoder().encode(payload).write(to: folder.appendingPathComponent("manifest.json"))
    }
}
