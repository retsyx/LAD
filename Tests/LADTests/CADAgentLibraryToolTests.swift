import CryptoKit
import XCTest
@testable import LAD

/// The agent reads and arranges the design's live library, and its changes
/// apply at once.
final class CADAgentLibraryToolTests: XCTestCase {
    private static let pdf = Data("%PDF-1.7\n%%EOF\n".utf8)

    /// The library a connection serves, standing in for the design's.
    @MainActor
    private final class LiveLibrary {
        var library = ProjectLibrary()
        var updates = 0
        var connection: ProjectLibraryConnection {
            ProjectLibraryConnection(library: { self.library }, update: { self.library = $0; self.updates += 1 })
        }
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-library-tools-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    @MainActor
    private func failure(_ tools: CADAgentTools, _ name: String, _ arguments: [String: Any]) async -> String? {
        do {
            _ = try await tools.handle(name: name, arguments: arguments)
            return nil
        } catch { return error.localizedDescription }
    }

    @MainActor
    func testTheAgentListsReadsAndArrangesTheLibrary() async throws {
        let directory = try temporaryDirectory()
        let live = LiveLibrary()
        let datasheets = try live.library.addFolder(named: "Datasheets", in: nil, by: .user)
        try live.library.addDocument(named: "Motor.pdf", data: Self.pdf, in: datasheets, by: .user,
                                     at: Date(timeIntervalSinceReferenceDate: 805_000_000.9998))
        let tools = try CADAgentTools(directory: directory, python: "/missing/python", threads: 1, current: nil,
                                      currentPreview: nil, engine: EngineService(), library: live.connection)
        let workspace = try CADAgentWorkspace(directory: directory)

        // One folder level at a time: the top level, then a folder.
        var metadata = try await tools.handle(name: "lad_library", arguments: [:]).metadata
        var items = try XCTUnwrap(metadata["items"] as? [[String: Any]])
        XCTAssertEqual(items.compactMap { $0["path"] as? String }, ["Datasheets"])
        XCTAssertEqual(items.first?["kind"] as? String, "folder")
        XCTAssertEqual(items.first?["documentsInside"] as? Int, 1)
        metadata = try await tools.handle(name: "lad_library", arguments: ["path": "Datasheets"]).metadata
        XCTAssertEqual(metadata["path"] as? String, "Datasheets")
        items = try XCTUnwrap(metadata["items"] as? [[String: Any]])
        XCTAssertEqual(items.compactMap { $0["path"] as? String }, ["Datasheets/Motor.pdf"])
        XCTAssertEqual(items.last?["kind"] as? String, "document")
        XCTAssertEqual(items.last?["addedBy"] as? String, "user")
        XCTAssertEqual(items.last?["modifiedAt"] as? String, "2026-07-06T03:06:40Z", "Written as in the files staged for the agent.")
        XCTAssertEqual(items.last?["byteCount"] as? Int, Self.pdf.count)
        XCTAssertNil(items.last?["readPath"], "Listing copies nothing.")

        metadata = try await tools.handle(name: "lad_library", arguments: ["path": "datasheets/MOTOR.pdf"]).metadata
        let readPath = try XCTUnwrap(metadata["readPath"] as? String)
        XCTAssertTrue(readPath.hasPrefix(workspace.root.path + "/"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: readPath)), Self.pdf)

        // Notes the agent keeps go in at once, with any missing folders.
        try workspace.write(Data("# Memory\nThe user prefers M3 hardware.\n".utf8), path: "notes/memory.md")
        metadata = try await tools.handle(name: "lad_library_add",
                                          arguments: ["path": "notes/memory.md", "libraryPath": "Agent notes/Memory.md"]).metadata
        XCTAssertEqual(metadata["path"] as? String, "Agent notes/Memory.md")
        XCTAssertEqual(metadata["replaced"] as? Bool, false)
        XCTAssertEqual(try live.library.item(atPath: "Agent notes")?.addedBy, .agent)
        XCTAssertEqual(try live.library.item(atPath: "Agent notes/Memory.md")?.addedBy, .agent)
        let unreplaced = await failure(tools, "lad_library_add", ["path": "notes/memory.md", "libraryPath": "Agent notes/Memory.md"])
        XCTAssertNotNil(unreplaced, "Replacing a document needs replace.")
        try workspace.write(Data("# Memory\nThe user prefers M4 hardware.\n".utf8), path: "notes/memory.md")
        metadata = try await tools.handle(name: "lad_library_add",
            arguments: ["path": "notes/memory.md", "libraryPath": "Agent notes/Memory.md", "replace": true]).metadata
        XCTAssertEqual(metadata["replaced"] as? Bool, true)
        let memory = try XCTUnwrap(try live.library.item(atPath: "Agent notes/Memory.md"))
        XCTAssertEqual(memory.data, Data("# Memory\nThe user prefers M4 hardware.\n".utf8))
        XCTAssertEqual(tools.responseLibraryDocuments(), [memory.id], "A response shows a document it added once.")

        metadata = try await tools.handle(name: "lad_library_create_folder", arguments: ["libraryPath": "Process/CNC"]).metadata
        XCTAssertEqual(metadata["created"] as? Bool, true)
        metadata = try await tools.handle(name: "lad_library_create_folder", arguments: ["libraryPath": "process/cnc"]).metadata
        XCTAssertEqual(metadata["created"] as? Bool, false)

        metadata = try await tools.handle(name: "lad_library_move",
                                          arguments: ["from": "Datasheets/Motor.pdf", "to": "Datasheets/Motors/Stepper.pdf"]).metadata
        XCTAssertEqual(metadata["path"] as? String, "Datasheets/Motors/Stepper.pdf")
        XCTAssertEqual(try live.library.item(atPath: "Datasheets/Motors/Stepper.pdf")?.addedBy, .user,
                       "Moving keeps who added a document.")

        let updates = live.updates
        metadata = try await tools.handle(name: "lad_library_remove", arguments: ["libraryPath": "Datasheets"]).metadata
        XCTAssertEqual(metadata["documentsRemoved"] as? Int, 1)
        XCTAssertEqual(metadata["foldersRemoved"] as? Int, 2)
        XCTAssertEqual(live.updates, updates + 1)
        let listing = try await tools.handle(name: "lad_library", arguments: [:]).metadata
        items = try XCTUnwrap(listing["items"] as? [[String: Any]])
        XCTAssertEqual(items.compactMap { $0["path"] as? String }, ["Agent notes", "Process"])

        _ = try await tools.handle(name: "lad_library_remove", arguments: ["libraryPath": "Agent notes/Memory.md"])
        XCTAssertEqual(tools.responseLibraryDocuments(), [], "A response shows only documents still in the library.")
    }

    @MainActor
    func testTheAgentCannotAddProgramsOrScripts() async throws {
        let directory = try temporaryDirectory()
        let live = LiveLibrary()
        let tools = try CADAgentTools(directory: directory, python: "/missing/python", threads: 1, current: nil,
                                      currentPreview: nil, engine: EngineService(), library: live.connection)
        let workspace = try CADAgentWorkspace(directory: directory)
        try workspace.write(Data("print('hello')\n".utf8), path: "build.py")
        try workspace.write(Data("#!/bin/zsh\nopen -a Calculator\n".utf8), path: "notes.md")
        try workspace.write(Data([0xCF, 0xFA, 0xED, 0xFE, 7, 0, 0, 1]), path: "tool")
        try workspace.write(Data("# Notes\n".utf8), path: "real.md")
        let refused: [(String, [String: Any])] = [
            ("a Python script", ["path": "build.py", "libraryPath": "build.py"]),
            ("a script named as a note", ["path": "notes.md", "libraryPath": "Notes.md"]),
            ("a program named as a datasheet", ["path": "tool", "libraryPath": "Datasheets/Tool.pdf"]),
            ("a note renamed as a program", ["path": "real.md", "libraryPath": "Run.command"]),
            ("an unsupported format", ["path": "real.md", "libraryPath": "Page.html"]),
            ("a file outside the workspace", ["path": "/etc/hosts", "libraryPath": "Hosts.txt"])
        ]
        for (reason, arguments) in refused {
            let message = await failure(tools, "lad_library_add", arguments)
            XCTAssertNotNil(message, reason)
        }
        XCTAssertTrue(live.library.isEmpty, "A refused document creates no folders either.")
        XCTAssertEqual(live.updates, 0)

        _ = try await tools.handle(name: "lad_library_add", arguments: ["path": "real.md", "libraryPath": "Notes.md"])
        let renamed = await failure(tools, "lad_library_move", ["from": "Notes.md", "to": "Notes.sh"])
        XCTAssertNotNil(renamed)
        // Nor a folder macOS would treat as an app once dragged out.
        let folder = await failure(tools, "lad_library_create_folder", ["libraryPath": "Helper.app"])
        XCTAssertTrue(folder?.contains("app or package") == true, folder ?? "")
        XCTAssertEqual(live.library.items.map(\.name), ["Notes.md"])
    }

    @MainActor
    func testATaskWithoutTheProjectHasNoLibrary() async throws {
        let tools = try CADAgentTools(directory: try temporaryDirectory(), python: "/missing/python", threads: 1, current: nil,
                                      currentPreview: nil, engine: EngineService())
        let message = await failure(tools, "lad_library", [:])
        XCTAssertTrue(message?.contains("library is unavailable") == true, message ?? "")
    }

    func testOnlyLADsOwnAgentHasTheLibraryTools() throws {
        let names = ["lad_library", "lad_library_add", "lad_library_create_folder", "lad_library_move", "lad_library_remove"]
        for name in names {
            let tool = try XCTUnwrap(try AgentToolCatalog.native()[name], name)
            XCTAssertTrue(tool.host.nativeOnly, name)
            XCTAssertNil(try AgentToolCatalog.external()[name], name)
        }
    }

    @MainActor
    func testTheRequestSaysHowMuchTheLibraryHolds() async throws {
        let live = LiveLibrary()
        let folder = try live.library.addFolder(named: "Datasheets", in: nil, by: .user)
        try live.library.addDocument(named: "Motor.pdf", data: Self.pdf, in: folder, by: .user)
        let response = #"{"status":"message","message":"Noted.","assetIDs":[],"model":null}"#
        let fixture = try FakeCodex(responseJSON: response, delay: 0)
        defer { fixture.remove() }
        _ = try await CodexService().generate(prompt: "What motor is this?", current: nil, history: [],
                                               executable: fixture.executable.path, model: "", onProgress: { _ in },
                                               library: live.connection)
        let request = try String(contentsOf: fixture.inputURL, encoding: .utf8)
        XCTAssertTrue(request.contains("DESIGN LIBRARY: 1 document and 1 folder.\n\n"), request)
        XCTAssertFalse(request.contains("Motor.pdf"), "The request names no library contents.")
        let instructions = try XCTUnwrap(try fixture.threadRequest()["developerInstructions"] as? String)
        XCTAssertTrue(instructions.contains("The request states how many documents the library holds."))
        XCTAssertFalse(request.contains("lad_library"),
                       "How to use the library is in the design instructions, not repeated with every request.")

        let empty = try FakeCodex(responseJSON: response, delay: 0)
        defer { empty.remove() }
        _ = try await CodexService().generate(prompt: "Hello", current: nil, history: [],
                                               executable: empty.executable.path, model: "", onProgress: { _ in },
                                               library: LiveLibrary().connection)
        XCTAssertTrue(try String(contentsOf: empty.inputURL, encoding: .utf8).contains("DESIGN LIBRARY: empty."))
    }

    /// The design's own agent adds a note during a request; it saves with the
    /// design as an agent's document.
    @MainActor
    func testAProjectRequestsAgentAddsToTheProjectsLibrary() async throws {
        let directory = try temporaryDirectory()
        let codex = try FakeCodex(body: """
        python3 - <<'PY'
        import fcntl, json, pathlib, time, uuid
        pathlib.Path('notes').mkdir(exist_ok=True)
        pathlib.Path('notes/memory.md').write_text('# Memory\\nThe user wants a black anodized finish.\\n')
        identity=str(uuid.uuid4())
        control=pathlib.Path('.lad-tools')
        request={'id':identity,'name':'lad_library_add','arguments':{'path':'notes/memory.md','libraryPath':'Agent notes/Memory.md'}}
        pending=control/'requests'/f'{identity}.tmp'
        pending.write_text(json.dumps(request))
        waiting=open(pending); fcntl.flock(waiting,fcntl.LOCK_EX)
        pending.replace(pending.with_suffix('.json'))
        response=control/'responses'/f'{identity}.json'
        deadline=time.monotonic()+5
        while not response.exists() and time.monotonic()<deadline: time.sleep(0.01)
        assert response.exists(), 'No library response'
        value=json.loads(response.read_text())
        assert not value.get('isError'), value
        pathlib.Path('model.json').write_text(json.dumps({'status':'message','message':'I noted the finish.','assetIDs':[],'model':None}))
        PY
        """)
        defer { codex.remove() }
        let preferences = TestPreferences(codex: codex.executable.path)
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory.appendingPathComponent("autosaves")), defaults: preferences.defaults)
        state.newProject()
        state.prompt = "Remember that I want a black anodized finish."
        state.submit()
        let deadline = ContinuousClock.now + .seconds(120)
        while state.isWorking, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(state.error)
        let memory = try XCTUnwrap(try state.library.item(atPath: "Agent notes/Memory.md"))
        XCTAssertEqual(memory.addedBy, .agent)
        XCTAssertEqual(memory.data, Data("# Memory\nThe user wants a black anodized finish.\n".utf8))
        let response = try XCTUnwrap(state.messages.last)
        XCTAssertEqual(response.phase, "response")
        XCTAssertEqual(response.libraryDocumentIDs, [memory.id], "The response shows the document the agent added.")
        await state.prepareToQuit()
        let url = try XCTUnwrap(state.projectURL)
        ProjectPackage.clearSessionCache()
        let saved = try ProjectStore.read(from: url)
        XCTAssertEqual(saved.library, state.library.items)
        XCTAssertEqual(saved.messages.last?.libraryDocumentIDs, [memory.id])
    }
}
