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

    /// The failure of building `program`.
    @MainActor
    private func buildFailure(_ program: String, print: Bool = false, line: UInt = #line) async throws -> EngineBuildFailure {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to run native CAD engine tests.")
        }
        let spec = ModelSpec(title: "Broken", summary: "A program that fails.", units: "mm", script: program)
        do { _ = try await EngineService().buildPreview(spec, print: print, python: EngineService.defaultPython, threads: 1) }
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
}
