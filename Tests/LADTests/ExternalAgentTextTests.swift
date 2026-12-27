import Foundation
import XCTest
@testable import LAD

/// LAD's tools are written for its own agent. What an external one reads of
/// them names nothing that it does not have: a workspace with paths and
/// commands, a response, the user's request, or tools of LAD's agent alone.
@MainActor
final class ExternalAgentTextTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let own = #"workspace|\bresponses?\b|programPath|(local|file) paths?\b|\b(the|that|this) request\b(?! view)|request view manifest|"#
        + #"it delivers|eliver th(is|at)|lad_demonstrate|lad_attach_image|lad_library"#
    /// Texts that only LAD's own agent gets, from tools that no external agent has.
    private static let ofOwnTools = [
        "Stage a demonstration on this artifact with lad_demonstrate", "A lad_demonstrate call with the same id", "A response holds at most",
        "a response's demonstrations can take", "A response's images total at most", "Attached to your response", "Pass a folder's path to lad_library"
    ]

    private func wordsOfOwnAgent(in text: String) -> [String] {
        let range = NSRange(text.startIndex..., in: text)
        return try! NSRegularExpression(pattern: Self.own).matches(in: text, range: range).map { String(text[Range($0.range, in: text)!]) }
    }

    /// Every string in a value of a tool's result or description.
    private func texts(in value: Any) -> [String] {
        if let object = value as? [String: Any] { return object.flatMap { [$0.key] + texts(in: $0.value) } }
        if let list = value as? [Any] { return list.flatMap(texts) }
        return (value as? String).map { [$0] } ?? []
    }

    /// The prose in Swift string literals, with those inside interpolations apart.
    private func literals(in code: String) throws -> [String] {
        let interpolation = #"\\\((?:[^()]|\((?:[^()]|\((?:[^()]|\([^()]*\))*\))*\))*\)"#
        let literal = try NSRegularExpression(pattern: #""((?:[^"\\\n]|"# + interpolation + #"|\\[^(])*)""#), inner = try NSRegularExpression(pattern: interpolation)
        return try literal.matches(in: code, range: NSRange(code.startIndex..., in: code)).flatMap { match -> [String] in
            let text = String(code[Range(match.range(at: 1), in: code)!]), range = NSRange(text.startIndex..., in: text)
            let nested = try inner.matches(in: text, range: range).flatMap { try literals(in: String(text[Range($0.range, in: text)!].dropFirst(2).dropLast())) }
            return [inner.stringByReplacingMatches(in: text, range: range, withTemplate: "…").replacingOccurrences(of: "\\n", with: "\n")] + nested
        }.filter { $0.contains(" ") }
    }

    func testTheToolsTellAnExternalAgentOnlyOfWhatItHas() throws {
        for tool in try AgentToolCatalog.external().tools {
            for text in texts(in: tool.descriptor) { XCTAssertEqual(wordsOfOwnAgent(in: text), [], "\(tool.name): \(text)") }
        }
        let instructions = ExternalAgentServer.instructions
        XCTAssertEqual(wordsOfOwnAgent(in: instructions), [], instructions)

        // Whatever a result or an error of a tool can say.
        let sources = Self.root.appendingPathComponent("Sources/LAD"), engine = Self.root.appendingPathComponent("Engine")
        let swift = try FileManager.default.contentsOfDirectory(atPath: sources.path).filter { name in
            ["CAD", "AgentTool", "ProjectAgent", "ExternalAgentServer", "Engine", "CheckedJSON", "Part", "PrintLayout", "Assembly", "ProjectRequestView",
             "ProjectVersionContext"].contains(where: name.hasPrefix) && name != "CADAgentBridge.swift"
        }
        XCTAssertTrue(Set(["CADAgentTools.swift", "CADMeshSession.swift", "CADAgentVersions.swift", "CADAgentToolCall.swift"]).isSubset(of: swift))
        var read = 0
        for name in swift {
            let code = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
            for text in try literals(in: code.split(separator: "\n").filter { !$0.drop { $0 == " " }.hasPrefix("//") }.joined(separator: "\n"))
            where !Self.ofOwnTools.contains(where: text.contains) {
                read += 1
                XCTAssertEqual(wordsOfOwnAgent(in: ExternalAgentText.translated(text)), [], "\(name): \(text)")
            }
        }
        XCTAssertGreaterThan(read, 400)
        for name in try FileManager.default.contentsOfDirectory(atPath: engine.path) where name.hasSuffix(".py") && name != "agent_server.py" {
            for line in try String(contentsOf: engine.appendingPathComponent(name), encoding: .utf8).split(separator: "\n")
            where ["raise ", "_fail(", "_need("].contains(where: line.contains) {
                XCTAssertEqual(wordsOfOwnAgent(in: ExternalAgentText.translated(String(line))), [], "\(name): \(line)")
            }
        }
        let help = try String(contentsOf: engine.appendingPathComponent("mesh-api.md"), encoding: .utf8)
        for line in ExternalAgentText.translated(help).split(separator: "\n") {
            XCTAssertEqual(wordsOfOwnAgent(in: String(line)), [], "mesh-api.md: \(line)")
        }
    }

    func testResultsAndErrorsReachAnExternalAgentInItsWords() async throws {
        // Words a design may have of its own.
        let program = "# workspace path, response, programPath: lofts along local paths\nresult = cq.Solid.makeBox(1, 1, 1)\n"
        let parts = [PartNode(id: "body", name: "Workspace response", solidIndices: [0])]
        let preview = PreviewMesh(vertices: [], triangles: [], edges: [], bounds: [0, 0, 0, 1, 1, 1], volume: 1, area: 6, solids: 1, faces: 6,
                                  buildSeconds: 0, threads: 1, stepPath: "/temporary/box.step", parts: parts)
        let model = ModelSpec(title: "Box", summary: "A box.", units: "mm", script: program)
        let revision = ProjectRevision(model: model, preview: preview, parts: parts, name: "Before the final response")
        let permissions = AgentPermissionController(), project = AgentPermissionProject()
        let session = try ProjectAgentSession(python: "/usr/bin/true", threads: 1, current: model, currentPreview: preview,
                                              versions: ProjectVersionContext(revisions: [revision], selectedRevisionID: revision.id),
                                              permissionController: permissions, permissionProject: project)
        defer { session.cancel() }
        func call(_ name: String, _ arguments: [String: Any]) async throws -> [String: Any] {
            try await session.call(name: name, arguments: arguments).result.metadata
        }
        func file(_ text: String, _ name: String) async throws -> Any {
            let uploaded = try await session.uploadFile(data: Data(text.utf8), name: name)
            return try XCTUnwrap(uploaded["fileID"])
        }

        var results: [[String: Any]] = []
        let request = ["operation": "Install gmsh", "reason": "To mesh the box"]
        for choice in [AgentPermissionPolicy.alwaysAllow, .alwaysDeny] {
            permissions.choose(choice, for: project)
            results.append(try await call("lad_request_permission", request))
        }
        XCTAssertNil(results[0]["scope"])
        let colors = try await call("lad_set_part_colors", ["artifactID": "current", "changes": [["partID": "body", "color": ["red": 1, "green": 0, "blue": 0]]]])
        XCTAssertTrue(try XCTUnwrap(colors["nextStep"] as? String).contains("A successful lad_commit applies only the patch staged on the artifact whose artifactID it names"))
        results.append(colors)
        results.append(try await call("lad_set_part_materials", ["artifactID": "current", "materials": [["name": "Resin", "density": 1.1]]]))
        var version = try await call("lad_version", ["reference": "v1"])
        XCTAssertTrue(try XCTUnwrap(version["replay"] as? String).contains("the returned programID and versionID"))
        let saved = try await session.downloadFile(fileID: try XCTUnwrap(version["modelPath"] as? String)).data
        XCTAssertEqual((try JSONSerialization.jsonObject(with: saved) as? [String: Any])?["script"] as? String, program)
        let manifest = try await session.downloadFile(fileID: try XCTUnwrap(version["inputsManifestPath"] as? String)).data
        results.append(try XCTUnwrap(JSONSerialization.jsonObject(with: manifest) as? [String: Any]))
        XCTAssertEqual(version.removeValue(forKey: "name") as? String, "Before the final response")
        results.append(version)
        let listed = try await call("lad_get_part_colors", ["artifactID": "current"])
        XCTAssertTrue(texts(in: listed).contains("Workspace response"))
        for result in results {
            for text in texts(in: result) where text != "Workspace response" { XCTAssertEqual(wordsOfOwnAgent(in: text), [], text) }
        }

        let list = try await file("[]", "list.json"), code = try await file(program, "box.py")
        for (name, arguments) in [
            ("lad_screenshot", ["requestView": UUID().uuidString]),
            ("lad_import", ["path": code, "format": "step"]),
            ("lad_mesh_inspect", ["contextID": "context", "revisionID": "", "queryPath": list]),
            ("lad_mesh_try_edit", ["contextID": "context", "revisionID": "", "editPath": try await file(#"{"program":"x"}"#, "edit.json")])
        ] as [(String, [String: Any])] {
            do { _ = try await call(name, arguments); XCTFail("\(name) must be refused.") }
            catch { XCTAssertEqual(wordsOfOwnAgent(in: error.localizedDescription), [], "\(name): \(error.localizedDescription)") }
        }
    }

    func testTheRuntimeAndItsMeshHelpAreDescribedInItsWords() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to describe LAD's CAD runtime to an external agent.")
        }
        let session = try ProjectAgentSession(python: EngineService.defaultPython, threads: 2, current: nil, currentPreview: nil)
        defer { session.cancel() }
        let result = try await session.call(name: "lad_runtime", arguments: [:])
        for text in texts(in: result.result.metadata) { XCTAssertEqual(wordsOfOwnAgent(in: text), [], text) }
        let id = try XCTUnwrap(result.result.metadata["meshAPIHelpPath"] as? String), help = try await session.downloadFile(fileID: id).data
        XCTAssertEqual(wordsOfOwnAgent(in: String(decoding: help, as: UTF8.self)), [])
        XCTAssertEqual(result.files.first { $0["fileID"] as? String == id }?["byteCount"] as? Int, help.count)
    }
}
