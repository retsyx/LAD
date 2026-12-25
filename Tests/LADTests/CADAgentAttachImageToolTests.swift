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
    func testAnAttachedImageIsNamedAfterItsFormat() async throws {
        let fixture = try AttachImageFixture()
        defer { fixture.remove() }
        let tools = try fixture.tools()
        let tiff = try fixture.write(try image(red: 90, type: .tiff), "plot.tiff")
        _ = try await tools.handle(name: "lad_attach_image", arguments: ["path": tiff.path, "title": "Cam profile v1.2"])
        let attached = try XCTUnwrap(tools.responseImages().first)
        XCTAssertEqual(attached.name, "Cam profile v1.2.png")
        XCTAssertEqual(attached.fileExtension, "png")
        let photo = try fixture.write(ImageAttachmentTestImage.rotatedHEIC, "photo.heic")
        _ = try await tools.handle(name: "lad_attach_image", arguments: ["path": photo.path, "title": "Worn hinge"])
        XCTAssertEqual(tools.responseImages().last?.name, "Worn hinge.heic")
        let drawing = Data(#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 2 1"><rect width="1" height="1" fill="red"/></svg>"#.utf8)
        for name in ["drawing.svg", "drawing"] {
            let file = try fixture.write(drawing, name)
            _ = try await reportingError { try await tools.handle(name: "lad_attach_image", arguments: ["path": file.path, "title": "Hinge drawing"]) }
            let attached = try XCTUnwrap(tools.responseImages().last)
            XCTAssertEqual(attached.name, "Hinge drawing.png")
            let picture = try Picture(attached)
            XCTAssertEqual([picture.color((0.25, 0.5)), picture.color((0.75, 0.5))], [[255, 0, 0], [255, 255, 255]])
            _ = try await tools.handle(name: "lad_attach_image", arguments: ["title": "Hinge drawing"])
        }
        try SourceImport.validateAttachments(tools.responseImages())

        // One emoji is 18 bytes: after 56 of them and 12 letters, ".png" ends at the limit and ".heic" passes it.
        let title = String(repeating: "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}", count: 56) + String(repeating: "T", count: 12)
        XCTAssertEqual(title.utf8.count + 4, SourceImport.maximumNameBytes)
        do {
            _ = try await tools.handle(name: "lad_attach_image", arguments: ["path": photo.path, "title": title])
            XCTFail("The design cannot save this name.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("too long"), error.localizedDescription) }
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
            ("line separator", ["path": first.path, "title": "Two\u{2028}lines"]),
            ("paragraph separator", ["path": first.path, "title": "Two\u{2029}paragraphs"]),
            ("title ending in a slash", ["path": first.path, "title": "Side A/"]),
            ("title of dots", ["path": first.path, "title": ".."]),
            ("dots after a slash", ["path": first.path, "title": "Side A/."]),
            ("title past the saved name limit", ["path": first.path,
                "title": String(repeating: "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}", count: CADAgentTools.maximumImageTitleLength)]),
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

    @MainActor
    func testAttachingAsksTheDesignForRoomAndGivesItBack() async throws {
        let fixture = try AttachImageFixture()
        defer { fixture.remove() }
        let design = DesignRoom()
        let tools = try fixture.tools(library: design.connection)
        let red = try fixture.write(try image(red: 220), "red.png")
        let large = try fixture.write(try image(red: 20) + Data(count: 1_000), "large.png")
        let redBytes = try Data(contentsOf: red).count, largeBytes = try Data(contentsOf: large).count
        design.free = redBytes
        _ = try await tools.handle(name: "lad_attach_image", arguments: ["path": red.path, "title": "Front"])
        XCTAssertEqual(design.free, 0)
        for title in ["Side", "Front"] {
            do {
                _ = try await tools.handle(name: "lad_attach_image", arguments: ["path": large.path, "title": title])
                XCTFail("The design has no room for this image.")
            } catch { XCTAssertEqual(error.localizedDescription, "The design is full.") }
        }
        XCTAssertEqual(tools.responseImages().map(\.imageData), [try Data(contentsOf: red)])

        design.free = largeBytes - redBytes
        _ = try await tools.handle(name: "lad_attach_image", arguments: ["path": large.path, "title": "Front"])
        XCTAssertEqual(design.free, 0, "A replaced image gives its room to the one that replaces it.")
        _ = try await tools.handle(name: "lad_attach_image", arguments: ["title": "Front"])
        XCTAssertEqual(design.free, largeBytes)
    }

    @MainActor
    func testImportingGeometryAsksTheDesignForRoom() async throws {
        let fixture = try AttachImageFixture()
        defer { fixture.remove() }
        let design = DesignRoom()
        let tools = try fixture.tools(library: design.connection)
        let input = try fixture.write(Data("ISO-10303-21;\n".utf8), "input.step")
        design.free = 13
        do {
            _ = try await tools.handle(name: "lad_import", arguments: ["path": input.path])
            XCTFail("The design has no room for this input.")
        } catch { XCTAssertEqual(error.localizedDescription, "The design is full.") }
        design.free = 14
        do {
            _ = try await tools.handle(name: "lad_import", arguments: ["path": input.path])
            XCTFail("Nothing can build the input here.")
        } catch { XCTAssertNotEqual(error.localizedDescription, "The design is full.") }
        XCTAssertEqual(design.asked, [14, -14])
        XCTAssertEqual(design.free, 14, "An input that doesn't build takes no room.")
    }

    @MainActor
    func testATitleIsAnyOneLineTextThatNamesASavableImage() async throws {
        let fixture = try AttachImageFixture()
        defer { fixture.remove() }
        let tools = try fixture.tools()
        let titles = ["Front/back view", "Before / after", "\u{0645}\u{06CC}\u{200C}\u{062E}\u{0648}\u{0627}\u{0647}\u{0645}",
                      "Family \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}", "\u{200F}\u{05E9}\u{05DC}\u{05D5}\u{05DD}", "Ends with a dot."]
        for (index, title) in titles.enumerated() {
            let url = try fixture.write(try image(red: UInt8(40 + index)), "title-\(index).png")
            _ = try await tools.handle(name: "lad_attach_image", arguments: ["path": url.path, "title": title])
        }
        let images = tools.responseImages()
        XCTAssertEqual(images.map(\.fileExtension), Array(repeating: "png", count: titles.count))
        XCTAssertEqual(images.map(CADAgentTools.imageTitle(of:)), titles)
        try SourceImport.validateAttachments(images)
        let longest = String(repeating: "\u{05E9}", count: CADAgentTools.maximumImageTitleLength)
        XCTAssertLessThanOrEqual(longest.utf8.count + 4, SourceImport.maximumNameBytes)
    }

    @MainActor
    func testARepairKeepsTheImagesItsResponseAttachedBefore() async throws {
        let fixture = try AttachImageFixture()
        defer { fixture.remove() }
        let earlier = try (0..<SourceImport.maximumImages).map { index in
            var image = try SourceImport.imageAttachment(data: try image(red: UInt8(index)), path: "/earlier/\(index).png")
            image.name = "Image \(index).png"
            return image
        }
        let tools = try CADAgentTools(directory: fixture.directory, python: "/missing/python", threads: 1, current: nil,
                                      currentPreview: nil, engine: EngineService(), attachedImages: earlier)
        XCTAssertEqual(tools.responseImages(), earlier, "The repair starts with what its response attached.")
        let replacement = try fixture.write(try image(red: 200), "replacement.png")
        do {
            _ = try await tools.handle(name: "lad_attach_image", arguments: ["path": replacement.path, "title": "Another"])
            XCTFail("The earlier images count toward the response's limit.")
        } catch {}
        let metadata = try await tools.handle(name: "lad_attach_image", arguments: ["path": replacement.path, "title": "image 3"]).metadata
        XCTAssertEqual(metadata["replaced"] as? Bool, true)
        XCTAssertEqual(tools.responseImages().map(\.name), earlier.indices.map { $0 == 3 ? "image 3.png" : "Image \($0).png" })
        _ = try await tools.handle(name: "lad_attach_image", arguments: ["title": "Image 0"])
        XCTAssertEqual(tools.responseImages().count, SourceImport.maximumImages - 1)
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
            let preferences = TestPreferences(codex: fixture.codex.executable.path)
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: fixture.directory.appendingPathComponent("autosaves")), defaults: preferences.defaults)
            defer { await state.prepareToQuit() }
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
        }
    }

    @MainActor
    func testARepairedDesignKeepsTheImagesItsFirstAttemptAttached() async throws {
        let picture = try image(red: 75)
        let fixture = try AgentImageTurnFixture(status: "ready", image: picture,
                                                firstScript: """
            result = cq.Workplane('XY').box(10, 10, 10)
            if lad.print:
                result = result.union(cq.Workplane('XY').box(1, 1, 1).translate((20, 0, 0)))
            """)
        defer { fixture.remove() }
        let preferences = TestPreferences(codex: fixture.codex.executable.path)
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: fixture.directory.appendingPathComponent("autosaves")), defaults: preferences.defaults)
        defer { await state.prepareToQuit() }
        state.newProject()
        state.prompt = "Show me the lid clearance."
        state.submit()
        let deadline = ContinuousClock.now + .seconds(180)
        while state.isWorking, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(state.isWorking)
        XCTAssertNil(state.error)
        XCTAssertTrue(state.messages.contains { $0.role == "system" && $0.content.hasPrefix("CAD validation failed") },
                      "The first attempt's design is repaired.")
        let response = try XCTUnwrap(state.messages.last)
        XCTAssertEqual(response.phase, "final_answer")
        XCTAssertEqual(response.attachments?.map(\.name), ["Lid clearance.png"], "The repair attached nothing and kept the image.")
        XCTAssertEqual(response.attachments?.map(\.imageData), [picture])
    }

    func testTheImageManifestTellsTheAgentWhichImagesItsResponsesAttached() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-response-images-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let reference = try SourceImport.imageAttachment(data: try image(red: 30), name: "Sketch.png")
        let illustration = try SourceImport.imageAttachment(data: try image(red: 240), name: "Lid clearance.png")
        let history = [ChatMessage(role: "user", content: "Make this.", attachments: [reference]),
                       ChatMessage(role: "assistant", content: "Here is the gap.", attachments: [illustration], phase: "response")]
        let current = try SourceImport.imageAttachment(data: ImageAttachmentTestImage.rotatedHEIC, name: "Now.heic")
        let files = try CodexFileContext.prepare(current: nil, history: history, attachments: [current], directory: directory)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode([CodexImageReference].self,
                                          from: Data(contentsOf: URL(fileURLWithPath: try XCTUnwrap(files.imageManifestPath))))
        XCTAssertEqual(manifest.map(\.attachmentID), [current.id, reference.id, illustration.id])
        XCTAssertEqual(manifest.map(\.messageRole), ["user", "user", "assistant"], "The request's own images are the user's.")
        XCTAssertEqual(manifest.map { ($0.file.readPath as NSString?)?.pathExtension }, ["heic", "png", "png"])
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

/// A design with room for `free` more bytes of files.
@MainActor
private final class DesignRoom {
    var free = 0
    private(set) var asked: [Int] = []
    private var reserved: [String: Int] = [:]

    var connection: ProjectLibraryConnection {
        ProjectLibraryConnection(library: { ProjectLibrary() }, update: { _ in }, reserveFiles: { added, removed in
            let bytes = added.values.reduce(0, +) - removed.reduce(0) { $0 + (self.reserved[$1] ?? 0) }
            guard bytes <= self.free else { throw LADError.message("The design is full.") }
            for hash in removed { self.reserved[hash] = nil }
            self.reserved.merge(added) { $1 }
            self.asked.append(bytes)
            self.free -= bytes
        })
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
    func tools(library: ProjectLibraryConnection? = nil) throws -> CADAgentTools {
        try CADAgentTools(directory: directory, python: "/missing/python", threads: 1, current: nil,
                          currentPreview: nil, engine: EngineService(), library: library)
    }

    func write(_ data: Data, _ path: String) throws -> URL { try workspace.write(data, path: path) }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}

/// An agent turn that attaches one workspace image, then answers with `status`
/// or fails. With `firstScript`, that first design builds but fails LAD's
/// final checks, and the repair turn that follows answers with the bracket,
/// attaching nothing.
private struct AgentImageTurnFixture {
    let directory: URL
    let codex: FakeCodex

    init(status: String, image: Data, firstScript: String? = nil) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-AgentImageTurn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let model = ModelSpec.bracket
        func design(_ script: String) -> [String: Any] {
            ["status": "ready", "message": "", "assetIDs": [],
             "model": ["title": model.title, "summary": model.summary, "units": model.units, "script": script]]
        }
        func json(_ value: [String: Any]) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
        }
        let response: [String: Any] = status == "ready"
            ? design(firstScript ?? model.script)
            : ["status": status, "message": "The lid clears the base by 2 mm.", "assetIDs": [], "model": NSNull()]
        let configuration: [String: Any] = ["status": status, "image": image.base64EncodedString(),
            "response": try json(response), "repair": try json(design(model.script)),
            "turns": directory.appendingPathComponent("turns").path]
        let encoded = try JSONSerialization.data(withJSONObject: configuration).base64EncodedString()
        codex = try FakeCodex(body: """
        python3 - <<'PY'
        import base64, fcntl, json, pathlib, sys, time, uuid
        config=json.loads(base64.b64decode('\(encoded)'))
        turns=pathlib.Path(config['turns'])
        turn=int(turns.read_text()) if turns.exists() else 0
        turns.write_text(str(turn+1))
        if turn>0:
            pathlib.Path('model.json').write_text(config['repair'])
            sys.exit(0)
        pathlib.Path('renders').mkdir(exist_ok=True)
        pathlib.Path('renders/clearance.png').write_bytes(base64.b64decode(config['image']))
        identity=str(uuid.uuid4())
        control=pathlib.Path('.lad-tools')
        request={'id':identity,'name':'lad_attach_image','arguments':{'path':'renders/clearance.png','title':'Lid clearance'}}
        pending=control/'requests'/f'{identity}.tmp'
        pending.write_text(json.dumps(request))
        waiting=open(pending); fcntl.flock(waiting,fcntl.LOCK_EX)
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
