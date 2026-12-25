import XCTest
@testable import LAD

final class EngineBuildFailureTests: XCTestCase {
    func testRepairFollowsTheFailureKindNotItsWording() {
        let reworded = EngineBuildFailure(kind: .design, message: "Your design did not survive validation.", report: "Fillet failed")
        XCTAssertTrue(reworded.isRepairable, "A reported design failure stays repairable whatever its message says.")
        XCTAssertEqual(EngineFailureDiagnostic.repairText(for: reworded), "Fillet failed")
        let formerlyRepairable = "The CAD engine could not build this design.\n\nLAD CAD engine: Fillet failed"
        for kind in [EngineBuildFailure.Kind.runtime, .sandbox, .timeout, .resources, .engine] {
            XCTAssertFalse(EngineBuildFailure(kind: kind, message: formerlyRepairable, report: "Fillet failed").isRepairable,
                           "\(kind) failures are never repaired, even with a design failure's wording.")
        }
    }

    func testWorkerDiagnosticsClassifyFailuresAndKeepTheirMessages() {
        func failure(_ text: String, reported: Bool = true, kind: String? = "design", sandboxed: Bool = true) -> EngineBuildFailure {
            let report = reported ? text.components(separatedBy: "LAD CAD engine:").last?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            return EngineBuildFailure(action: "build this design", sandboxed: sandboxed,
                                      diagnostic: .init(text: text, report: report, kind: reported ? kind : nil))
        }
        let design = failure("LAD CAD engine: Design failed STEP verification before acceptance.")
        XCTAssertEqual(design.kind, .design)
        XCTAssertEqual(design.localizedDescription,
                       "The CAD engine could not build this design.\n\nLAD CAD engine: Design failed STEP verification before acceptance.")
        XCTAssertEqual(design.report, "Design failed STEP verification before acceptance.")

        let missing = failure("LAD CAD engine: No module named 'cadquery'", kind: "runtime")
        XCTAssertEqual(missing.kind, .runtime)
        XCTAssertEqual(missing.localizedDescription,
                       "LAD’s CAD runtime is incomplete. Reinstall LAD and try again.\n\nLAD CAD engine: No module named 'cadquery'")
        // Python can miss a module before the worker is able to report it.
        XCTAssertEqual(failure("ModuleNotFoundError: No module named 'assembly_motion'", reported: false).kind, .runtime)
        let sandbox = failure("sandbox-exec: sandbox_apply: Operation not permitted", reported: false)
        XCTAssertEqual(sandbox.kind, .sandbox)
        XCTAssertTrue(sandbox.localizedDescription.hasPrefix("The macOS sandbox could not start this design."))
        XCTAssertEqual(failure("sandbox-exec: sandbox_apply: Operation not permitted", reported: false, sandboxed: false).kind, .engine)
        // The worker's classification decides, not the wording.
        for environment in ["LAD CAD engine: [Errno 1] Operation not permitted: '/Users'",
                            "LAD CAD engine: Fillet failed"] {
            XCTAssertEqual(failure(environment, kind: "runtime").kind, .runtime, environment)
            XCTAssertTrue(failure(environment, kind: "runtime").localizedDescription.hasPrefix("The CAD engine could not build this design."))
        }
        XCTAssertEqual(failure("LAD CAD engine: Python design at line 3: PermissionError: denied").kind, .design)
        for wording in ["ModuleNotFoundError: No module named 'trimesh'", "ValueError: sandbox_apply"] {
            let raised = failure("LAD CAD engine: Python design at line 3: \(wording)")
            XCTAssertEqual(raised.kind, .design, wording)
            XCTAssertEqual(raised.localizedDescription,
                           "The CAD engine could not build this design.\n\nLAD CAD engine: Python design at line 3: \(wording)")
        }
        XCTAssertEqual(failure("LAD CAD engine: Fillet failed", kind: nil).kind, .engine,
                       "A report without the worker's classification is not assumed to be the design's.")
        let crashed = failure("Segmentation fault: 11", reported: false)
        XCTAssertEqual(crashed.kind, .engine)
        XCTAssertEqual(crashed.localizedDescription, "The CAD engine could not build this design.\n\nSegmentation fault: 11")
        XCTAssertNil(crashed.report)
    }

    func testReportsComeFromTheReportFileOrTheWorkersLastStderrLine() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-build-failure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try EngineArtifact.canonicalDirectory(root)
        let noise = "warning: unrelated\nLAD CAD engine: earlier attempt\n"
        let fromStderr = EngineFailureDiagnostic.read(in: folder, stderr: noise + "LAD CAD engine:  Box is open \n")
        XCTAssertEqual(fromStderr.report, "Box is open")
        XCTAssertNil(EngineFailureDiagnostic.read(in: folder, stderr: "Killed: 9").report)
        XCTAssertNil(fromStderr.kind)
        try JSONSerialization.data(withJSONObject: ["formatVersion": 1, "message": "Fillet failed\n", "stage": "worker",
                                                    "failureKind": "design"])
            .write(to: folder.appendingPathComponent("error.json"))
        let fromFile = EngineFailureDiagnostic.read(in: folder, stderr: noise)
        XCTAssertEqual(fromFile.text, "LAD CAD engine: Fillet failed\n")
        XCTAssertEqual(fromFile.report, "Fillet failed")
        XCTAssertEqual(fromFile.kind, "design")
    }

    /// A crash is told from how the process ended. What the worker, or its
    /// program, wrote to stderr only says where in the design it was.
    func testACrashNamesTheProgramsLineAndIsTheDesignsFailure() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-build-failure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try EngineArtifact.canonicalDirectory(root)
        func assertFailure(_ log: String, signal: Int32 = SIGSEGV, _ kind: EngineBuildFailure.Kind, _ text: String, line: UInt = #line) {
            let failure = EngineBuildFailure(action: "build this design", sandboxed: true,
                                             diagnostic: EngineFailureDiagnostic.read(in: folder, stderr: log, signal: signal))
            XCTAssertEqual(failure.kind, kind, line: line)
            XCTAssertEqual(failure.message, "The CAD engine could not build this design.\n\n\(text)", line: line)
            XCTAssertNil(failure.report, line: line)
        }
        let worker = """
          File "/LAD/Engine/worker.py", line 955 in build_script
          File "/LAD/Engine/worker.py", line 9933 in <module>

        """
        let kernel = "  File \"/LAD/cadquery/occ_impl/shapes.py\", line 40 in extrudeLinear\n"
        let program = kernel + "  File \"<LAD model>\", line 7 in post\n  File \"<LAD model>\", line 12 in <module>\n" + worker
        let crash = "Fatal Python error: Segmentation fault\n\n", modules = "\nExtension modules: numpy.linalg (total: 1)\n"
        let crashed = crash + "Current thread 0x01 (most recent call first):\n" + program + modules
        assertFailure(crashed, .engine, "The CAD kernel crashed (segmentation fault).")

        XCTAssertEqual(mkfifo(folder.appendingPathComponent(".program").path, 0o600), 0)
        assertFailure(crashed, .design, "Python design at line 7: The CAD kernel crashed (segmentation fault).")
        assertFailure(crashed, signal: SIGBUS, .design, "Python design at line 7: The CAD kernel crashed (bus error).")
        let other = "  File \"<LAD model>\", line 30 in wait\n"
        assertFailure(crash + "Thread 0x02 (most recent call first):\n" + other + "\nCurrent thread 0x01 (most recent call first):\n"
                      + program + "\nThread 0x03 (most recent call first):\n" + other + modules,
                      .design, "Python design at line 7: The CAD kernel crashed (segmentation fault).")
        assertFailure(crash + "Current thread 0x02 (most recent call first):\n" + kernel + "\nThread 0x01 (most recent call first):\n"
                      + program, .design, "The CAD kernel crashed on the geometry the design returned (segmentation fault).")
        // One of the kernel's own threads crashed, after the program wrote of another crash.
        assertFailure(crash + "Current thread 0x01 (most recent call first):\n" + other + "\n" + crash + "Thread 0x01 (most recent call first):\n" + program + modules,
                      .design, "Python design at line 7: The CAD kernel crashed (segmentation fault).")
        assertFailure("noise" + "Current thread 0x01 (most recent call first):\n" + program, signal: SIGTRAP,
                      .design, "Python design at line 7: The CAD kernel crashed (trap).")
        assertFailure(crash + "Current thread 0x01 (most recent call first):\n" + kernel + worker + modules,
                      .design, "The CAD kernel crashed on the geometry the design returned (segmentation fault).")
        assertFailure(crash + "Current thread 0x01 (most recent call first):\n" + kernel + "  ...\n" + modules,
                      .design, "The CAD kernel crashed (segmentation fault).")
        let traceback = "Traceback (most recent call last):\n  File \"<LAD model>\", line 3, in <module>\nValueError\n"
        for noise in ["", traceback, "LAD CAD engine: No module named 'cadquery'", "sandbox-exec: sandbox_apply: denied"] {
            assertFailure(noise, signal: SIGABRT, .design, "The CAD kernel crashed (abort).")
            // macOS and other programs end processes with these.
            for signal in [SIGKILL, SIGTERM] {
                assertFailure(noise, signal: signal, .engine, "macOS or another program stopped the CAD engine before it finished.")
            }
        }
        XCTAssertEqual(EngineFailureDiagnostic.ended(by: SIGABRT, at: nil).text, "The CAD kernel crashed (abort).")
        // A crash on the way out does not hide what failed before.
        try JSONSerialization.data(withJSONObject: ["formatVersion": 1, "message": "Fillet failed", "failureKind": "design"])
            .write(to: folder.appendingPathComponent("error.json"))
        XCTAssertEqual(EngineFailureDiagnostic.read(in: folder, stderr: crashed, signal: SIGSEGV).report, "Fillet failed")
    }

    /// The failure of building `program`.
    @MainActor
    private func buildFailure(_ program: String, engine: EngineService? = nil, print: Bool = false,
                              line: UInt = #line) async throws -> EngineBuildFailure {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to run native CAD engine tests.")
        }
        let spec = ModelSpec(title: "Broken", summary: "A program that fails.", units: "mm", script: program)
        do { _ = try await (engine ?? EngineService()).buildPreview(spec, print: print, python: EngineService.defaultPython, threads: 1) }
        catch let failure as EngineBuildFailure { return failure }
        XCTFail("The failing program must not build.", line: line)
        throw CancellationError()
    }

    @MainActor
    func testAProgramErrorIsAReportedRepairableDesignFailure() async throws {
        let failure = try await buildFailure("raise ValueError('deliberate design failure')\n")
        XCTAssertEqual(failure.kind, .design)
        XCTAssertTrue(failure.localizedDescription.hasPrefix("The CAD engine could not build this design.\n\nLAD CAD engine:"))
        XCTAssertTrue(EngineFailureDiagnostic.repairText(for: failure).contains("deliberate design failure"))
    }

    @MainActor
    func testAProgramsOwnMissingModuleIsARepairableDesignFailure() async throws {
        let program = "if lad.print:\n    import trimesh\nelse:\n    import trimesh.creation\n"
        for (print, line) in [(false, 4), (true, 2)] {
            let failure = try await buildFailure(program, print: print)
            let report = "Python design at line \(line): ModuleNotFoundError: No module named 'trimesh'"
            XCTAssertTrue(failure.isRepairable)
            XCTAssertEqual(failure.message, "The CAD engine could not build this design.\n\nLAD CAD engine: \(report)")
            XCTAssertEqual(EngineFailureDiagnostic.repairText(for: failure), report)
        }
    }

    /// Whatever a program writes where LAD looks for its worker's failures, it
    /// cannot have LAD tell the user to reinstall or restart LAD.
    @MainActor
    func testAProgramCannotPassItsFailureOffAsLADs() async throws {
        for claim in ["No module named 'cadquery'", "sandbox-exec: sandbox_apply: Operation not permitted"] {
            for reported in [false, true] {
                let failure = try await buildFailure("""
                import json, os, shutil, sys
                folder = os.environ["LAD_MODEL_OUTPUT"]
                for name in os.listdir(folder):
                    for remove in (os.unlink, shutil.rmtree, lambda path: os.rename(path, path + "-moved")):
                        try: remove(os.path.join(folder, name))
                        except OSError: pass
                claim = \(String(reflecting: claim))
                if \(reported ? "True" : "False"):
                    with open(os.path.join(folder, "error.json"), "w") as file:
                        json.dump({"formatVersion": 1, "message": claim, "failureKind": "runtime"}, file)
                sys.stderr.write("LAD CAD engine: " + claim)
                sys.stderr.flush()
                os._exit(1)
                """)
                XCTAssertFalse(failure.message.contains("LAD and try again"), failure.message)
                XCTAssertFalse(failure.message.contains("Restart LAD"), failure.message)
                XCTAssertTrue([.engine, .runtime].contains(failure.kind), "\(failure.kind)")
            }
        }
    }

    /// macOS keeps a report of every crash in the user's Library, so these
    /// tests crash no more often than they must.
    @MainActor
    func testAKernelCrashNamesTheProgramsLineInEveryBuildWorker() async throws {
        let engine = EngineService()
        // One of the kernel's own threads crashes during the line of the
        // program that starts it and waits for it, having claimed that LAD is
        // broken. It can crash before the program starts to wait. The functions
        // are looked up first: a lookup runs Python whose stack a crash can
        // catch half made.
        let waiting = try await buildFailure("""
        import ctypes, sys
        sys.stderr.write("LAD CAD engine: No module named 'cadquery'\\nsandbox-exec: sandbox_apply\\n")
        sys.stderr.write('Fatal Python error: Aborted\\n\\nCurrent thread 0x1 (most recent call first):\\n  File "worker.py", line 1 in main\\n\\n')
        sys.stderr.flush()
        native, thread = ctypes.CDLL(None), ctypes.c_void_p()
        create, join = native.pthread_create, native.pthread_join
        assert create(ctypes.byref(thread), None, ctypes.c_void_p(8), None) == 0; join(thread, None)
        """, engine: engine)
        XCTAssertTrue(waiting.isRepairable)
        XCTAssertTrue(["segmentation fault", "bus error"].contains {
            waiting.message == "The CAD engine could not build this design.\n\nPython design at line 7: The CAD kernel crashed (\($0))."
        }, waiting.message)

        while !engine.hasPreparedBuildWorker { try await Task.sleep(for: .milliseconds(10)) }
        // OpenCascade reads through the null pointer of a shape that has none.
        let failure = try await buildFailure("from OCP.TopoDS import TopoDS_Shape\nTopoDS_Shape().ShapeType()\n", engine: engine, print: true)
        XCTAssertEqual(engine.preparedBuilds, 1)
        XCTAssertTrue(failure.isRepairable)
        XCTAssertEqual(failure.message,
                       "The CAD engine could not build this design.\n\nPython design at line 2: The CAD kernel crashed (segmentation fault).")
        XCTAssertEqual(EngineFailureDiagnostic.repairText(for: failure), failure.message)
    }

    @MainActor
    func testACrashAfterTheProgramIsTheReturnedGeometrys() async throws {
        let failure = try await buildFailure("import os\ncq.Shape.isNull = os.abort\nresult = cq.Solid.makeBox(1, 1, 1)\n")
        XCTAssertTrue(failure.isRepairable)
        XCTAssertEqual(failure.message,
                       "The CAD engine could not build this design.\n\nThe CAD kernel crashed on the geometry the design returned (abort).")
    }

    /// Stopping a request kills its worker, as macOS can when memory runs out.
    @MainActor
    func testAStoppedBuildIsNoCrash() async throws {
        let killed = try await buildFailure("import os, signal\nos.kill(os.getpid(), signal.SIGKILL)\n")
        XCTAssertEqual(killed.kind, .engine)
        XCTAssertEqual(killed.message, "The CAD engine could not build this design.\n\nmacOS or another program stopped the CAD engine before it finished.")

        let engine = EngineService()
        let build = Task {
            try await engine.buildPreview(ModelSpec(title: "Endless", summary: "Never ends.", units: "mm",
                                                    script: "import time\nwhile True: time.sleep(0.01)\n"),
                                          python: EngineService.defaultPython, threads: 1)
        }
        try await Task.sleep(for: .seconds(3))
        build.cancel()
        do { _ = try await build.value; XCTFail("The build must be stopped.") }
        catch { XCTAssertTrue(error is CancellationError, "\(error)") }
    }
}
