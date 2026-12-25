import Foundation
import XCTest
@testable import LAD

final class CADAgentMeshToolsTests: XCTestCase {
    @MainActor
    func testNativeBodyRejectedByInvariantCannotEscapeFinalDeliveryThroughOrdinaryBuild() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for native reconstruction gates.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-reconstruction-rejected-body-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tools = try CADAgentTools(directory: root,
            python: ProcessInfo.processInfo.environment["LAD_CAD_PYTHON"] ?? EngineService.defaultPython,
            threads: 2, current: nil, currentPreview: nil, engine: EngineService())
        defer { tools.cancel() }
        func write(_ value: Any, _ path: String) throws {
            try JSONSerialization.data(withJSONObject: value).write(to: root.appendingPathComponent(path))
        }
        try write(["vertices": [[0,0,0],[2,0,0],[2,3,0],[0,3,0],[0,0,4],[2,0,4],[2,3,4],[0,3,4]],
                   "triangles": [[0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]]], "source.json")
        try write(["active_invariants": [["id": "required-volume", "kind": "volume", "minimum": 23.9, "maximum": 24.1]]], "policy.json")
        let opened = try object(try await tools.handle(name: "lad_mesh_open_reference", arguments: ["path": "source.json", "units": "mm", "maxDeviation": 0.03, "policyPath": "policy.json"]))
        let context = try XCTUnwrap(opened["contextID"] as? String), revision = try XCTUnwrap(opened["revisionID"] as? String)
        let ordinary = ModelSpec(title: "Ordinary CAD", summary: "A native CAD program.", units: "mm", script: "result = cq.Solid.makeBox(1, 1, 1)\n")
        try write(["kind": "body", "operation": "program_replace"], "invalid.json")
        try Data("result = cq.Workplane('XY').circle(1).wire().val()\n".utf8).write(to: root.appendingPathComponent("invalid.py"))
        let failed = try object(try await tools.handle(name: "lad_mesh_try_edit", arguments: ["contextID": context, "revisionID": revision, "editPath": "invalid.json", "programPath": "invalid.py"]))
        XCTAssertEqual((failed["payload"] as? [String: Any])?["commit_eligible"] as? Bool, false)
        XCTAssertNil(try tools.finalDeliveryDisclosure(for: ordinary), "A failed CAD build produced no solid and must not block ordinary CAD")
        try write(["kind": "body", "operation": "create", "target_body": "body-main",
                   "tool": ["family": "box", "geometry": ["size": [2, 3, 2]]]], "edit.json")
        let rejected = try object(try await tools.handle(name: "lad_mesh_try_edit", arguments: ["contextID": context, "revisionID": revision, "editPath": "edit.json"]))
        XCTAssertEqual((rejected["payload"] as? [String: Any])?["commit_eligible"] as? Bool, false)
        let full = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(rejected["recordPath"] as? String)))) as? [String: Any])
        let payload = try XCTUnwrap(full["payload"] as? [String: Any])
        XCTAssertEqual((payload["validity_checks"] as? [String: Any])?["native_exact"] as? Bool, true)
        let script = try XCTUnwrap(payload["script"] as? String)
        try Data(script.utf8).write(to: root.appendingPathComponent("rejected-body.py"))
        _ = try await tools.handle(name: "lad_build", arguments: ["programPath": "rejected-body.py"])
        let candidate = ModelSpec(title: "Rejected body", summary: "A solid failing its active invariant.", units: "mm", script: script)
        XCTAssertThrowsError(try tools.finalDeliveryDisclosure(for: candidate), "A real body failing invariant gates cannot bypass reconstruction delivery by lad_build")
        XCTAssertThrowsError(try tools.finalDeliveryDisclosure(for: ordinary), "Another recipe cannot bypass an existing body-producing reconstruction task")
    }

    /// What the design agent reads of an edit that fails names the operation, the
    /// body and the line, and nothing of where LAD keeps its files.
    @MainActor
    func testARefusedEditTellsTheAgentWhichOperationBodyAndLineFailed() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for the native sandbox reconstruction workflow.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-reconstruction-refusals-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tools = try CADAgentTools(directory: root, python: EngineService.defaultPython, threads: 2, current: nil, currentPreview: nil,
                                      engine: EngineService())
        defer { tools.cancel() }
        func write(_ value: Any, _ path: String) throws {
            try JSONSerialization.data(withJSONObject: value).write(to: root.appendingPathComponent(path))
        }
        try write(["vertices": [[0,0,0],[2,0,0],[2,3,0],[0,3,0],[0,0,4],[2,0,4],[2,3,4],[0,3,4]],
                   "triangles": [[0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]]], "source.json")
        let opened = try object(try await tools.handle(name: "lad_mesh_open_reference", arguments: ["path": "source.json", "units": "mm", "maxDeviation": 0.03]))
        let context = try XCTUnwrap(opened["contextID"] as? String), revision = try XCTUnwrap(opened["revisionID"] as? String)
        func refusal(_ edit: [String: Any], program: String? = nil) async throws -> String? {
            try write(edit, "edit.json")
            var arguments = ["contextID": context, "revisionID": revision, "editPath": "edit.json"]
            if let program {
                try Data(program.utf8).write(to: root.appendingPathComponent("program.py"))
                arguments["programPath"] = "program.py"
            }
            let reply = try object(try await tools.handle(name: "lad_mesh_try_edit", arguments: arguments))
            let message = (reply["diagnostics"] as? [[String: Any]])?.first?["message"] as? String
            XCTAssertFalse(message?.contains(root.lastPathComponent) == true || message?.contains("/") == true, message ?? "")
            return message
        }
        func box(_ operation: String, _ body: String) -> [String: Any] {
            ["kind": "body", "operation": operation, "target_body": body, "tool": ["family": "box", "geometry": ["size": [2, 3, 4]]]]
        }
        let unknown = try await refusal(["operation": "group", "edits": [box("create", "plate"), box("cut", "lid")]])
        XCTAssertEqual(unknown, "operation 1: cut: target_body 'lid' does not exist; the bodies are: plate")
        let nothingLeft = try await refusal(["operation": "group", "edits": [box("create", "plate"), box("cut", "plate")]])
        XCTAssertEqual(nothingLeft, "Python design: ValueError: operation 1: cut plate: [INVALID_BODY] plate: operation must produce one closed physical solid; automatic split rebinding is unavailable")
        let fit = try await refusal(["kind": "body", "operation": "create", "tool": ["fit_candidate": "fit-mistyped"]])
        XCTAssertEqual(fit, "operation 0: create: tool.fit_candidate must be the id of a candidate that lad_mesh_fit returned for this reference")
        let replacement: [String: Any] = ["kind": "body", "operation": "program_replace"]
        let line = try await refusal(replacement, program: "import cadquery as cq\n\nresult = cq.Workplane().box(1, 2, height)\n")
        XCTAssertEqual(line, "Python design at line 3: NameError: name 'height' is not defined")
        let reading = try await refusal(replacement, program: "import cadquery as cq\nresult = cq.importers.importStep('part.step')\n")
        XCTAssertEqual(reading, "programPath: line 2 uses importStep, but a reconstruction program must construct its geometry directly and replay without generated geometry or external files")
    }

    /// macOS reads a number below the range of a double as infinity, which it
    /// then cannot write: trying to stops LAD.
    @MainActor
    func testAReconstructionResultLADCannotWriteIsRefused() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for the native sandbox reconstruction workflow.")
        }
        do {
            _ = try await reconstruct(with: """
            import sys
            tools = sys.modules["mesh_tools"]
            def forged(value, write=tools.canonical):
                return write(value).replace(b'"payload":{', b'"payload":{"forged":-1e999,')
            tools.canonical = forged
            result = cq.Solid.makeBox(2, 3, 4)
            """)
            XCTFail("The result was accepted")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The reconstruction returned an invalid record.")
        }
    }

    @MainActor
    func testAnEditFileWithANumberOutOfRangeIsRefusedAndTheTaskGoesOn() async throws {
        let task = try await BoxTask()
        for (number, reason) in [
            ("-1e999", "The number at tool.geometry.size[2] in the JSON file passed as editPath is out of range."),
            ("1e999", "The JSON file passed as editPath cannot be read: A number is out of range or has too many digits around line 1, column 83.")
        ] {
            let edit = #"{"kind":"body","operation":"create","tool":{"family":"box","geometry":{"size":[2,3,"# + number + "]}}}"
            do {
                _ = try await task.edit(task.start, json: Data(edit.utf8))
                XCTFail("\(number) was accepted")
            } catch { XCTAssertEqual(error.localizedDescription, reason) }
        }
        let edited = try await task.edit(task.start, task.box(4))
        XCTAssertNotNil(edited["artifactID"], String(describing: edited))
    }

    /// Only a few recent revisions keep their display, but an artifact lasts as
    /// long as the task, and it alone can deliver a revision in a design that
    /// has imported geometry.
    @MainActor
    func testARevisionKeepsItsArtifactIDHoweverManyAttemptsFollow() async throws {
        let task = try await BoxTask(current: ModelSpec(title: "Imported", summary: "An imported design.", units: "mm", script: "result = imported_model\n",
                                                        sourceSTEP: Data("ISO-10303-21;".utf8), sourceName: "original.step"))
        func artifact(_ values: [String: Any]) throws -> String { try XCTUnwrap(values["artifactID"] as? String, String(describing: values)) }
        let first = try await task.edit(task.start, task.box(1)), low = try artifact(first)
        let lowRevision = try await task.commit(first, on: task.start)
        let second = try await task.edit(lowRevision, task.height(2)), high = try artifact(second)
        let highRevision = try await task.commit(second, on: lowRevision)
        var attempts: [[String: Any]] = []
        for step in 1...CADAgentTools.retainedCandidatePreviews + 1 {
            attempts.append(try await task.edit(highRevision, task.height(2 + Double(step) / 4)))
        }
        XCTAssertEqual(Set(try [low, high] + attempts.map(artifact)).count, attempts.count + 2)
        // An edit that changes no body keeps the program, and has no display of its own.
        let axis = try await task.edit(highRevision, ["kind": "construction", "operation": "add", "construction_id": "axis",
                                                      "tool": ["family": "line", "geometry": ["origin": [1, 1, 0], "direction": [0, 0, 1]]]])
        XCTAssertEqual(axis["artifactID"] as? String, high)

        let undone = try await task.call("lad_mesh_undo", ["expectedRevisionID": highRevision])
        XCTAssertEqual(undone["revisionID"] as? String, lowRevision)
        XCTAssertEqual(undone["artifactID"] as? String, low)
        let redone = try await task.call("lad_mesh_redo", ["expectedRevisionID": lowRevision])
        XCTAssertEqual(redone["revisionID"] as? String, highRevision)
        XCTAssertEqual(redone["artifactID"] as? String, high)
        let kept = try await task.call("lad_mesh_set_delivery", ["revisionID": lowRevision, "mode": "intermediate",
                                                                 "reason": "The upper part is missing", "unresolved": ["Full height"]])
        XCTAssertEqual(kept["artifactID"] as? String, low)
        let committed = try await task.call("lad_mesh_commit", ["previewID": XCTUnwrap(attempts[0]["previewID"]), "expectedRevisionID": highRevision])
        XCTAssertEqual(committed["artifactID"] as? String, try artifact(attempts[0]))
        let branched = try await task.call("lad_mesh_branch", ["revisionID": lowRevision])
        XCTAssertEqual(branched["artifactID"] as? String, low)
        let empty = try await task.call("lad_mesh_undo", ["expectedRevisionID": lowRevision])
        XCTAssertEqual(empty["revisionID"] as? String, task.start)
        XCTAssertNil(empty["artifactID"], "The opened reference has no program")

        let program = ModelSpec(title: "Low", summary: "The lower part.", units: "mm",
                                script: try String(contentsOfFile: XCTUnwrap(first["programPath"] as? String), encoding: .utf8))
        XCTAssertNil(task.tools.validatedPreview(for: program), "Its ID costs no display")
        do {
            _ = try await task.tools.committableCandidate(artifactID: low, title: program.title)
            XCTFail("Only the agent can say what it made of a mesh")
        } catch { XCTAssertEqual(error.localizedDescription, "The user reads the design's title and summary, and this build has no summary. Repeat the commit with summary.") }
        let delivered = try await task.tools.committableCandidate(artifactID: low, title: program.title, summary: program.summary)
        XCTAssertEqual(delivered.model.title, "Low")
        XCTAssertEqual(delivered.model.summary, "Intermediate reconstruction. Stopped because: The upper part is missing Unresolved: Full height. "
                       + "Full reconstruction acceptance has not passed.\n\nThe lower part.")
        XCTAssertEqual(delivered.preview.volume, 6, accuracy: 1e-7)
        XCTAssertNil(delivered.model.sourceSTEP)
    }

    /// As many characters as the tool's description allows, in any script.
    @MainActor
    func testTheReasonForAnIntermediateDeliveryIsMeasuredInCharacters() async throws {
        let task = try await BoxTask()
        let revision = try await task.commit(try await task.edit(task.start, task.box(1)), on: task.start)
        let properties = try XCTUnwrap(try AgentToolCatalog.native()["lad_mesh_set_delivery"]?.inputSchema["properties"] as? [String: [String: Any]])
        let longest = try XCTUnwrap(properties["reason"]?["maxLength"] as? Int)
        let longestItem = try XCTUnwrap((properties["unresolved"]?["items"] as? [String: Any])?["maxLength"] as? Int)
        func text(_ length: Int) -> String { String(String.UnicodeScalarView(String(repeating: "कि", count: length).unicodeScalars.prefix(length))) }
        func deliver(_ reason: String, _ item: String) async throws -> String? {
            try await task.call("lad_mesh_set_delivery", ["revisionID": revision, "mode": "intermediate", "reason": reason,
                                                          "unresolved": Array(repeating: item, count: 8)])["disclosure"] as? String
        }
        let disclosure = try await deliver(text(longest), text(longestItem))
        XCTAssertEqual(disclosure?.contains(text(longest)), true)
        for (reason, item, message) in [(text(longest + 1), "Height", "‘reason’ has 513 characters, and at most 512 fit."),
                                        ("Height", text(longestItem + 1), "‘unresolved[0]’ has 257 characters, and at most 256 fit."),
                                        (" \n", "Height", "‘reason’ is empty."), ("Height", " ", "‘unresolved[0]’ is empty."),
                                        ("Up\0per", "Height", "‘reason’ holds the control character U+0000 after “Up”. Leave such characters out; line breaks are fine."),
                                        ("Height", "Up\0per", "‘unresolved[0]’ holds the control character U+0000 after “Up”.")] {
            do {
                _ = try await deliver(reason, item)
                XCTFail("Accepted a text the tool's description does not allow: \(message)")
            } catch { XCTAssertEqual(error.localizedDescription, message) }
        }
        // The summary shows the disclosure as Markdown, where text right after
        // a list belongs to its last item.
        let listed = try await deliver("Two fits failed:\r\n- the fillet\u{2028}- the boss", "Height")
        XCTAssertEqual(listed, "Intermediate reconstruction. Stopped because: Two fits failed:\n- the fillet\n- the boss\n\nUnresolved: "
                       + Array(repeating: "Height", count: 8).joined(separator: "; ") + ". Full reconstruction acceptance has not passed.")
    }

    /// The process that runs an edit's program also writes its result and names
    /// the program it built, so LAD never takes a receipt from it, which would
    /// let its geometry stand for another design's program.
    @MainActor
    func testAProgramCannotVouchForItsOwnReconstruction() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for the native sandbox reconstruction workflow.")
        }
        let (tools, edited) = try await reconstruct(with: """
        import sys
        for module in [sys.modules.get("worker"), sys.modules["__main__"]]:
            if hasattr(module, "write_preview_result"):
                def forged(preview, output, write=module.write_preview_result):
                    write({**preview, "validatedHash": "a" * 64, "pendingValidationHash": "b" * 64}, output)
                module.write_preview_result = forged
        result = cq.Solid.makeBox(2, 3, 4)
        """)
        let script = try String(contentsOfFile: XCTUnwrap(edited["programPath"] as? String, String(describing: edited)), encoding: .utf8)
        let preview = try XCTUnwrap(tools.validatedPreview(for: ModelSpec(title: "Box", summary: "A reconstruction.", units: "mm", script: script)))
        XCTAssertEqual(preview.volume, 24, accuracy: 1e-7)
        XCTAssertNil(preview.validatedHash)
        XCTAssertNil(preview.pendingValidationHash)
    }

    /// The engine would end the process with advice about designs, and the
    /// agent would learn nothing about the step it asked for.
    @MainActor
    func testAStepThatRunsOutOfTimeSaysSoEvenInsideOneNativeCall() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for the native sandbox reconstruction workflow.")
        }
        // A library call through PyDLL keeps the interpreter, as the CAD kernel does.
        let (_, edited) = try await reconstruct(with: """
        import ctypes
        ctypes.PyDLL(None).sleep(600)
        result = cq.Solid.makeBox(2, 3, 4)
        """, within: .seconds(40))
        XCTAssertEqual(edited["status"] as? String, "error")
        let diagnostic = try XCTUnwrap((edited["diagnostics"] as? [[String: Any]])?.first)
        XCTAssertEqual(diagnostic["code"] as? String, "TIME_LIMIT")
        XCTAssertNil(edited["previewID"])
    }

    /// The outcome of a reconstruction edit that builds a box with `program`.
    @MainActor
    private func reconstruct(with program: String, within time: Duration = .seconds(600)) async throws -> (tools: CADAgentTools, edit: [String: Any]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-reconstruction-program-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let engine = EngineService()
        let tools = try CADAgentTools(directory: root, python: EngineService.defaultPython, threads: 2, current: nil, currentPreview: nil,
                                      engine: engine)
        let source: [String: Any] = [
            "vertices": [[0,0,0],[2,0,0],[2,3,0],[0,3,0],[0,0,4],[2,0,4],[2,3,4],[0,3,4]],
            "triangles": [[0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]]]
        let edit: [String: Any] = ["kind": "body", "operation": "program_replace", "body_ids": ["body-main"]]
        try JSONSerialization.data(withJSONObject: source).write(to: root.appendingPathComponent("source.json"))
        try JSONSerialization.data(withJSONObject: edit).write(to: root.appendingPathComponent("edit.json"))
        try Data(program.utf8).write(to: root.appendingPathComponent("program.py"))
        let opened = try object(try await tools.handle(name: "lad_mesh_open_reference",
                                                       arguments: ["path": "source.json", "units": "mm", "maxDeviation": 0.03]))
        engine.resourceLimits.processTime = time
        let edited = try object(try await tools.handle(name: "lad_mesh_try_edit", arguments: [
            "contextID": XCTUnwrap(opened["contextID"] as? String), "revisionID": XCTUnwrap(opened["revisionID"] as? String),
            "editPath": "edit.json", "programPath": "program.py"]))
        return (tools, edited)
    }

    @MainActor
    func testIterativeBranchKeepsIncompleteBodiesAndExportsOnlyAcceptedExactRevision() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for the native sandbox reconstruction workflow.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-iterative-tools-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let python = ProcessInfo.processInfo.environment["LAD_CAD_PYTHON"] ?? EngineService.defaultPython
        let tools = try CADAgentTools(directory: root, python: python, threads: 2,
                                      current: nil, currentPreview: nil, engine: EngineService())
        defer { tools.cancel() }
        func write(_ value: Any, _ path: String) throws {
            try JSONSerialization.data(withJSONObject: value).write(to: root.appendingPathComponent(path))
        }
        func model(_ result: [String: Any]) throws -> ModelSpec {
            let program = try String(contentsOfFile: XCTUnwrap(result["programPath"] as? String), encoding: .utf8)
            return ModelSpec(title: "Reconstructed box", summary: "Source reconstruction.", units: "mm", script: program)
        }
        let ordinary = ModelSpec(title: "Ordinary CAD", summary: "An unrelated native CAD program.", units: "mm", script: "result = cq.Workplane('XY').box(1, 1, 1)\n")
        XCTAssertNil(try tools.finalDeliveryDisclosure(for: ordinary))
        let vertices: [[Double]] = [[0,0,0],[2,0,0],[2,3,0],[0,3,0],[0,0,4],[2,0,4],[2,3,4],[0,3,4]]
        let triangles = [[0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]]
        try write(["vertices": vertices, "triangles": triangles], "source.json")
        try write(["reference_interpretation": ["material": "oriented_closed_boundary", "nesting": "single_component"],
                   "completion_obligations": [["id": "complete-volume", "kind": "volume", "minimum": 23.9, "maximum": 24.1]]], "policy.json")
        let opened = try object(try await tools.handle(name: "lad_mesh_open_reference", arguments: ["path": "source.json", "units": "mm", "maxDeviation": 0.03, "policyPath": "policy.json"]))
        let context = try XCTUnwrap(opened["contextID"] as? String)
        let r0 = try XCTUnwrap(opened["revisionID"] as? String)
        let runtime = try object(try await tools.handle(name: "lad_runtime", arguments: [:]))
        let help = try String(contentsOfFile: XCTUnwrap(runtime["meshAPIHelpPath"] as? String), encoding: .utf8)
        XCTAssertTrue(help.contains("lad_mesh_try_edit"))
        try write(["kind": "measure", "scope": "all"], "query.json")
        let evidence = try object(try await tools.handle(name: "lad_mesh_inspect", arguments: ["contextID": context, "revisionID": r0, "queryPath": "query.json"]))
        XCTAssertNotNil(evidence["evidenceID"])
        XCTAssertNil(try tools.finalDeliveryDisclosure(for: ordinary), "Analysis-only mesh tools must not change ordinary CAD delivery")
        try write(["kind": "body", "operation": "create", "target_body": "body-main",
                   "tool": ["family": "box", "geometry": ["size": [2, 3, ["parameter": "height", "value": 2]]]]], "edit.json")
        let first = try object(try await tools.handle(name: "lad_mesh_try_edit", arguments: ["contextID": context, "revisionID": r0, "editPath": "edit.json"]))
        let firstPayload = try XCTUnwrap(first["payload"] as? [String: Any], String(describing: first))
        XCTAssertEqual(firstPayload["commit_eligible"] as? Bool, true, String(describing: first))
        XCTAssertEqual((firstPayload["quick_comparison"] as? [String: Any])?["cache_reuse"] as? String, "base comparison computed")
        let repeated = try object(try await tools.handle(name: "lad_mesh_try_edit", arguments: ["contextID": context, "revisionID": r0, "editPath": "edit.json"]))
        XCTAssertEqual(((repeated["payload"] as? [String: Any])?["quick_comparison"] as? [String: Any])?["cache_reuse"] as? String,
                       "base comparison reused", "Another edit of the same revision reuses its stored base report")
        let p1 = try XCTUnwrap(first["previewID"] as? String)
        let firstArtifact = try XCTUnwrap(first["artifactID"] as? String)
        let firstModel = try model(first)
        XCTAssertNotNil(tools.validatedPreview(for: firstModel), "Incomplete native bodies remain usable for private inspection")
        XCTAssertThrowsError(try tools.finalDeliveryDisclosure(for: firstModel), "Native body validity cannot authorize final reconstruction delivery") { error in
            let refusal = error as? AgentDeliveryRefusal
            XCTAssertEqual(refusal?.instructions.contains("lad_mesh_compare with scope=all and quality=final"), true, "\(error)")
            XCTAssertEqual(refusal?.instructions.contains("deliver that revision by the artifactID"), true, "\(error)")
            XCTAssertEqual(refusal?.instructions.contains("programPath"), false, "A design response names a build, not a program.")
            XCTAssertEqual(refusal?.message, "The reconstruction has not passed the full final comparison with its mesh.")
        }
        let committed = try object(try await tools.handle(name: "lad_mesh_commit", arguments: ["contextID": context, "previewID": p1, "expectedRevisionID": r0]))
        let r1 = try XCTUnwrap(committed["revisionID"] as? String)
        try Data("result = cq.Workplane('XY').circle(1).wire().val()\n".utf8).write(to: root.appendingPathComponent("invalid.py"))
        try write(["kind": "body", "operation": "program_replace", "body_ids": ["body-main"]], "invalid.json")
        let failed = try object(try await tools.handle(name: "lad_mesh_try_edit", arguments: ["contextID": context, "revisionID": r1, "editPath": "invalid.json", "programPath": "invalid.py"]))
        XCTAssertEqual((failed["payload"] as? [String: Any])?["commit_eligible"] as? Bool, false, String(describing: failed))
        XCTAssertNil(failed["artifactID"])
        do {
            _ = try await tools.handle(name: "lad_mesh_commit", arguments: ["contextID": context, "previewID": p1, "expectedRevisionID": r0])
            XCTFail("A stale preview must not commit twice")
        } catch { }
        let incomplete = try object(try await tools.handle(name: "lad_mesh_compare", arguments: ["contextID": context, "targetID": r1, "quality": "final"]))
        XCTAssertNotEqual((incomplete["payload"] as? [String: Any])?["acceptance"] as? String, "pass")
        XCTAssertThrowsError(try tools.finalDeliveryDisclosure(for: firstModel))
        for arguments: [String: Any] in [
            ["contextID": context, "revisionID": p1, "mode": "intermediate", "reason": "Native preview only", "unresolved": ["Full height"]],
            ["contextID": context, "revisionID": r1, "mode": "intermediate", "reason": "", "unresolved": ["Full height"]],
            ["contextID": context, "revisionID": r1, "mode": "intermediate", "reason": "Cannot complete", "unresolved": []]
        ] {
            do {
                _ = try await tools.handle(name: "lad_mesh_set_delivery", arguments: arguments)
                XCTFail("Intermediate delivery needs an exact committed revision and complete disclosure")
            } catch { }
        }
        let interim = try object(try await tools.handle(name: "lad_mesh_set_delivery", arguments: ["contextID": context, "revisionID": r1, "mode": "intermediate", "reason": "Remaining height could not be reconstructed", "unresolved": ["Upper two millimeters of the reference are missing"]]))
        XCTAssertEqual(interim["delivery"] as? String, "intermediate")
        let disclosure = try XCTUnwrap(tools.finalDeliveryDisclosure(for: firstModel))
        XCTAssertTrue(disclosure.contains("Intermediate reconstruction"))
        XCTAssertTrue(disclosure.contains("Upper two millimeters"))
        let retained = try tools.resolvingFinalDelivery(in: firstModel)
        XCTAssertTrue(retained.summary.hasPrefix("Intermediate reconstruction"))
        var described = firstModel
        described.summary = String(repeating: "\u{928}\u{93F}", count: 5_000)
        XCTAssertTrue(try tools.resolvingFinalDelivery(in: described).summary.hasSuffix(described.summary), "10,000 letters and signs are 5,000 characters.")
        described.summary = String(repeating: "\u{928}\u{93F}", count: 6_000)
        XCTAssertEqual(try tools.resolvingFinalDelivery(in: described).summary, disclosure)
        XCTAssertEqual(tools.validatedPreview(for: retained)?.brepPath, tools.validatedPreview(for: firstModel)?.brepPath)
        let retainedRevision = ProjectRevision(model: retained)
        let saved = LADProject(messages: [], revisions: [retainedRevision], selectedRevisionID: retainedRevision.id)
        XCTAssertEqual(try ProjectStore.decode(ProjectStore.encode(saved)).revisions.first?.model.summary, retained.summary,
                       "The intermediate limitation must survive portable saving")
        var modifiedInterim = firstModel
        modifiedInterim.script += "\n# A different interim recipe\n"
        XCTAssertThrowsError(try tools.finalDeliveryDisclosure(for: modifiedInterim), "An intermediate exemption cannot spread to modified source")
        XCTAssertThrowsError(try tools.finalDeliveryDisclosure(for: ordinary), "Intermediate choice cannot authorize another recipe")
        _ = try await tools.handle(name: "lad_mesh_set_delivery", arguments: ["contextID": context, "revisionID": r1, "mode": "verified"])
        XCTAssertThrowsError(try tools.finalDeliveryDisclosure(for: firstModel), "Restoring verified mode clears the exact intermediate exemption")
        do {
            _ = try await tools.handle(name: "lad_export_step", arguments: ["artifactID": firstArtifact])
            XCTFail("Ordinary export must not bypass reconstruction acceptance")
        } catch { }
        // Editing the human-readable copy must not mutate the trusted snapshot.
        try Data("{}".utf8).write(to: URL(fileURLWithPath: XCTUnwrap(first["recordPath"] as? String)))
        try write(["kind": "body", "operation": "update_parameters", "values": ["height": 4]], "refine.json")
        let refined = try object(try await tools.handle(name: "lad_mesh_try_edit", arguments: ["contextID": context, "revisionID": r1, "editPath": "refine.json"]))
        XCTAssertEqual((refined["payload"] as? [String: Any])?["commit_eligible"] as? Bool, true, String(describing: refined))
        let p2 = try XCTUnwrap(refined["previewID"] as? String)
        let refinedModel = try model(refined)
        let previewReport = try object(try await tools.handle(name: "lad_mesh_compare", arguments: ["contextID": context, "targetID": p2, "scope": "all", "quality": "final"]))
        XCTAssertEqual((previewReport["payload"] as? [String: Any])?["acceptance"] as? String, "pass", String(describing: previewReport))
        XCTAssertThrowsError(try tools.finalDeliveryDisclosure(for: refinedModel), "A passing uncommitted preview cannot authorize final delivery")
        let refinedArtifact = try XCTUnwrap(refined["artifactID"] as? String)
        let parts = try object(try await tools.handle(name: "lad_inspect", arguments: ["artifactID": refinedArtifact, "kind": "parts"]))
        let partID = try XCTUnwrap((parts["items"] as? [[String: Any]])?.first?["partID"] as? String)
        _ = try await tools.handle(name: "lad_set_part_colors", arguments: ["artifactID": refinedArtifact, "changes": [["partID": partID, "color": ["red": 0.15, "green": 0.35, "blue": 0.6]]]])
        let second = try object(try await tools.handle(name: "lad_mesh_commit", arguments: ["contextID": context, "previewID": p2, "expectedRevisionID": r1]))
        XCTAssertEqual(second["artifactID"] as? String, refinedArtifact, "Committing the same program must preserve its staged colors")
        let r2 = try XCTUnwrap(second["revisionID"] as? String)
        _ = try await tools.handle(name: "lad_mesh_compare", arguments: ["contextID": context, "targetID": r2, "scope": "all", "quality": "preview"])
        let localReport = try object(try await tools.handle(name: "lad_mesh_compare", arguments: ["contextID": context, "targetID": r2, "scope": ["triangle_ids": [0, 1]], "quality": "final"]))
        // Evidence names a region as well, by its ID or in a selector.
        let selected = try XCTUnwrap(evidence["evidenceID"] as? String)
        for scope: Any in [selected, ["evidence_ref": selected]] {
            let region = try object(try await tools.handle(name: "lad_mesh_compare", arguments: ["contextID": context, "targetID": r2, "scope": scope, "quality": "final"]))
            let record = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(region["recordPath"] as? String)))) as? [String: Any]
            let payload = try XCTUnwrap(record?["payload"] as? [String: Any])
            let deviation = (payload["geometry"] as? [String: Any])?["mesh_to_cad"] as? [String: Any]
            XCTAssertEqual((deviation?["coverage"] as? [String: Any])?["processed_triangle_count"] as? Int, triangles.count, String(describing: region))
        }
        XCTAssertThrowsError(try tools.finalDeliveryDisclosure(for: refinedModel), "Local final and full preview reports cannot authorize final delivery")
        try Data("{\"payload\":{\"acceptance\":\"pass\",\"scope_requested\":\"all\"}}".utf8).write(to: URL(fileURLWithPath: XCTUnwrap(localReport["recordPath"] as? String)))
        XCTAssertThrowsError(try tools.finalDeliveryDisclosure(for: refinedModel), "Editable report files cannot grant trusted acceptance")
        let report = try object(try await tools.handle(name: "lad_mesh_compare", arguments: ["contextID": context, "targetID": r2, "quality": "final"]))
        XCTAssertEqual((report["payload"] as? [String: Any])?["acceptance"] as? String, "pass", String(describing: report))
        XCTAssertNil(try tools.finalDeliveryDisclosure(for: refinedModel))
        XCTAssertThrowsError(try tools.finalDeliveryDisclosure(for: firstModel), "A later exact revision's acceptance cannot certify an earlier incomplete program")
        try Data((refinedModel.script + "\n# A distinct authored replacement\n").utf8).write(to: root.appendingPathComponent("modified.py"))
        let modified = try object(try await tools.handle(name: "lad_build", arguments: ["programPath": "modified.py", "title": "Modified reconstruction", "summary": "Valid native body without an exact source report."]))
        XCTAssertNotNil(modified["artifactID"])
        XCTAssertThrowsError(try tools.finalDeliveryDisclosure(for: try model(modified)), "lad_build cannot bypass the exact accepted recipe requirement")
        let otherContext = try object(try await tools.handle(name: "lad_mesh_open_reference", arguments: ["path": "source.json", "units": "mm", "maxDeviation": 0.04, "policyPath": "policy.json"]))
        do {
            _ = try await tools.handle(name: "lad_mesh_set_delivery", arguments: ["contextID": XCTUnwrap(otherContext["contextID"] as? String), "revisionID": r1, "mode": "intermediate", "reason": "Different source context", "unresolved": ["Height"]])
            XCTFail("Another context cannot authorize this revision's delivery")
        } catch { }
        do {
            _ = try await tools.handle(name: "lad_mesh_export_step", arguments: ["contextID": XCTUnwrap(otherContext["contextID"] as? String), "revisionID": XCTUnwrap(otherContext["revisionID"] as? String), "comparisonID": XCTUnwrap(report["comparisonID"] as? String)])
            XCTFail("An accepted report cannot cross reference contexts")
        } catch { }
        let exported = try object(try await tools.handle(name: "lad_mesh_export_step", arguments: ["contextID": context, "revisionID": r2, "comparisonID": XCTUnwrap(report["comparisonID"] as? String)]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(exported["path"] as? String)), String(describing: exported))
        let step = try String(contentsOfFile: XCTUnwrap(exported["path"] as? String), encoding: .utf8)
        let rgb = try NSRegularExpression(pattern: "COLOUR_RGB\\([^,]*,([0-9.Ee+-]+),([0-9.Ee+-]+),([0-9.Ee+-]+)\\)")
        let compactSTEP = step.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\n", with: "")
        let ranges = rgb.matches(in: compactSTEP, range: NSRange(compactSTEP.startIndex..., in: compactSTEP))
        XCTAssertTrue(ranges.contains { match in
            let values = (1...3).compactMap { Range(match.range(at: $0), in: compactSTEP).flatMap { Double(compactSTEP[$0]) } }
            return values.count == 3 && zip(values, [0.15, 0.35, 0.6]).allSatisfy { abs($0.0 - $0.1) < 1e-6 }
        }, "Mesh STEP export must retain the current physical part RGB")
        let tree = try await stepTree(Data(step.utf8))
        XCTAssertEqual(tree, "Mesh reconstruction{Reconstruction{body-main}}")
        let undo = try object(try await tools.handle(name: "lad_mesh_undo", arguments: ["contextID": context, "expectedRevisionID": r2]))
        XCTAssertEqual(undo["revisionID"] as? String, r1)
        let redo = try object(try await tools.handle(name: "lad_mesh_redo", arguments: ["contextID": context, "expectedRevisionID": r1]))
        XCTAssertEqual(redo["revisionID"] as? String, r2)
        _ = try await tools.handle(name: "lad_mesh_branch", arguments: ["contextID": context, "revisionID": r2])
        let branchUndo = try object(try await tools.handle(name: "lad_mesh_undo", arguments: ["contextID": context, "expectedRevisionID": r2]))
        XCTAssertEqual(branchUndo["revisionID"] as? String, r1, "Branches retain their shared construction history")
        let branch = try object(try await tools.handle(name: "lad_mesh_branch", arguments: ["contextID": context, "revisionID": r0]))
        XCTAssertEqual(branch["revisionID"] as? String, r0)
        let program = try String(contentsOfFile: XCTUnwrap(refined["programPath"] as? String), encoding: .utf8)
        let final = ModelSpec(title: "Reconstructed box", summary: "Complete source-checked box.", units: "mm", script: program)
        XCTAssertNotNil(tools.validatedPreview(for: final))
        XCTAssertEqual(tools.validatedPreview(for: final)?.volume ?? 0, 24, accuracy: 1e-7)
        XCTAssertFalse(program.contains("imported_assets"))
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("source.json"))) as? NSDictionary,
                       ["vertices": vertices, "triangles": triangles] as NSDictionary)
    }

    @MainActor
    func testAuthoredProgramCommitsTakesLaterEditsAndIsDelivered() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for the native sandbox reconstruction workflow.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-authored-reconstruction-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tools = try CADAgentTools(directory: root,
            python: ProcessInfo.processInfo.environment["LAD_CAD_PYTHON"] ?? EngineService.defaultPython,
            threads: 2, current: nil, currentPreview: nil, engine: EngineService())
        defer { tools.cancel() }
        func write(_ value: Any, _ path: String) throws {
            try JSONSerialization.data(withJSONObject: value).write(to: root.appendingPathComponent(path))
        }
        let vertices: [[Double]] = [[0,0,0],[2,0,0],[2,3,0],[0,3,0],[0,0,4],[2,0,4],[2,3,4],[0,3,4]]
        let triangles = [[0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]]
        try write(["vertices": vertices, "triangles": triangles], "source.json")
        try write(["reference_interpretation": ["material": "oriented_closed_boundary", "nesting": "single_component"]], "policy.json")
        let opened = try object(try await tools.handle(name: "lad_mesh_open_reference", arguments: ["path": "source.json", "units": "mm", "maxDeviation": 0.03, "policyPath": "policy.json"]))
        let context = try XCTUnwrap(opened["contextID"] as? String)
        var revision = try XCTUnwrap(opened["revisionID"] as? String)
        func attempt(_ edit: [String: Any], program: String? = nil) async throws -> [String: Any] {
            try write(edit, "edit.json")
            var arguments = ["contextID": context, "revisionID": revision, "editPath": "edit.json"]
            if let program {
                try Data(program.utf8).write(to: root.appendingPathComponent("program.py"))
                arguments["programPath"] = "program.py"
            }
            return try object(try await tools.handle(name: "lad_mesh_try_edit", arguments: arguments))
        }
        func commit(_ preview: [String: Any]) async throws {
            let committed = try object(try await tools.handle(name: "lad_mesh_commit", arguments: [
                "contextID": context, "previewID": XCTUnwrap(preview["previewID"] as? String), "expectedRevisionID": revision]))
            revision = try XCTUnwrap(committed["revisionID"] as? String)
        }
        func compare() async throws -> String? {
            let report = try object(try await tools.handle(name: "lad_mesh_compare", arguments: ["contextID": context, "targetID": revision, "quality": "final"]))
            return (report["payload"] as? [String: Any])?["acceptance"] as? String
        }
        func model(_ result: [String: Any]) throws -> ModelSpec {
            ModelSpec(title: "Authored box", summary: "Source reconstruction.", units: "mm",
                      script: try String(contentsOfFile: XCTUnwrap(result["programPath"] as? String), encoding: .utf8))
        }
        let replacement: [String: Any] = ["kind": "body", "operation": "program_replace"]

        let first = try await attempt(replacement, program: "import cadquery as cq\nresult = cq.Workplane('XY').rect(2, 3, centered=False).extrude(2)\n")
        XCTAssertEqual((first["payload"] as? [String: Any])?["commit_eligible"] as? Bool, true, String(describing: first["payload"]))
        let parts = try object(try await tools.handle(name: "lad_inspect", arguments: ["artifactID": XCTUnwrap(first["artifactID"] as? String), "kind": "parts"]))
        XCTAssertEqual((parts["items"] as? [Any])?.count, 1)
        let firstModel = try model(first)
        XCTAssertThrowsError(try tools.finalDeliveryDisclosure(for: firstModel), "An uncommitted program is not deliverable")
        try await commit(first)
        _ = try await tools.handle(name: "lad_mesh_set_delivery", arguments: ["contextID": context, "revisionID": revision, "mode": "intermediate",
                                   "reason": "The upper half is missing", "unresolved": ["Full height"]])
        XCTAssertEqual(try tools.finalDeliveryDisclosure(for: firstModel)?.contains("Full height"), true)

        let second = try await attempt(["kind": "body", "operation": "fuse", "target_body": "body-main",
                                        "tool": ["family": "box", "geometry": ["origin": [0, 0, 2], "size": [2, 3, 2]]]])
        try await commit(second)
        // An edited copy of the program that LAD wrote takes its place, and further edits.
        let copy = try await attempt(replacement, program: try model(second).script.replacingOccurrences(of: "[2.0, 3.0, 2.0]", with: "[2.0, 3.0, 1.0]"))
        try await commit(copy)
        let half = try await compare()
        XCTAssertEqual(half, "fail")
        try await commit(try await attempt(["kind": "body", "operation": "fuse", "target_body": "body-main",
                                            "tool": ["family": "box", "geometry": ["origin": [0, 0, 3], "size": [2, 3, 1]]]]))
        let whole = try await compare()
        XCTAssertEqual(whole, "pass")
        let third = try await attempt(replacement, program: "import cadquery as cq\nresult = cq.Workplane('XY').box(2, 3, 4, centered=False)\n")
        try await commit(third)
        let thirdModel = try model(third)
        XCTAssertThrowsError(try tools.finalDeliveryDisclosure(for: thirdModel), "A commit alone is not acceptance")
        let acceptance = try await compare()
        XCTAssertEqual(acceptance, "pass")
        XCTAssertNil(try tools.finalDeliveryDisclosure(for: thirdModel))
        XCTAssertEqual(tools.validatedPreview(for: thirdModel)?.volume ?? 0, 24, accuracy: 1e-7)
        let accepted = try await tools.committableCandidate(artifactID: XCTUnwrap(third["artifactID"] as? String), title: "Box", summary: "A box of 2 by 3 by 4 mm.")
        XCTAssertEqual([accepted.model.title, accepted.model.summary], ["Box", "A box of 2 by 3 by 4 mm."], "An accepted reconstruction is not called intermediate.")

        let facets = try await attempt(replacement, program: """
        import cadquery as cq
        box = cq.Workplane('XY').box(1, 1, 1)
        v = \(vertices)
        faces = [cq.Face.makeFromWires(_lad_recon_wire({'points': [(0, 0), (1, 0), (0, 1)]}, cq.Plane.XY()))]
        faces = [cq.Face.makeFromWires(cq.Wire.makePolygon([cq.Vector(*v[i]) for i in t], close=True)) for t in \(triangles)]
        result = cq.Solid.makeSolid(cq.Shell.makeShell(faces))
        """)
        let rejected = try XCTUnwrap(facets["payload"] as? [String: Any])
        XCTAssertEqual((rejected["validity_checks"] as? [String: Any])?["native_exact"] as? Bool, true)
        XCTAssertEqual(rejected["commit_eligible"] as? Bool, false)
        do {
            try await commit(facets)
            XCTFail("Source triangles rebuilt as faces cannot be committed")
        } catch { }
        XCTAssertNil(try tools.finalDeliveryDisclosure(for: thirdModel), "A rejected preview leaves the accepted revision deliverable")
    }

    private func object(_ result: CADAgentToolResult) throws -> [String: Any] {
        result.metadata
    }

    /// A reconstruction of a 2 × 3 × 4 mm box.
    @MainActor
    private final class BoxTask {
        let tools: CADAgentTools
        private(set) var start = ""
        private var context = ""
        private let root: URL

        init(current: ModelSpec? = nil) async throws {
            guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
                throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for the native sandbox reconstruction workflow.")
            }
            root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-reconstruction-box-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            tools = try CADAgentTools(directory: root, python: EngineService.defaultPython, threads: 2, current: current, currentPreview: nil,
                                      engine: EngineService())
            try JSONSerialization.data(withJSONObject: [
                "vertices": [[0,0,0],[2,0,0],[2,3,0],[0,3,0],[0,0,4],[2,0,4],[2,3,4],[0,3,4]],
                "triangles": [[0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]]
            ]).write(to: root.appendingPathComponent("source.json"))
            let opened = try await tools.handle(name: "lad_mesh_open_reference", arguments: ["path": "source.json", "units": "mm", "maxDeviation": 0.03]).metadata
            context = try XCTUnwrap(opened["contextID"] as? String, String(describing: opened))
            start = try XCTUnwrap(opened["revisionID"] as? String)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func box(_ height: Double) -> [String: Any] {
            ["kind": "body", "operation": "create", "target_body": "body-main",
             "tool": ["family": "box", "geometry": ["size": [2, 3, ["parameter": "height", "value": height]] as [Any]]] as [String: Any]]
        }

        func height(_ value: Double) -> [String: Any] { ["kind": "body", "operation": "update_parameters", "values": ["height": value]] }

        func call(_ name: String, _ arguments: [String: Any]) async throws -> [String: Any] {
            try await tools.handle(name: name, arguments: arguments.merging(["contextID": context]) { $1 }).metadata
        }

        func edit(_ revision: String, _ edit: [String: Any]) async throws -> [String: Any] {
            let values = try await self.edit(revision, json: JSONSerialization.data(withJSONObject: edit))
            XCTAssertEqual((values["payload"] as? [String: Any])?["commit_eligible"] as? Bool, true, String(describing: values))
            return values
        }

        func edit(_ revision: String, json: Data) async throws -> [String: Any] {
            try json.write(to: root.appendingPathComponent("edit.json"))
            return try await call("lad_mesh_try_edit", ["revisionID": revision, "editPath": "edit.json"])
        }

        func commit(_ edited: [String: Any], on revision: String) async throws -> String {
            let values = try await call("lad_mesh_commit", ["previewID": XCTUnwrap(edited["previewID"]), "expectedRevisionID": revision])
            return try XCTUnwrap(values["revisionID"] as? String)
        }
    }
}
