import Foundation
import XCTest
@testable import LAD

final class CodexRequestViewContextTests: XCTestCase {
    @MainActor
    func testRequestReferencesImmutableSelectionAndOlderOriginRecipeWithoutEmbeddingContents() async throws {
        let selection = target()
        let origin = originModel()
        let fixture = try FakeCodex(responseJSON: readyResponse(), delay: 0.02)
        defer { fixture.remove() }
        _ = try await CodexService().generate(prompt: "Round the selected edge", current: .bracket, history: [],
            executable: fixture.executable.path, model: "", onProgress: { _ in },
            requestView: selection, requestViewModel: origin)
        let request = try text(try fixture.turnRequest())
        let path = try reference("REQUEST VIEW FILE:", in: request)
        let file = try JSONDecoder().decode(CodexRequestViewFile.self, from: fixture.capturedData(at: path))
        XCTAssertEqual(file.requestView, selection)
        XCTAssertEqual(file.originRecipeStatus, "available")
        XCTAssertFalse(file.originMatchesCurrent)
        XCTAssertTrue(request.contains("1 whole parts and 1 native features"))
        XCTAssertTrue(request.contains("Its selection was not made on the current design"))
        let instructions = try XCTUnwrap(try fixture.threadRequest()["developerInstructions"] as? String)
        XCTAssertTrue(instructions.contains("Their native indices apply only to that origin recipe"))
        XCTAssertFalse(request.contains("native indices"), "How to use a selection is in the design instructions.")
        XCTAssertFalse(request.contains("SELECTION_NAME_STAYS_LOCAL"))
        XCTAssertFalse(request.contains("ORIGIN_PROGRAM_STAYS_LOCAL"))
        XCTAssertFalse(request.contains("ORIGINAL_STEP_STAYS_LOCAL"))
        XCTAssertFalse(request.contains("ORIGINAL_BREP_STAYS_LOCAL"))
        let originReference = try XCTUnwrap(file.originModel)
        let stagedOrigin = try JSONDecoder().decode(ModelSpec.self, from: fixture.capturedData(at: originReference.readPath))
        XCTAssertEqual(stagedOrigin.script, origin.script)
        XCTAssertNil(stagedOrigin.sourceSTEP)
        XCTAssertNil(stagedOrigin.inputAssets)
        let manifestPath = try XCTUnwrap(file.originGeometryInputsManifestPath)
        let inputs = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.capturedData(at: manifestPath)) as? [[String: String]])
        XCTAssertEqual(inputs.count, 2)
        for input in inputs {
            let data = try fixture.capturedData(at: XCTUnwrap(input["readPath"]))
            if input["programBinding"] == "imported_model" { XCTAssertEqual(data, origin.sourceSTEP) }
            else { XCTAssertEqual(data, origin.inputAssets?.first?.data) }
            XCTAssertFalse(request.contains(data.base64EncodedString()))
        }
        try fixture.assertJobWasCleanedUp()
    }

    func testHistoricalSelectionsSurviveArchiveAndShareOriginRecipeAndExactInputs() throws {
        let root = try temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let origin = originModel()
        let revision = ProjectRevision(model: origin)
        let selection = target(revisionID: revision.id)
        let messages = [ChatMessage(role: "user", content: "First target", requestView: selection),
                        ChatMessage(role: "user", content: "Use that target again", requestView: selection)]
        let project = LADProject(messages: messages, revisions: [revision], selectedRevisionID: revision.id)
        let reopened = try ProjectStore.decode(ProjectStore.encode(project))
        let files = try CodexFileContext.prepare(current: .bracket, history: reopened.messages, attachments: [], directory: root,
            revisionModels: Dictionary(uniqueKeysWithValues: reopened.revisions.map { ($0.id, $0.model) }))
        let manifest = try JSONDecoder().decode([CodexRequestViewHistoryReference].self,
            from: Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(files.requestViewManifestPath))))
        XCTAssertEqual(manifest.map(\.messageID), messages.map(\.id))
        XCTAssertEqual(manifest.map(\.revisionID), [revision.id, revision.id])
        let staged = try manifest.map {
            try JSONDecoder().decode(CodexRequestViewFile.self, from: Data(contentsOf: URL(fileURLWithPath: $0.requestViewPath)))
        }
        XCTAssertEqual(staged.map(\.requestView), [selection, selection])
        XCTAssertEqual(Set(staged.compactMap { $0.originModel?.readPath }).count, 1,
                       "One revision's complete recipe is staged once even when several messages select it.")
        let assetsFolder = root.appendingPathComponent("context/origin-assets")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: assetsFolder.path).count, 2)
        let recipeURL = URL(fileURLWithPath: try XCTUnwrap(staged[0].originModel?.readPath))
        XCTAssertEqual(try JSONDecoder().decode(ModelSpec.self, from: Data(contentsOf: recipeURL)).script, origin.script)
        XCTAssertEqual(try permissions(recipeURL), 0o600)
        XCTAssertEqual(try permissions(recipeURL.deletingLastPathComponent()), 0o700)
    }

    func testMissingHistoricalOriginRemainsExplicitlyUnavailableWithItsAnchorsIntact() throws {
        let root = try temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let selection = target()
        let message = ChatMessage(role: "user", content: "That selected face", requestView: selection)
        let files = try CodexFileContext.prepare(current: .bracket, history: [message], attachments: [], directory: root)
        let manifest = try JSONDecoder().decode([CodexRequestViewHistoryReference].self,
            from: Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(files.requestViewManifestPath))))
        let file = try JSONDecoder().decode(CodexRequestViewFile.self,
            from: Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(manifest.first?.requestViewPath))))
        XCTAssertEqual(file.requestView, selection)
        XCTAssertNil(file.originModel)
        XCTAssertEqual(file.originRecipeStatus, "unavailable")
        XCTAssertNil(file.originGeometryInputsManifestPath)
        XCTAssertFalse(file.originMatchesCurrent)
    }

    @MainActor
    func testSameTurnSteeringUsesUniqueSelectionFilesAndPreservesEarlierSnapshot() async throws {
        let fixture = try FakeCodex(responseJSON: readyResponse(), delay: 2)
        defer { fixture.remove() }
        let service = CodexService()
        defer { service.cancel() }
        let generation = Task { @MainActor in
            try await service.generate(prompt: "Refine the case", current: nil, history: [],
                executable: fixture.executable.path, model: "", onProgress: { _ in })
        }
        try await waitUntil { service.canSteer }
        let first = target()
        var second = first
        second.features[0].id.localIndex = 8
        second.features[0].anchor?.center = [8, 9, 10]
        let turn = try XCTUnwrap(service.currentTurnID)
        let firstAccepted = try await service.steer(prompt: "This edge", requestView: first, requestViewModel: originModel())
        let secondAccepted = try await service.steer(prompt: "Also this face", requestView: second, requestViewModel: .bracket)
        XCTAssertEqual(firstAccepted, turn)
        XCTAssertEqual(secondAccepted, turn)
        _ = try await generation.value
        let calls = try fixture.rpcRequests().filter { $0["method"] as? String == "turn/steer" }
        XCTAssertEqual(calls.count, 2)
        var paths: [String] = []
        for (call, expected) in zip(calls, [first, second]) {
            let params = try XCTUnwrap(call["params"] as? [String: Any])
            XCTAssertEqual(params["expectedTurnId"] as? String, turn)
            let request = try text(params)
            let path = try reference("REQUEST VIEW FILE:", in: request)
            paths.append(path)
            let file = try JSONDecoder().decode(CodexRequestViewFile.self, from: fixture.capturedData(at: path))
            XCTAssertEqual(file.requestView, expected)
            XCTAssertFalse(file.originMatchesCurrent)
            XCTAssertFalse(request.contains("SELECTION_NAME_STAYS_LOCAL"))
            XCTAssertFalse(request.contains("ORIGIN_PROGRAM_STAYS_LOCAL"))
        }
        XCTAssertEqual(Set(paths).count, 2)
        XCTAssertNotEqual(URL(fileURLWithPath: paths[0]).deletingLastPathComponent(),
                          URL(fileURLWithPath: paths[1]).deletingLastPathComponent())
        XCTAssertEqual(try fixture.rpcRequests().filter { $0["method"] as? String == "turn/start" }.count, 1)
        try fixture.assertJobWasCleanedUp(ending: service)
    }

    @MainActor
    func testRequestWithoutSelectionStagesItsViewWithoutChangingTurnInputKinds() async throws {
        let fixture = try FakeCodex(responseJSON: readyResponse(), delay: 0.02)
        defer { fixture.remove() }
        let empty = ProjectRequestView(revisionID: UUID(), parts: [], features: [])
        _ = try await CodexService().generate(prompt: "Create a block", current: nil, history: [],
            executable: fixture.executable.path, model: "", onProgress: { _ in }, requestView: empty, requestViewModel: .bracket)
        let params = try fixture.turnRequest()
        let request = try text(params)
        let path = try reference("REQUEST VIEW FILE:", in: request)
        XCTAssertEqual(try JSONDecoder().decode(CodexRequestViewFile.self, from: fixture.capturedData(at: path)).requestView, empty)
        XCTAssertTrue(request.contains("request view \(empty.id.uuidString)"))
        XCTAssertTrue(request.contains("nothing selected"))
        XCTAssertFalse(request.contains("Its selection"))
        XCTAssertFalse(request.contains("SAVED REQUEST VIEW MANIFEST FILE:\n"))
        let inputs = try XCTUnwrap(params["input"] as? [[String: Any]])
        XCTAssertEqual(inputs.compactMap { $0["type"] as? String }, ["text"])
    }

    @MainActor
    func testRequestSaysWhenTheSelectionWasMadeOnTheCurrentDesign() async throws {
        let fixture = try FakeCodex(responseJSON: readyResponse(), delay: 0.02)
        defer { fixture.remove() }
        _ = try await CodexService().generate(prompt: "Round the selected edge", current: .bracket, history: [],
            executable: fixture.executable.path, model: "", onProgress: { _ in },
            requestView: target(), requestViewModel: .bracket)
        let request = try text(try fixture.turnRequest())
        let path = try reference("REQUEST VIEW FILE:", in: request)
        XCTAssertTrue(try JSONDecoder().decode(CodexRequestViewFile.self, from: fixture.capturedData(at: path)).originMatchesCurrent)
        XCTAssertTrue(request.contains("Its selection was made on the current design.\n"))
        let instructions = try XCTUnwrap(try fixture.threadRequest()["developerInstructions"] as? String)
        XCTAssertTrue(instructions.contains("When the request says the selection was made on the current design, verify topology"))
    }

    @MainActor
    func testRequestNamesTheDemonstrationShownWhenItWasMade() async throws {
        let fixture = try FakeCodex(responseJSON: readyResponse(), delay: 0.02)
        defer { fixture.remove() }
        var view = ProjectRequestView(revisionID: UUID(), parts: [], features: [])
        let response = UUID()
        view.demonstration = ProjectRequestDemonstration(responseMessageID: response, demonstrationID: "lid-only", step: 2,
                                                         ghostedPartIDs: ["case-lid"])
        _ = try await CodexService().generate(prompt: "Why is that part clear?", current: nil, history: [],
            executable: fixture.executable.path, model: "", onProgress: { _ in }, requestView: view, requestViewModel: .bracket)
        let request = try text(try fixture.turnRequest())
        XCTAssertTrue(request.contains("while step 2 of demonstration lid-only saved with response \(response.uuidString) was shown (step 3 as the user counts)"),
                      "Tools count steps from 0; the user sees them counted from 1.")
        let instructions = try XCTUnwrap(try fixture.threadRequest()["developerInstructions"] as? String)
        XCTAssertTrue(instructions.contains("drawn by lad_screenshot and lad_render through the view"))
        XCTAssertFalse(request.contains("lad_screenshot"), "How to see a request view is in the design instructions.")
        let path = try reference("REQUEST VIEW FILE:", in: request)
        XCTAssertEqual(try JSONDecoder().decode(CodexRequestViewFile.self, from: fixture.capturedData(at: path)).requestView, view)
    }

    @MainActor
    func testSavedDemonstrationsAreListedByFileReferenceOnly() async throws {
        let fixture = try FakeCodex(responseJSON: readyResponse(), delay: 0.02)
        defer { fixture.remove() }
        let part = ProjectSelectedPart(partID: "case-lid", name: "Lid", path: ["Case", "Lid"], solidIndex: 0)
        let demonstration = ProjectDemonstration(title: "DEMONSTRATION_TITLE_STAYS_LOCAL", revisionID: UUID(),
            scriptedAspects: [.highlight], steps: [ProjectDemonstrationStep(caption: "CAPTION_STAYS_LOCAL", transition: 0, hold: 2,
                highlight: [ProjectDemonstrationHighlightGroup(label: "Lid", parts: [part])])])
        let alternative = ProjectDemonstration(id: "base", title: "SECOND_TITLE_STAYS_LOCAL", revisionID: demonstration.revisionID,
            scriptedAspects: [.highlight], steps: demonstration.steps)
        let answer = ChatMessage(role: "assistant", content: "The lid is highlighted.", phase: "response",
                                 demonstrations: [demonstration, alternative])
        let history = [ChatMessage(role: "user", content: "Where is the lid?"), answer,
                       ChatMessage(role: "assistant", content: "Design ready.", phase: "final_answer")]
        _ = try await CodexService().generate(prompt: "Make it thicker", current: .bracket, history: history,
            executable: fixture.executable.path, model: "", onProgress: { _ in })
        let request = try text(try fixture.turnRequest())
        XCTAssertFalse(request.contains("DEMONSTRATION_TITLE_STAYS_LOCAL"))
        XCTAssertFalse(request.contains("SECOND_TITLE_STAYS_LOCAL"))
        XCTAssertFalse(request.contains("CAPTION_STAYS_LOCAL"))
        let path = try reference("SAVED DEMONSTRATION MANIFEST FILE:", in: request)
        let manifest = try JSONDecoder().decode([CodexDemonstrationReference].self, from: fixture.capturedData(at: path))
        XCTAssertEqual(manifest.map(\.responseMessageID), [answer.id, answer.id], "Only responses with demonstrations are listed.")
        XCTAssertEqual(manifest.map(\.demonstrationID), [nil, "base"], "Each of a response's demonstrations is listed, in order.")
        XCTAssertEqual(try JSONDecoder().decode(ProjectDemonstration.self, from: fixture.capturedData(at: manifest[1].demonstrationPath)),
                       alternative)
        let entry = try XCTUnwrap(manifest.first)
        XCTAssertEqual(entry.title, demonstration.title)
        XCTAssertEqual(entry.revisionID, demonstration.revisionID)
        XCTAssertEqual(entry.stepCount, 1)
        XCTAssertEqual(entry.duration, 2)
        XCTAssertEqual(entry.scriptedAspects, [.highlight])
        XCTAssertEqual(try JSONDecoder().decode(ProjectDemonstration.self, from: fixture.capturedData(at: entry.demonstrationPath)),
                       demonstration)

        let quiet = try FakeCodex(responseJSON: readyResponse(), delay: 0.02)
        defer { quiet.remove() }
        _ = try await CodexService().generate(prompt: "Make it thicker", current: .bracket, history: [history[0]],
            executable: quiet.executable.path, model: "", onProgress: { _ in })
        XCTAssertFalse(try text(try quiet.turnRequest()).contains("SAVED DEMONSTRATION MANIFEST FILE"))
    }

    private func target(revisionID: UUID = UUID()) -> ProjectRequestView {
        ProjectRequestView(revisionID: revisionID, capturedAt: Date(timeIntervalSinceReferenceDate: 123),
            parts: [ProjectSelectedPart(partID: "case-lid", name: "SELECTION_NAME_STAYS_LOCAL", path: ["Case", "Lid"], solidIndex: 0)],
            features: [ProjectSelectedFeature(id: CADFeatureID(kind: .edge, solidIndex: 0, localIndex: 4),
                partID: "case-lid", partName: "SELECTION_NAME_STAYS_LOCAL", partPath: ["Case", "Lid"],
                anchor: ProjectSelectionAnchor(geometryType: "circle", center: [1, 2, 3], radius: 4, length: 25.1327412287))])
    }

    private func originModel() -> ModelSpec {
        ModelSpec(title: "Origin case", summary: "Selection origin", units: "mm",
            script: "# ORIGIN_PROGRAM_STAYS_LOCAL\nresult = imported_model\n",
            sourceSTEP: Data("ISO-10303-21;\nORIGINAL_STEP_STAYS_LOCAL\nEND-ISO-10303-21;\n".utf8), sourceName: "original.step",
            inputAssets: [CADInputAsset(id: "reference-input", name: "reference.brep", format: "brep", data: Data("ORIGINAL_BREP_STAYS_LOCAL".utf8))])
    }

    private func text(_ params: [String: Any]) throws -> String {
        let inputs = try XCTUnwrap(params["input"] as? [[String: Any]])
        return try XCTUnwrap(inputs.first { $0["type"] as? String == "text" }?["text"] as? String)
    }

    private func reference(_ marker: String, in request: String) throws -> String {
        let range = try XCTUnwrap(request.range(of: marker + "\n"))
        let line = try XCTUnwrap(request[range.upperBound...].split(separator: "\n", maxSplits: 1).first)
        return try JSONDecoder().decode(String.self, from: Data(line.utf8))
    }

    private func readyResponse() throws -> String {
        let model = ModelSpec.bracket
        let response: [String: Any] = ["status": "ready", "message": "Design ready.", "assetIDs": [], "model": [
            "title": model.title, "summary": model.summary, "units": model.units, "script": model.script]]
        return String(decoding: try JSONSerialization.data(withJSONObject: response), as: UTF8.self)
    }

    private func temporary() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-selection-context-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func permissions(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue & 0o777
    }

    @MainActor
    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(predicate())
    }
}
