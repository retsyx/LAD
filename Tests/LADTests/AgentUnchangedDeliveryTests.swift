import Foundation
import XCTest
@testable import LAD

/// A request with a source file attached must not end with the old design as if
/// the file had been imported. A design can change without its geometry.
@MainActor
final class AgentUnchangedDeliveryTests: XCTestCase {
    private static let refusal = "The agent returned the existing design without what the attached files describe. Try describing the features you want translated, or request an approximation explicitly."
    private static let instructions = "Source files were attached to this request, but your response delivers the current design unchanged."
    private let current: ModelSpec = {
        var model = ModelSpec.bracket
        // The organization the version was made with is no change of a later one.
        model.reorganizePartIDs = ["base"]
        return model
    }()
    private let source = SourceAttachment(name: "notes.txt", path: "/Designs/notes.txt", content: "Call it Shelf support.", sha256: "notes")

    func testADesignThatChangesWithoutItsProgramIsDelivered() async throws {
        let deliveries: [(name: String, title: String, summary: String, organize: [String], tools: String)] = [
            ("title", "Shelf support", current.summary, [], ""),
            ("summary", current.title, "Holds a shelf.", [], ""),
            ("organization", current.title, current.summary, ["base"], ""),
            ("colors", current.title, current.summary, [],
             "call_tool('lad_set_part_colors', {'artifactID':'current','changes':[{'partID':'base','color':{'red':0.9,'green':0.1,'blue':0.1}}]})"),
            ("materials", current.title, current.summary, [],
             "call_tool('lad_set_part_materials', {'artifactID':'current','materials':[{'name':'Brass','density':8.5}],'changes':[{'partID':'base','material':'Brass'}]})"),
            ("an image", current.title, current.summary, [], """
            pathlib.Path('chart.png').write_bytes(base64.b64decode('\(Self.pixel)'))
            call_tool('lad_attach_image', {'path':'chart.png','title':'Chart'})
            """),
            ("a document", current.title, current.summary, [], """
            pathlib.Path('Loads.md').write_text('The shelf carries 4 kg.')
            call_tool('lad_library_add', {'path':'Loads.md','libraryPath':'Memory/Loads.md'})
            """),
        ]
        for vendor in AgentVendor.allCases {
            for (name, title, summary, organize, tools) in deliveries {
                let agent = try Agent(vendor, title: title, summary: summary, organize: organize, tools: tools)
                defer { agent.remove() }
                let service = CodexService(sessions: nil)
                defer { service.endConversation() }
                var library = ProjectLibrary()
                let connection = ProjectLibraryConnection(library: { library }, update: { library = $0 })
                guard case .ready(let delivered) = try? await service.generate(vendor: vendor, prompt: "Follow the attached notes.",
                    current: current, history: [], attachments: [source],
                    partLayout: PartLayout(nodes: [PartNode(id: "base", name: "Base", solidIndices: [0])]),
                    executable: agent.executable.path, model: "", onProgress: { _ in }, python: "/usr/bin/true", library: connection) else {
                    XCTFail("\(vendor.rawValue), \(name)"); continue
                }
                XCTAssertEqual(delivered.script, current.script, "\(vendor.rawValue), \(name)")
                XCTAssertEqual(delivered.title, title, "\(vendor.rawValue), \(name)")
                XCTAssertEqual(delivered.summary, summary, "\(vendor.rawValue), \(name)")
                XCTAssertEqual(delivered.reorganizePartIDs, organize.isEmpty ? nil : organize, "\(vendor.rawValue), \(name)")
                XCTAssertEqual(service.partColorChanges.count, name == "colors" ? 1 : 0, "\(vendor.rawValue), \(name)")
                XCTAssertEqual(service.partMaterialPatch.changes.count, name == "materials" ? 1 : 0, "\(vendor.rawValue), \(name)")
                XCTAssertEqual(service.responseImages.count, name == "an image" ? 1 : 0, "\(vendor.rawValue), \(name)")
                XCTAssertEqual(service.responseLibraryDocuments.count, name == "a document" ? 1 : 0, "\(vendor.rawValue), \(name)")
                XCTAssertEqual(try agent.requests().count, 1, "\(vendor.rawValue), \(name)")
            }
        }
    }

    func testAnUnchangedDesignGetsOneCorrection() async throws {
        for vendor in AgentVendor.allCases {
            for corrected in [true, false] {
                let agent = try Agent(vendor, title: current.title, summary: current.summary, corrected: corrected ? "The notes ask for no change." : nil)
                defer { agent.remove() }
                let service = CodexService(sessions: nil)
                defer { service.endConversation() }
                do {
                    let result = try await service.generate(vendor: vendor, prompt: "Follow the attached notes.", current: current, history: [],
                        attachments: [source], executable: agent.executable.path, model: "", onProgress: { _ in }, python: "/usr/bin/true")
                    XCTAssertTrue(corrected, vendor.rawValue)
                    XCTAssertEqual(result, .response("The notes ask for no change."), vendor.rawValue)
                } catch {
                    XCTAssertFalse(corrected, "\(vendor.rawValue): \(error)")
                    XCTAssertEqual(error.localizedDescription, Self.refusal, vendor.rawValue)
                }
                let requests = try agent.requests()
                XCTAssertEqual(requests.count, 2, vendor.rawValue)
                XCTAssertTrue(try XCTUnwrap(requests.last).hasPrefix("LAD could not accept your final response: " + Self.instructions), vendor.rawValue)
            }
        }
    }

    /// An agent can have built the same program again only to rename the design.
    func testANewTitleOnABuildLikeTheCurrentDesignNeedsTheAgentToSaySo() async throws {
        for vendor in AgentVendor.allCases {
            let agent = try Agent(vendor, title: "Shelf support", summary: current.summary, tools: """
            if not pathlib.Path('built').exists():
                pathlib.Path('bracket.py').write_text(base64.b64decode('\(Data(current.script.utf8).base64EncodedString())').decode())
                artifact = call_tool('lad_build', {'programPath':'bracket.py'})['artifactID']
                pathlib.Path('built').touch()
            """)
            defer { agent.remove() }
            let service = CodexService(sessions: nil)
            defer { service.endConversation() }
            let result = try await service.generate(vendor: vendor, prompt: "Follow the attached notes.", current: current, history: [],
                attachments: [source], executable: agent.executable.path, model: "", onProgress: { _ in })
            guard case .ready(let delivered) = result else { return XCTFail(vendor.rawValue) }
            XCTAssertEqual(delivered.title, "Shelf support", vendor.rawValue)
            XCTAssertEqual(delivered.script, current.script, vendor.rawValue)
            let requests = try agent.requests()
            XCTAssertEqual(requests.count, 2, vendor.rawValue)
            XCTAssertTrue(try XCTUnwrap(requests.last).hasSuffix("""
            deliver the artifact current with them.
            This turn's builds, artifact IDs and staged changes are still available. Send a corrected final response.
            """), vendor.rawValue)
        }
    }

    /// Files sent without words are to be imported. Describing the design anew
    /// imports nothing.
    func testAnImportThatOnlyDescribesTheDesignAnewIsRefused() async throws {
        for vendor in AgentVendor.allCases {
            let agent = try Agent(vendor, title: "Imported bracket", summary: "The attached bracket.")
            defer { agent.remove() }
            let preferences = TestPreferences(codex: vendor == .codex ? agent.executable.path : nil)
            if vendor == .claude { preferences.defaults.set(agent.executable.path, forKey: ClaudeExecutable.preferenceKey) }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-Import-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: folder), defaults: preferences.defaults)
            state.newProject()
            state.selectAgentVendor(vendor)
            let revision = ProjectRevision(model: current, parts: [PartNode(id: "base", name: "Base", solidIndices: [0])])
            state.revisions = [revision]; state.selectedRevisionID = revision.id
            state.pendingAttachments = [source]
            state.submit()
            let deadline = ContinuousClock.now + .seconds(60)
            while state.isWorking, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(state.error, Self.refusal, vendor.rawValue)
            XCTAssertEqual(state.messages.last?.content, "Design could not be completed: " + Self.refusal, vendor.rawValue)
            XCTAssertTrue(state.messages.last?.agentContent?.contains(Self.instructions) == true, vendor.rawValue)
            XCTAssertEqual(state.revisions.map(\.id), [revision.id], vendor.rawValue)
            XCTAssertEqual(state.revisions.first?.model, current, vendor.rawValue)
            XCTAssertEqual(try agent.requests().count, 2, vendor.rawValue)
            await state.prepareToQuit()
        }
    }

    private static let pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="

    /// An agent that delivers the current design under the given title and
    /// summary, and answers a correction with `corrected` if it is given.
    private struct Agent {
        let executable: URL
        private let codex: AppServerFixture?, claude: FakeClaude?

        init(_ vendor: AgentVendor, title: String, summary: String, organize: [String] = [], tools: String = "", corrected: String? = nil) throws {
            func python(_ value: Any) throws -> String {
                "json.loads(base64.b64decode('\(try JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed).base64EncodedString())'))"
            }
            // The scenario's `artifact` is what the agent delivers first.
            let model: [String: Any] = ["artifactID": "current", "title": title, "summary": summary, "reorganizePartIDs": organize]
            let delivery = try python(["status": "ready", "message": "", "model": model])
            let answer = try corrected.map { try python(["status": "message", "message": $0, "model": NSNull()]) } ?? delivery
            switch vendor {
            case .claude:
                claude = try FakeClaude(scenario: """
                import base64
                artifact = 'current'
                \(tools)
                output = \(delivery) if LAUNCH == 1 else \(answer)
                if output['model']: output['model']['artifactID'] = artifact
                send({'type': 'result', 'subtype': 'success', 'is_error': False, 'result': json.dumps(output), 'structured_output': output, 'num_turns': 1})
                """)
                codex = nil
            case .codex:
                codex = try AppServerFixture(onTurn: """
                import base64
                log(params['input'][0]['text'])
                artifact = 'current'
                \(tools)
                output = \(delivery) if not params['input'][0]['text'].startswith('LAD could not accept') else \(answer)
                if output['model']: output['model']['artifactID'] = artifact
                finish(output)
                """)
                claude = nil
            }
            executable = try XCTUnwrap(codex?.executable ?? claude?.executable)
        }

        func requests() throws -> [String] { try claude?.requests() ?? codex?.notes() ?? [] }
        func remove() { codex?.remove(); claude?.remove() }
    }
}
