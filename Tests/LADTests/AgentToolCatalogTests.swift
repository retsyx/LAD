import Foundation
import XCTest
@testable import LAD

final class AgentToolCatalogTests: XCTestCase {
    func testHostPropertiesDescribeAuthorizationImagesAndPermissionPrompts() throws {
        let catalog = try AgentToolCatalog.native()
        var capabilities: [ExternalAgentCapability: Set<String>] = [:]
        for tool in catalog.tools { capabilities[tool.host.capability, default: []].insert(tool.name) }
        let mesh = Set(catalog.tools.map(\.name).filter { $0.hasPrefix("lad_mesh_") })
        XCTAssertEqual(capabilities[.capture], ["lad_screenshot"])
        XCTAssertEqual(capabilities[.export], ["lad_export_step", "lad_mesh_export_step"])
        XCTAssertEqual(capabilities[.build], Set(["lad_attach_image", "lad_build", "lad_demonstrate", "lad_import",
                                                  "lad_library_add", "lad_library_create_folder", "lad_library_move",
                                                  "lad_library_remove", "lad_request_permission", "lad_set_part_colors",
                                                  "lad_set_part_materials"])
            .union(mesh).subtracting(["lad_mesh_export_step"]))
        XCTAssertNil(capabilities[.commit], "Only the external transport commits candidates.")
        XCTAssertNil(capabilities[.manageProjects])
        XCTAssertEqual(catalog.imageToolNames, ["lad_demonstrate", "lad_render", "lad_screenshot"])
        XCTAssertEqual(ProjectActivityEvent.savedImageTools, catalog.imageToolNames)
        XCTAssertEqual(catalog.tools.filter(\.host.requestsPermission).map(\.name), ["lad_request_permission"])
        XCTAssertEqual(Set(catalog.tools.filter(\.host.reconstruction).map(\.name)), mesh)
        XCTAssertEqual(Set(catalog.tools.filter { !$0.host.references.isEmpty }.map(\.name)), ["lad_import", "lad_mesh_open_reference"])
        for tool in catalog.tools {
            XCTAssertEqual(tool.annotations["readOnlyHint"] as? Bool, [.read, .capture].contains(tool.host.capability), tool.name)
        }
    }

    /// A design response saves what was staged on the build it names, not on
    /// another build of the same program.
    func testAgentsAreToldThatADesignSavesWhatWasStagedOnTheArtifactItDelivers() throws {
        let rule = "the artifact whose artifactID it delivers"
        for (catalog, rule) in [(try AgentToolCatalog.native(), rule), (try AgentToolCatalog.external(), "the artifact whose artifactID it names")] {
            for name in ["lad_set_part_colors", "lad_set_part_materials", "lad_demonstrate"] {
                guard let tool = catalog[name] else { continue }
                XCTAssertTrue(tool.description.contains(rule), "\(name): \(tool.description)")
            }
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "model-instructions", withExtension: "md", subdirectory: "Resources"))
        let instructions = try String(contentsOf: url, encoding: .utf8)
        for topic in ["lad_demonstrate", "lad_set_part_colors", "lad_set_part_materials"] {
            XCTAssertTrue(instructions.split(separator: "\n").contains { $0.contains(topic) && $0.contains(rule) }, topic)
        }
        XCTAssertFalse(instructions.contains("matching final construction"))
    }

    func testRenderSectionPlaneIsAdvertisedAsAnOptionalPairOfVectors() throws {
        for catalog in [try AgentToolCatalog.native(), try AgentToolCatalog.external()] {
            let render = try XCTUnwrap(catalog["lad_render"])
            let properties = try XCTUnwrap(render.inputSchema["properties"] as? [String: [String: Any]])
            let sectionPlane = try XCTUnwrap(properties["sectionPlane"])
            let vectors = try XCTUnwrap(sectionPlane["properties"] as? [String: [String: Any]])
            XCTAssertFalse((render.inputSchema["required"] as? [String])?.contains("sectionPlane") == true)
            XCTAssertEqual(sectionPlane["type"] as? String, "object")
            XCTAssertEqual(Set(sectionPlane["required"] as? [String] ?? []), ["point", "normal"])
            XCTAssertEqual(Set(vectors.keys), ["point", "normal"])
            XCTAssertEqual(sectionPlane["additionalProperties"] as? Bool, false)
            for vector in vectors.values {
                XCTAssertEqual(vector["type"] as? String, "array")
                XCTAssertEqual(vector["minItems"] as? Int, 3)
                XCTAssertEqual(vector["maxItems"] as? Int, 3)
                XCTAssertEqual((vector["items"] as? [String: Any])?["type"] as? String, "number")
            }
        }
    }

    func testCatalogRejectsDuplicateToolsAndHostArgumentsOutsideTheSchema() throws {
        func catalog(_ tools: [[String: Any]]) throws -> Data { try JSONSerialization.data(withJSONObject: tools) }
        func tool(_ name: String, host: [String: Any]) -> [String: Any] {
            ["name": name, "description": "Fixture", "annotations": ["readOnlyHint": true],
             "inputSchema": ["type": "object", "properties": ["path": ["type": "string"]]], "host": host]
        }
        let valid = try AgentToolCatalog.load(catalog([tool("one", host: ["capability": "export", "exportPath": "path"])]))
        XCTAssertEqual(valid["one"]?.host.exportPath, "path")
        XCTAssertEqual(valid["one"]?.host.returnsImage, false)
        XCTAssertThrowsError(try AgentToolCatalog.load(catalog([tool("one", host: ["capability": "read"]),
                                                                tool("one", host: ["capability": "read"])])))
        XCTAssertThrowsError(try AgentToolCatalog.load(catalog([tool("one", host: ["capability": "read", "sources": ["queryPath"]])])))
        XCTAssertThrowsError(try AgentToolCatalog.load(catalog([tool("one", host: ["capability": "everything"])])))
        XCTAssertThrowsError(try AgentToolCatalog.load(catalog([tool("one", host: [:])])))
    }

    func testResultSerializesMetadataOnceAndWrapsItForTheBridge() throws {
        let metadata: [String: Any] = ["path": "/workspace/renders/a.png", "zoom": 1.5, "items": [1, 2], "name": "Bracket"]
        let image = CADAgentToolResult.Image(path: "/workspace/renders/a.png", data: Data([0x89, 0x50]))
        let result = try CADAgentToolResult(metadata: metadata, image: image)
        XCTAssertEqual(result.text, #"{"items":[1,2],"name":"Bracket","path":"/workspace/renders/a.png","zoom":1.5}"#)
        XCTAssertEqual(result.envelope as NSDictionary, ["content": [
            ["type": "text", "text": result.text],
            ["type": "image_path", "path": image.path, "mimeType": "image/png"]
        ]] as NSDictionary)
        let failed = try CADAgentToolResult(metadata: ["status": "error"], isError: true)
        XCTAssertEqual(failed.envelope["isError"] as? Bool, true)
        XCTAssertEqual((failed.envelope["content"] as? [[String: Any]])?.count, 1)
    }

    @MainActor
    func testCallsRecordTheSourceFilesTheirHostPropertiesName() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-tool-sources-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let tools = try CADAgentTools(directory: root, python: "/missing/python", threads: 1, current: nil,
                                      currentPreview: nil, engine: EngineService())
        let workspace = try CADAgentWorkspace(directory: root)
        try workspace.write(Data("result = cq.Solid.makeBox(1, 1, 1)\n".utf8), path: "program")
        try workspace.write(Data("print('convert')\n".utf8), path: "convert.py")
        try workspace.write(Data("solid\nendsolid\n".utf8), path: "part.stl")
        try workspace.write(Data("result = cq.Solid.makeBox(2, 2, 2)\n".utf8), path: "edit-program.py")
        try workspace.write(JSONSerialization.data(withJSONObject: ["programPath": "edit-program.py"]), path: "edit.json")
        var events: [ProjectActivityEvent] = []
        let call = CADAgentToolCall(tools: tools, workspace: workspace, onActivity: { events.append($0) })
        let cases: [(String, [String: Any], [String])] = [
            ("lad_build", ["programPath": "program"], ["program.py"]),
            ("lad_import", ["path": "part.stl", "producerPaths": ["convert.py"]], ["convert.py"]),
            ("lad_mesh_try_edit", ["contextID": "missing", "revisionID": "r0", "editPath": "edit.json"], ["edit.json", "edit-program.py"])
        ]
        for (index, (name, arguments, expected)) in cases.enumerated() {
            do {
                _ = try await call.perform(id: "tool:\(index)", name: name, arguments: arguments)
                XCTFail("\(name) needs a CAD runtime or reconstruction context.")
            } catch {}
            let running = try XCTUnwrap(events.first { $0.id == "tool:\(index)" && $0.status == "running" })
            XCTAssertEqual(running.files?.map(\.name), expected, name)
            XCTAssertEqual(events.last?.status, "failed")
            XCTAssertEqual(events.last?.files?.map(\.name), expected)
        }
    }
}
