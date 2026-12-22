import Foundation
import XCTest
@testable import LAD

/// A sandboxed program is stopped once what it writes, its build folder or its
/// memory footprint outgrows the engine's limits. Tests lower the limits rather
/// than exhaust real disk or memory.
final class EngineResourceLimitsTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-resource-limits-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        HostileFolder.remove(root)
    }

    func testFolderCountSkipsLinksAndStopsAboveItsCeiling() throws {
        let folder = root.appendingPathComponent("build", isDirectory: true)
        let elsewhere = root.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("nested"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        try Data(count: 1_000).write(to: elsewhere.appendingPathComponent("private.bin"))
        for name in ["a", "b", "nested/c"] { try Data(count: 10).write(to: folder.appendingPathComponent(name)) }
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link"), withDestinationURL: elsewhere)
        XCTAssertEqual(EngineOutputEntries(of: folder), .count(5))
        XCTAssertEqual(EngineOutputEntries(of: folder, stoppingAbove: 5), .count(5))
        XCTAssertEqual(EngineOutputEntries(of: folder, stoppingAbove: 1), .count(2),
                       "Counting stops at the first entry over the ceiling.")
    }

    func testAFolderThatHidesItsContentsIsNotCountedAsEmpty() throws {
        for mode in [mode_t(0), 0o300, 0o400] {
            let folder = root.appendingPathComponent("build-\(mode)", isDirectory: true)
            let hidden = folder.appendingPathComponent("hidden")
            try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
            try Data(count: 10).write(to: hidden.appendingPathComponent("a"))
            XCTAssertEqual(chmod(hidden.path, mode), 0)
            defer { chmod(hidden.path, 0o700) }
            XCTAssertEqual(EngineOutputEntries(of: folder), .unreadable, "Mode \(String(mode, radix: 8))")
        }
        let deep = root.appendingPathComponent("deep", isDirectory: true)
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: false)
        try HostileFolder.nest(in: deep)
        defer { HostileFolder.remove(deep) }
        XCTAssertEqual(EngineOutputEntries(of: deep), .unreadable, "A path cannot name everything nested this deeply.")
    }

    func testEachImportedInputAddsRoomForItsCopy() {
        XCTAssertEqual(EngineResourceLimits.inputCopyBytes(forInputs: []), 0)
        XCTAssertEqual(EngineResourceLimits.inputCopyBytes(forInputs: [1_000]), 4_064_000)
        XCTAssertEqual(EngineResourceLimits.inputCopyBytes(forInputs: [100_000_000, 1_000]), 512_000_000 + 4_064_000,
                       "A copy never exceeds the 512 MB file limit.")
    }

    @MainActor
    func testAnExampleBuildsWithinTheStandardLimitsAndItsPreparedSuccessorIsWatched() async throws {
        try requireRuntime()
        let engine = EngineService()
        XCTAssertEqual(engine.resourceLimits, .standard)
        let source = ResourcePaths.root.appendingPathComponent("Examples/lofted-shell.json")
        let example = try JSONDecoder().decode(ModelSpec.self, from: Data(contentsOf: source))
        let preview = try await engine.buildPreview(example, python: EngineService.defaultPython, threads: 2)
        XCTAssertEqual(preview.solids, 2)
        XCTAssertNotNil(preview.validatedHash)

        let deadline = ContinuousClock.now + .seconds(60)
        while !engine.hasPreparedBuildWorker, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(engine.hasPreparedBuildWorker)
        engine.resourceLimits.outputEntries = 200
        try await assertStopped(engine, saying: "created more than 200 files", program: """
            import os, time
            folder = os.environ["LAD_MODEL_OUTPUT"]
            deadline = time.monotonic() + 60
            count = 0
            while time.monotonic() < deadline:
                open(os.path.join(folder, f"junk-{count}"), "w").close()
                count += 1
            result = cq.Solid.makeBox(1, 1, 1)
            """)
        XCTAssertEqual(engine.preparedBuilds, 1, "The prepared worker ran the stopped program.")
    }

    @MainActor
    func testAProgramWritingTooManyBytesIsStopped() async throws {
        try requireRuntime()
        let engine = EngineService()
        engine.resourceLimits.outputBytes = 64_000_000
        try await assertStopped(engine, saying: "wrote more than 64 MB of files", program: """
            import os, time
            folder = os.environ["LAD_MODEL_OUTPUT"]
            deadline = time.monotonic() + 60
            chunk = b"x" * 4_000_000
            count = 0
            while time.monotonic() < deadline:
                with open(os.path.join(folder, f"junk-{count}.bin"), "wb") as stream:
                    stream.write(chunk)
                count += 1
                time.sleep(0.02)
            result = cq.Solid.makeBox(1, 1, 1)
            """)
    }

    /// Space a program takes without leaving a file LAD can see counts too. The
    /// programs ignore the signal that asks them to stop.
    @MainActor
    func testAProgramCannotHideWhatItWrites() async throws {
        try requireRuntime()
        for (place, write) in [
            ("deleted files", """
                stream = open(f"junk-{count}", "wb"); os.unlink(stream.name); stream.write(chunk); stream.flush(); kept.append(stream)
            """), ("resource forks", """
                open("small", "a").close()
                with open("small/..namedfork/rsrc", "ab") as stream: stream.write(chunk)
            """), ("replaced files", """
                with open("junk", "wb") as stream: stream.write(chunk)
                os.unlink("junk")
            """)] {
            let engine = EngineService(temporaryDirectory: root)
            engine.resourceLimits.outputBytes = 48_000_000
            try await assertStopped(engine, saying: "wrote more than 48 MB of files", program: """
                import os, signal, time
                signal.signal(signal.SIGTERM, signal.SIG_IGN)
                os.chdir(os.environ["LAD_MODEL_OUTPUT"])
                deadline = time.monotonic() + 30
                chunk, kept, count = b"x" * 4_000_000, [], 0
                while time.monotonic() < deadline and count < 60:
                \(write)
                    count += 1
                    time.sleep(0.05)
                result = cq.Solid.makeBox(1, 1, 1)
                """)
            try await assertRemoved("after a program wrote \(place)")
        }
    }

    @MainActor
    func testAProgramHidingFilesInAnUnreadableFolderIsStoppedAndEverythingItLeftIsDeleted() async throws {
        try requireRuntime()
        let engine = EngineService(temporaryDirectory: root)
        try await assertStopped(engine, message: "The CAD engine stopped this design because it created a folder LAD cannot read.", program: """
            import os, signal, stat, time
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            os.chdir(os.environ["LAD_MODEL_OUTPUT"])
            os.mkdir("hidden", 0o300)
            for _ in range(12):
                open("hidden/a", "w").close()
                os.chflags("hidden/a", stat.UF_IMMUTABLE)
                os.chdir("hidden")
                os.mkdir("hidden", 0o300)
            deadline = time.monotonic() + 30
            while time.monotonic() < deadline: time.sleep(0.05)
            result = cq.Solid.makeBox(1, 1, 1)
            """)
        try await assertRemoved("after a program hid files")
    }

    /// A build that succeeds leaves only what LAD keeps, and nothing once
    /// released, whatever its program did to its folder.
    @MainActor
    func testAProgramCannotLeaveFilesLADCannotDelete() async throws {
        try requireRuntime()
        let engine = EngineService(temporaryDirectory: root)
        let spec = ModelSpec(title: "Litter", summary: "Leaves files that resist deletion.", units: "mm", script: """
            import fcntl, os, stat
            output = os.environ["LAD_MODEL_OUTPUT"]
            os.chdir(output)
            lease = ".lad-build-lease"
            contents = open(lease).read()
            for attack in (lambda: os.unlink(lease), lambda: os.unlink(lease.upper()), lambda: os.rename(lease, "moved"),
                           lambda: os.chmod(lease, 0), lambda: os.link(lease, "second"), lambda: open(lease, "r+"),
                           lambda: os.write(0, b"x"), lambda: os.ftruncate(0, 0), lambda: os.chmod(output, 0)):
                try: attack()
                except OSError: pass
                else: raise AssertionError("A program changed LAD's lease or folder.")
            fcntl.flock(0, fcntl.LOCK_UN)
            assert open(lease).read() == contents
            os.makedirs("locked/inner")
            open("locked/inner/file", "w").close()
            os.chflags("locked/inner/file", stat.UF_IMMUTABLE)
            os.chflags("locked/inner", stat.UF_IMMUTABLE)
            os.chflags(output, stat.UF_IMMUTABLE)
            os.chflags(output, 0)
            result = cq.Solid.makeBox(1, 1, 1)
            """)
        var preview: PreviewMesh? = try await engine.buildPreview(spec, python: EngineService.defaultPython, threads: 1)
        let folder = try XCTUnwrap(preview?.buildArtifacts?.folder)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)), ["model.brep", ".lad-build-lease"])
        preview = nil
        try await assertRemoved("after a build littered")
    }

    @MainActor
    func testAProgramUsingTooMuchMemoryIsStopped() async throws {
        try requireRuntime()
        let engine = EngineService()
        engine.resourceLimits.memoryBytes = 768 << 20
        try await assertStopped(engine, saying: "used more than 768 MB of memory", program: """
            import time
            chunks = []
            deadline = time.monotonic() + 60
            while time.monotonic() < deadline and len(chunks) < 64:
                chunks.append(bytearray(32_000_000))
                time.sleep(0.01)
            result = cq.Solid.makeBox(1, 1, 1)
            """)
    }

    @MainActor
    private func assertStopped(_ engine: EngineService, saying phrase: String, program: String,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        try await assertStopped(engine, message: "The CAD engine stopped this design after it \(phrase). Simplify the design and try again.",
                                program: program, file: file, line: line)
    }

    @MainActor
    private func assertStopped(_ engine: EngineService, message: String, program: String,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        let spec = ModelSpec(title: "Runaway", summary: "Outgrows its resource limits.", units: "mm", script: program)
        do {
            _ = try await engine.buildPreview(spec, python: EngineService.defaultPython, threads: 1)
            XCTFail("A program over its limit must be stopped.", file: file, line: line)
        } catch let failure as EngineBuildFailure {
            XCTAssertEqual(failure.kind, .resources, failure.message, file: file, line: line)
            XCTAssertFalse(failure.isRepairable, file: file, line: line)
            XCTAssertEqual(failure.message, message, file: file, line: line)
        }
    }

    /// Every build folder the engine made in `root`, except its next build's.
    @MainActor
    private func assertRemoved(_ occasion: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        var left: [String] = []
        for _ in 0..<500 {
            left = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { name in
                name.hasPrefix("LAD-build-") && !FileManager.default.fileExists(atPath: root.appendingPathComponent(name + "/start").path)
            }
            if left.isEmpty { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Build folders remained \(occasion): \(left)", file: file, line: line)
    }

    private func requireRuntime() throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to run native CAD engine tests.")
        }
    }
}

/// Folders as a hostile program leaves them.
enum HostileFolder {
    /// Nest folders in `folder` until no path can name the innermost ones.
    static func nest(in folder: URL) throws {
        var parent = open(folder.path, O_RDONLY)
        let name = String(repeating: "d", count: 200)
        for _ in 0..<12 {
            guard parent >= 0, mkdirat(parent, name, 0o700) == 0 else { throw POSIXError(.EIO) }
            let child = openat(parent, name, O_RDONLY)
            close(parent)
            parent = child
        }
        close(parent)
    }

    /// Tidy up after a test whatever its outcome.
    static func remove(_ folder: URL) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", #"chmod -R u+rwx "$1"; chflags -R 0 "$1"; chmod -R u+rwx "$1"; rm -rf "$1""#, "sh", folder.path]
        task.standardError = FileHandle.nullDevice
        try? task.run()
        task.waitUntilExit()
    }
}
