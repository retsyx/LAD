import AppKit
import CryptoKit
import UniformTypeIdentifiers
import XCTest
@testable import LAD

/// lad_attach_image attaches workspace images to the agent's response, and
/// only a successful response saves them with its message.
final class CADAgentAttachImageToolTests: XCTestCase {
    @MainActor
    func testAttachingReplacingAndRemovingKeepTheOrderFirstAttached() async throws {
        let fixture = try AttachImageFixture()
        defer { fixture.remove() }
        let tools = try fixture.tools()
        let red = try fixture.write(try image(red: 220), "renders/red.png")
        let blue = try fixture.write(try image(red: 20), "renders/blue.png")
        let green = try fixture.write(try image(red: 120), "green.png")

        var metadata = try await tools.handle(name: "lad_attach_image",
                                              arguments: ["path": red.path, "title": " Lid clearance "]).metadata
        XCTAssertEqual(metadata["attached"] as? Bool, true)
        XCTAssertEqual(metadata["replaced"] as? Bool, false)
        _ = try await tools.handle(name: "lad_attach_image", arguments: ["path": "renders/blue.png", "title": "Section through the hinge"])
        XCTAssertEqual(tools.responseImages().map(\.name), ["Lid clearance.png", "Section through the hinge.png"])
        let first = try XCTUnwrap(tools.responseImages().first)
        XCTAssertEqual(first.imageData, try Data(contentsOf: red), "A PNG is kept exactly as rendered.")
        XCTAssertEqual(first.path, red.path, "The image records the workspace file it came from.")

        metadata = try await tools.handle(name: "lad_attach_image", arguments: ["path": green.path, "title": "lid CLEARANCE"]).metadata
        XCTAssertEqual(metadata["replaced"] as? Bool, true)
        XCTAssertEqual(metadata["images"] as? [String], ["lid CLEARANCE", "Section through the hinge"],
                       "The same title replaces that image in place.")
        XCTAssertEqual(tools.responseImages().map(\.imageData), [try Data(contentsOf: green), try Data(contentsOf: blue)])

        metadata = try await tools.handle(name: "lad_attach_image", arguments: ["title": "Lid clearance"]).metadata
        XCTAssertEqual(metadata["removed"] as? Bool, true)
        XCTAssertEqual(metadata["images"] as? [String], ["Section through the hinge"])
        metadata = try await tools.handle(name: "lad_attach_image", arguments: ["title": "Lid clearance"]).metadata
        XCTAssertEqual(metadata["removed"] as? Bool, false)

        try SourceImport.validateAttachments(tools.responseImages())
        tools.cancel()
        XCTAssertTrue(tools.responseImages().isEmpty, "A canceled task saves nothing.")
    }

    @MainActor
    func testOtherImageFormatsArriveAsPNG() async throws {
        let fixture = try AttachImageFixture()
        defer { fixture.remove() }
        let tools = try fixture.tools()
        let tiff = try fixture.write(try image(red: 90, type: .tiff), "plot.tiff")
        _ = try await tools.handle(name: "lad_attach_image", arguments: ["path": tiff.path, "title": "Cam profile v1.2"])
        let attached = try XCTUnwrap(tools.responseImages().first)
        XCTAssertEqual(attached.name, "Cam profile v1.2.png")
        XCTAssertEqual(attached.fileExtension, "png")
        try SourceImport.validateAttachments([attached])
    }

    @MainActor
    func testRejectsWhatAResponseCannotCarryAndKeepsWhatIsAttached() async throws {
        let fixture = try AttachImageFixture()
        defer { fixture.remove() }
        let tools = try fixture.tools()
        let first = try fixture.write(try image(red: 1), "first.png")
        _ = try await tools.handle(name: "lad_attach_image", arguments: ["path": first.path, "title": "First"])
        try fixture.workspace.write(Data("not an image".utf8), path: "notes.png")
        let rejected: [(String, [String: Any])] = [
            ("not an image", ["path": "notes.png", "title": "Notes"]),
            ("missing file", ["path": "missing.png", "title": "Missing"]),
            ("outside the workspace", ["path": "/etc/hosts", "title": "Hosts"]),
            ("empty title", ["path": first.path, "title": "  "]),
            ("two-line title", ["path": first.path, "title": "Two\nlines"]),
            ("long title", ["path": first.path, "title": String(repeating: "T", count: CADAgentTools.maximumImageTitleLength + 1)]),
            ("no title", ["path": first.path]),
            ("unknown argument", ["path": first.path, "title": "Other", "caption": "Extra"]),
            ("the same image twice", ["path": first.path, "title": "Again"])
        ]
        for (reason, arguments) in rejected {
            do {
                _ = try await tools.handle(name: "lad_attach_image", arguments: arguments)
                XCTFail("Accepted \(reason).")
            } catch {}
        }
        XCTAssertEqual(tools.responseImages().map(\.name), ["First.png"])

        for index in 1..<SourceImport.maximumImages {
            let url = try fixture.write(try image(red: UInt8(10 + index)), "more-\(index).png")
            _ = try await tools.handle(name: "lad_attach_image", arguments: ["path": url.path, "title": "Image \(index)"])
        }
        let extra = try fixture.write(try image(red: 200), "extra.png")
        do {
            _ = try await tools.handle(name: "lad_attach_image", arguments: ["path": extra.path, "title": "One too many"])
            XCTFail("A response holds at most \(SourceImport.maximumImages) images.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("“First”"), error.localizedDescription) }
        _ = try await tools.handle(name: "lad_attach_image", arguments: ["path": extra.path, "title": "First"])
        XCTAssertEqual(tools.responseImages().count, SourceImport.maximumImages, "Replacing one keeps room for it.")
        XCTAssertEqual(tools.responseImages().first?.imageData, try Data(contentsOf: extra))
    }

    func testOnlyLADsOwnAgentCanAttachImages() throws {
        let native = try XCTUnwrap(try AgentToolCatalog.native()["lad_attach_image"])
        XCTAssertTrue(native.host.nativeOnly)
        XCTAssertFalse(native.host.returnsImage, "The agent already reviewed the image it attaches.")
        XCTAssertNil(try AgentToolCatalog.external()["lad_attach_image"])
    }

    @MainActor
    func testOnlyASuccessfulResponseHandsOffItsImages() async throws {
        let picture = try image(red: 150)
        for status in ["message", "ready", "unsupported", "failed"] {
            let fixture = try AgentImageTurnFixture(status: status, image: picture)
            defer { fixture.remove() }
            let service = CodexService()
            do {
                _ = try await service.generate(prompt: "Show me the lid clearance", current: .bracket, history: [],
                    executable: fixture.codex.executable.path, model: "", onProgress: { _ in },
                    python: EngineService.defaultPython)
                XCTAssertNotEqual(status, "failed")
            } catch { XCTAssertEqual(status, "failed", error.localizedDescription) }
            let saved = ["message", "ready"].contains(status)
            XCTAssertEqual(service.responseImages.map(\.name), saved ? ["Lid clearance.png"] : [], status)
            XCTAssertEqual(service.responseImages.map(\.imageData), saved ? [picture] : [], status)
            service.cancel()
            XCTAssertTrue(service.responseImages.isEmpty)
        }
    }

    @MainActor
    func testAnswerAndDesignResponsesSaveTheirImagesWithTheirMessages() async throws {
        let picture = try image(red: 60)
        for status in ["message", "ready"] {
            let fixture = try AgentImageTurnFixture(status: status, image: picture)
            defer { fixture.remove() }
            let oldCodex = UserDefaults.standard.object(forKey: "codexPath")
            UserDefaults.standard.set(fixture.codex.executable.path, forKey: "codexPath")
            defer {
                if let oldCodex { UserDefaults.standard.set(oldCodex, forKey: "codexPath") }
                else { UserDefaults.standard.removeObject(forKey: "codexPath") }
            }
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: fixture.directory.appendingPathComponent("autosaves")))
            state.newProject()
            state.prompt = "Show me the lid clearance."
            state.submit()
            let deadline = ContinuousClock.now + .seconds(120)
            while state.isWorking, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertFalse(state.isWorking)
            XCTAssertNil(state.error, status)
            let response = try XCTUnwrap(state.messages.last)
            XCTAssertEqual(response.role, "assistant")
            XCTAssertEqual(response.phase, status == "message" ? "response" : "final_answer")
            XCTAssertEqual(response.attachments?.map(\.name), ["Lid clearance.png"], status)
            XCTAssertEqual(response.attachments?.map(\.imageData), [picture])
            XCTAssertNil(state.messages.first { $0.role == "user" }?.attachments, "The request itself had no images.")

            let project = LADProject(messages: state.messages, revisions: state.revisions, selectedRevisionID: state.selectedRevisionID)
            let restored = try ProjectStore.decode(ProjectStore.encode(project))
            XCTAssertEqual(restored.messages.last?.attachments, response.attachments, "The images are saved with the design.")
            await state.prepareToQuit()
        }
    }

    func testTheImageManifestTellsTheAgentWhichImagesItsResponsesAttached() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-response-images-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let reference = try SourceImport.imageAttachment(data: try image(red: 30), name: "Sketch.png")
        let illustration = try SourceImport.imageAttachment(data: try image(red: 240), name: "Lid clearance.png")
        let history = [ChatMessage(role: "user", content: "Make this.", attachments: [reference]),
                       ChatMessage(role: "assistant", content: "Here is the gap.", attachments: [illustration], phase: "response")]
        let current = try SourceImport.imageAttachment(data: try image(red: 90), name: "Now.png")
        let files = try CodexFileContext.prepare(current: nil, history: history, attachments: [current], directory: directory)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode([CodexImageReference].self,
                                          from: Data(contentsOf: URL(fileURLWithPath: try XCTUnwrap(files.imageManifestPath))))
        XCTAssertEqual(manifest.map(\.attachmentID), [current.id, reference.id, illustration.id])
        XCTAssertEqual(manifest.map(\.messageRole), [nil, "user", "assistant"])
    }

    private func image(red: UInt8, type: UTType = .png) throws -> Data {
        let pixels = Data(Array(repeating: [red, UInt8(90), UInt8(180), UInt8(255)], count: 4).flatMap { $0 })
        let provider = try XCTUnwrap(CGDataProvider(data: pixels as CFData))
        let image = try XCTUnwrap(CGImage(width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let encoded = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(encoded, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return encoded as Data
    }
}

private struct AttachImageFixture {
    let directory: URL
    let workspace: CADAgentWorkspace

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-attach-image-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        workspace = try CADAgentWorkspace(directory: directory)
    }

    @MainActor
    func tools() throws -> CADAgentTools {
        try CADAgentTools(directory: directory, python: "/missing/python", threads: 1, current: nil,
                          currentPreview: nil, engine: EngineService())
    }

    func write(_ data: Data, _ path: String) throws -> URL { try workspace.write(data, path: path) }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}

/// An agent turn that attaches one workspace image, then answers with `status`
/// or fails.
private struct AgentImageTurnFixture {
    let directory: URL
    let codex: FakeCodex

    init(status: String, image: Data) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-AgentImageTurn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let model = ModelSpec.bracket
        let response: [String: Any] = status == "ready"
            ? ["status": "ready", "message": "", "assetIDs": [],
               "model": ["title": model.title, "summary": model.summary, "units": model.units, "script": model.script]]
            : ["status": status, "message": "The lid clears the base by 2 mm.", "assetIDs": [], "model": NSNull()]
        let configuration: [String: Any] = ["status": status, "image": image.base64EncodedString(),
            "response": String(decoding: try JSONSerialization.data(withJSONObject: response), as: UTF8.self)]
        let encoded = try JSONSerialization.data(withJSONObject: configuration).base64EncodedString()
        codex = try FakeCodex(body: """
        python3 - <<'PY'
        import base64, json, pathlib, sys, time, uuid
        config=json.loads(base64.b64decode('\(encoded)'))
        pathlib.Path('renders').mkdir(exist_ok=True)
        pathlib.Path('renders/clearance.png').write_bytes(base64.b64decode(config['image']))
        identity=str(uuid.uuid4())
        control=pathlib.Path('.lad-tools')
        request={'id':identity,'name':'lad_attach_image','arguments':{'path':'renders/clearance.png','title':'Lid clearance'}}
        pending=control/'requests'/f'{identity}.tmp'
        pending.write_text(json.dumps(request))
        pending.replace(pending.with_suffix('.json'))
        response=control/'responses'/f'{identity}.json'
        deadline=time.monotonic()+5
        while not response.exists() and time.monotonic()<deadline: time.sleep(0.01)
        assert response.exists(), 'No attach response'
        value=json.loads(response.read_text())
        assert not value.get('isError'), value
        if config['status']=='failed':
            print('Image fixture failed after attaching',file=sys.stderr)
            sys.exit(1)
        pathlib.Path('model.json').write_text(config['response'])
        PY
        """)
    }

    func remove() {
        codex.remove()
        try? FileManager.default.removeItem(at: directory)
    }
}
