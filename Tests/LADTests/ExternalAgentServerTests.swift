import AppKit
import Foundation
import Network
import SwiftUI
import XCTest
@testable import LAD

final class ExternalAgentServerTests: XCTestCase {
    @MainActor
    func testCredentialsPersistOnlyTheirDigestAndRevocationInvalidatesPreviouslyCapturedClients() async throws {
        let fixture = try makeFixture()
        let issued = try fixture.server.access.create(name: "  Local assistant  ", capabilities: [.build])
        XCTAssertEqual(issued.client.name, "Local assistant")
        XCTAssertEqual(issued.client.capabilities, [.read, .build])
        XCTAssertEqual(issued.token.utf8.count, 64)
        let persisted = try XCTUnwrap(fixture.defaults.data(forKey: ExternalAgentAccess.clientsKey))
        XCTAssertFalse(String(decoding: persisted, as: UTF8.self).contains(issued.token))
        XCTAssertNotEqual(issued.client.credentialHash, issued.token)
        let restored = ExternalAgentAccess(defaults: fixture.defaults)
        XCTAssertEqual(restored.authenticate("Bearer \(issued.token)")?.id, issued.client.id)
        XCTAssertNil(restored.authenticate(issued.token))
        XCTAssertNil(restored.authenticate("Bearer " + String(repeating: "0", count: 64)))
        fixture.server.access.revoke(issued.client.id)
        XCTAssertNil(fixture.server.access.authenticate("Bearer \(issued.token)"))
        do {
            _ = try await fixture.server.call(name: "lad_projects", arguments: [:], client: issued.client)
            XCTFail("A captured client value must not survive credential revocation.")
        } catch { XCTAssertEqual(error.localizedDescription, ProjectAgentError.denied.localizedDescription) }
    }

    /// Claude Code 2.1.354 skips a server that has a "url" and no "type".
    @MainActor
    func testCopiedConfigurationNamesTheTransportAndIsTheDocumentedOne() async throws {
        let fixture = try makeFixture()
        try await fixture.start()
        func server(in configuration: String) throws -> [String: Any] {
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(configuration.utf8)) as? [String: Any])
            return try XCTUnwrap((object["mcpServers"] as? [String: Any])?["lad"] as? [String: Any])
        }
        let copied = try server(in: fixture.server.configuration(token: "client-token"))
        XCTAssertEqual(copied["type"] as? String, "http")
        XCTAssertEqual(copied["url"] as? String, fixture.server.endpoint)
        XCTAssertEqual(copied["headers"] as? [String: String], ["Authorization": "Bearer client-token"])

        let documented = try server(in: try documentedExample("json", containing: "mcpServers"))
        XCTAssertEqual(Set(documented.keys), Set(copied.keys))
        XCTAssertEqual(documented["type"] as? String, "http")
    }

    /// curl asks before it sends more than 1 MB, and gives up on a refusal.
    @MainActor
    func testDocumentedCommandUploadsLargeFilesAndShowsWhyOneIsRefused() async throws {
        let fixture = try makeFixture()
        let state = try fixture.addProject()
        let issued = try fixture.server.access.create(name: "Uploader", capabilities: [.build])
        try await fixture.start()
        let task = try await begin(fixture.server, state: state, client: issued.client)
        let uploadURL = try XCTUnwrap(task["uploadURL"] as? String), taskID = try XCTUnwrap(task["taskID"] as? String)
        let command = try documentedExample("sh", containing: "curl")
        // Reports what curl sent, without changing the command.
        try Data("write-out = \"\\n%{http_code} %{size_upload}\"\n".utf8).write(to: fixture.directory.appendingPathComponent(".curlrc"))
        let file = fixture.directory.appendingPathComponent("candidate.py")
        func upload(_ data: Data, to url: String, token: String) async throws -> (reply: [String: Any], status: Int, sent: Int, exit: Int32) {
            try data.write(to: file)
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            process.currentDirectoryURL = fixture.directory
            process.environment = ["PATH": "/usr/bin:/bin", "CURL_HOME": fixture.directory.path, "LAD_MCP_TOKEN": token, "LAD_UPLOAD_URL": url]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try await withCheckedThrowingContinuation { (ended: CheckedContinuation<Void, Error>) in
                process.terminationHandler = { _ in ended.resume() }
                do { try process.run() } catch { process.terminationHandler = nil; ended.resume(throwing: error) }
            }
            let lines = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).components(separatedBy: "\n")
            let counts = try XCTUnwrap(lines.last?.split(separator: " ").compactMap { Int($0) })
            let reply = try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any]
            return (try XCTUnwrap(reply), try XCTUnwrap(counts.first), try XCTUnwrap(counts.last), process.terminationStatus)
        }
        let limit = ProjectAgentSession.maximumUploadBytes
        var large = Data(count: 3_000_000)
        for index in stride(from: 0, to: large.count, by: 4_096) { large[index] = UInt8(truncatingIfNeeded: index / 4_096) }
        for data in [Data("result = cq.Solid.makeBox(2, 3, 4)\n".utf8), Data(count: 1_048_577), Data(count: limit), large] {
            let accepted = try await upload(data, to: uploadURL, token: issued.token)
            XCTAssertEqual(accepted.status, 201)
            XCTAssertEqual(accepted.exit, 0)
            XCTAssertEqual(accepted.sent, data.count)
            XCTAssertEqual(accepted.reply["byteCount"] as? Int, data.count)
        }
        let uploads = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-Agent-\(taskID)/uploads")
        let stored = try FileManager.default.contentsOfDirectory(at: uploads, includingPropertiesForKeys: nil)
        XCTAssertEqual(stored.count, 4)
        XCTAssertTrue(try stored.contains { try Data(contentsOf: $0.appendingPathComponent("candidate.py")) == large })

        let unknown = uploadURL.replacingOccurrences(of: taskID, with: UUID().uuidString)
        for (data, url, token, status, reason) in [
            (large, uploadURL, "wrong", 401, "A valid LAD client credential is required."),
            (large, unknown, issued.token, 404, "The agent task or its design is no longer available."),
            (Data(count: limit + 1), uploadURL, issued.token, 413, "A request can hold at most 64 MB.")
        ] {
            let refused = try await upload(data, to: url, token: token)
            XCTAssertEqual(refused.status, status)
            XCTAssertEqual(refused.reply["error"] as? String, reason)
            XCTAssertEqual(refused.exit, 22, "curl reports the failure.")
            XCTAssertEqual(refused.sent, 0, "A refused file is not even sent.")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: uploads.path).count, 4)
    }

    /// The example of BUILDING.md in a language that contains some text.
    private func documentedExample(_ language: String, containing text: String) throws -> String {
        let guide = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../BUILDING.md").standardizedFileURL, encoding: .utf8)
        return try XCTUnwrap(guide.components(separatedBy: "```\(language)\n").dropFirst()
            .compactMap { $0.components(separatedBy: "```").first }.first { $0.contains(text) })
    }

    @MainActor
    func testDesignAllowlistAndCapabilitiesApplyBeforeAnyWorkOrNativeDialog() async throws {
        let fixture = try makeFixture()
        let first = try fixture.addProject(), second = try fixture.addProject()
        let restricted = try fixture.server.access.create(name: "Reader", capabilities: [], projectIDs: [first.projectDocumentID]).client
        let listed = try metadata(try await fixture.server.call(name: "lad_projects", arguments: [:], client: restricted))
        let projects = try XCTUnwrap(listed["projects"] as? [[String: Any]])
        XCTAssertEqual(projects.compactMap { $0["projectID"] as? String }, [first.projectDocumentID.uuidString])
        for name in ["lad_build", "lad_commit", "lad_export_step", "lad_screenshot", "lad_project_create", "lad_project_open"] {
            do {
                _ = try await fixture.server.call(name: name, arguments: [:], client: restricted)
                XCTFail("\(name) must be denied before parsing task arguments or opening UI.")
            } catch { XCTAssertEqual(error.localizedDescription, ProjectAgentError.denied.localizedDescription, name) }
        }
        do {
            _ = try await fixture.server.call(name: "lad_task_begin", arguments: ["projectID": second.projectDocumentID.uuidString, "request": "Inspect"], client: restricted)
            XCTFail("An unauthorized design must not receive a task or audit.")
        } catch { XCTAssertEqual(error.localizedDescription, ProjectAgentError.denied.localizedDescription) }
        XCTAssertTrue(first.taskAudits.isEmpty)
        XCTAssertTrue(second.taskAudits.isEmpty)
        XCTAssertTrue(first.messages.isEmpty)
        XCTAssertNil(first.projectURL, "Discovery alone must not save an empty design.")
    }

    @MainActor
    func testTasksAndAuditStayWithTheirClientAndDesignAndCancellationIsIsolated() async throws {
        let fixture = try makeFixture()
        let first = try fixture.addProject(), second = try fixture.addProject()
        let one = try fixture.server.access.create(name: "First", capabilities: [.build]).client
        let two = try fixture.server.access.create(name: "Second", capabilities: [.build]).client
        let firstTask = try await begin(fixture.server, state: first, client: one)
        let secondTask = try await begin(fixture.server, state: second, client: two)
        let firstID = try XCTUnwrap(firstTask["taskID"] as? String), secondID = try XCTUnwrap(secondTask["taskID"] as? String)
        let versions = try await fixture.server.call(name: "lad_versions", arguments: ["taskID": firstID], client: one)
        XCTAssertEqual(Array(versions.keys), ["content"],
                       "Agents see structured content instead of the text and images when a result has both.")
        XCTAssertNotNil(try metadata(versions)["items"])
        _ = try await fixture.server.call(name: "lad_versions", arguments: ["taskID": secondID], client: two)
        do {
            _ = try await fixture.server.call(name: "lad_task_status", arguments: ["taskID": firstID], client: two)
            XCTFail("A client must not discover another client's task.")
        } catch { XCTAssertEqual(error.localizedDescription, ProjectAgentError.unavailable.localizedDescription) }
        XCTAssertEqual(first.taskAudits.first?.externalClient?.clientID, one.id.uuidString)
        XCTAssertEqual(second.taskAudits.first?.externalClient?.clientID, two.id.uuidString)
        XCTAssertEqual(first.taskAudits.first?.events.map(\.title), ["lad_versions"])
        XCTAssertEqual(second.taskAudits.first?.events.map(\.title), ["lad_versions"])
        XCTAssertTrue(first.messages.isEmpty)
        XCTAssertTrue(second.messages.isEmpty)
        _ = try await fixture.server.call(name: "lad_task_cancel", arguments: ["taskID": firstID], client: one)
        XCTAssertEqual(first.taskAudits.first?.status, "canceled")
        let remaining = try metadata(try await fixture.server.call(name: "lad_task_status", arguments: ["taskID": secondID], client: two))
        XCTAssertEqual(remaining["status"] as? String, "running")
        fixture.server.access.revoke(two.id)
        XCTAssertEqual(second.taskAudits.first?.status, "canceled")
    }

    /// The user can recolor parts while a task goes on.
    @MainActor
    func testAScreenshotShowsTheColorsInTheWindowNow() async throws {
        let fixture = try makeFixture()
        let state = try fixture.addProject()
        let corners = [[0.0, 0, 0], [2, 0, 0], [2, 3, 0], [0, 3, 0], [0, 0, 4], [2, 0, 4], [2, 3, 4], [0, 3, 4]]
        let faces = [[0, 2, 1], [0, 3, 2], [4, 5, 6], [4, 6, 7], [0, 1, 5], [0, 5, 4], [1, 2, 6], [1, 6, 5], [2, 3, 7], [2, 7, 6], [3, 0, 4], [3, 4, 7]]
        var preview = candidate().preview
        preview.vertices = corners
        preview.triangles = faces
        preview.triangleSolids = Array(repeating: 0, count: 12)
        let revision = ProjectRevision(model: candidate().model, preview: preview, parts: preview.parts,
                                       partColors: ["body": PartColor(red: 0.9, green: 0, blue: 0)])
        state.revisions = [revision]
        state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        let viewport = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        state.viewportView = viewport
        viewport.update(mesh: state.displayedMesh, mode: .shaded, grid: false, command: nil, selectedSolids: [], hiddenSolids: [])
        while viewport.isPreparingCaptureResources { try await Task.sleep(for: .milliseconds(5)) }
        let client = try fixture.server.access.create(name: "Viewer", capabilities: [.capture]).client
        let begun = try await begin(fixture.server, state: state, client: client)
        let task = try XCTUnwrap(begun["taskID"] as? String)
        for color in [PartColor(red: 0, green: 0, blue: 0.9), PartColor(red: 0, green: 0.9, blue: 0)] {
            state.setPartColor(color, for: "body")
            let result = try await fixture.server.call(name: "lad_screenshot", arguments: ["taskID": task], client: client)
            let content = try XCTUnwrap(result["content"] as? [[String: Any]])
            let png = try XCTUnwrap(content.compactMap { $0["data"] as? String }.first.flatMap { Data(base64Encoded: $0) })
            let image = try XCTUnwrap(NSBitmapImageRep(data: png))
            let middle = try XCTUnwrap(image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB))
            XCTAssertLessThan(middle.redComponent, 0.4)
            XCTAssertGreaterThan(color.blue > 0 ? middle.blueComponent : middle.greenComponent,
                                 (color.blue > 0 ? middle.greenComponent : middle.blueComponent) + 0.3)
        }
    }

    @MainActor
    func testStaleCandidateCannotChangeHistoryAndCurrentColorCommitKeepsSelectedRevision() throws {
        let fixture = try makeFixture()
        let state = try fixture.addProject()
        let client = ProjectExternalAgentIdentity(clientID: "test-client", name: "Test assistant")
        let obsolete = state.agentSnapshot(), staleTask = UUID()
        try state.beginExternalAgentAudit(id: staleTask, client: client, request: "Create a box")
        state.hiddenSolids = [0]
        XCTAssertThrowsError(try state.commitExternalAgent(candidate(), taskID: staleTask, artifactID: "candidate", expectedStateToken: obsolete.stateToken, key: "old", snapshot: obsolete))
        XCTAssertTrue(state.revisions.isEmpty)
        XCTAssertNil(state.mesh)
        XCTAssertNil(state.externalAgentReceipt(clientID: client.clientID, key: "old"))

        let snapshot = state.agentSnapshot(), taskID = UUID()
        try state.beginExternalAgentAudit(id: taskID, client: client, request: "Create a box")
        let revisionID = try state.commitExternalAgent(candidate(), taskID: taskID, artifactID: "candidate", expectedStateToken: snapshot.stateToken, key: "first", snapshot: snapshot)
        XCTAssertEqual(state.revisions.count, 1)
        XCTAssertEqual(state.selectedRevisionID, revisionID)
        XCTAssertTrue(state.messages.isEmpty)
        let source = try XCTUnwrap(state.current)
        let colored = ProjectAgentCandidate(model: source, preview: try XCTUnwrap(state.mesh), colorChanges: [CADPartColorChange(partID: "body", color: PartColor(red: 0.8, green: 0.3, blue: 0.2))])
        let colorSnapshot = state.agentSnapshot(), colorTask = UUID()
        try state.beginExternalAgentAudit(id: colorTask, client: client, request: "Color the body")
        let sameID = try state.commitExternalAgent(colored, taskID: colorTask, artifactID: "current", expectedStateToken: colorSnapshot.stateToken, key: "color", snapshot: colorSnapshot)
        XCTAssertEqual(sameID, revisionID)
        XCTAssertEqual(state.revisions.count, 1)
        XCTAssertEqual(state.selectedRevisionID, revisionID)
        XCTAssertEqual(state.revisions[0].partColors?["body"], colored.colorChanges.first?.color)
    }

    @MainActor
    func testCommittedCandidatesCarryMaterialAssignmentsAndDesignMaterials() throws {
        let fixture = try makeFixture()
        let state = try fixture.addProject()
        let client = ProjectExternalAgentIdentity(clientID: "test-client", name: "Test assistant")
        let resin = PartMaterial(name: "Tough resin", density: 1.18)
        let library = PartMaterialLibrary.shared.customMaterials
        var built = candidate()
        built.materials = CADPartMaterialPatch(changes: [CADPartMaterialChange(partID: "body", material: resin)], definitions: [resin])
        let snapshot = state.agentSnapshot(), taskID = UUID()
        try state.beginExternalAgentAudit(id: taskID, client: client, request: "Create a resin box")
        let revisionID = try state.commitExternalAgent(built, taskID: taskID, artifactID: "candidate",
            expectedStateToken: snapshot.stateToken, key: "resin", snapshot: snapshot)
        XCTAssertEqual(state.revisions.first { $0.id == revisionID }?.partMaterials, ["body": resin])
        XCTAssertEqual(state.projectMaterials, [resin])

        let steel = PartMaterial(name: "Steel, Mild", density: 7.85)
        let current = ProjectAgentCandidate(model: try XCTUnwrap(state.current), preview: try XCTUnwrap(state.mesh), colorChanges: [],
            materials: CADPartMaterialPatch(changes: [CADPartMaterialChange(partID: "body", material: steel)]))
        let materialSnapshot = state.agentSnapshot(), materialTask = UUID()
        XCTAssertEqual(materialSnapshot.materials.assignments, ["body": resin])
        try state.beginExternalAgentAudit(id: materialTask, client: client, request: "Make it steel")
        let sameID = try state.commitExternalAgent(current, taskID: materialTask, artifactID: "current",
            expectedStateToken: materialSnapshot.stateToken, key: "steel", snapshot: materialSnapshot)
        XCTAssertEqual(sameID, revisionID)
        XCTAssertEqual(state.revisions.count, 1)
        XCTAssertEqual(state.revisions[0].partMaterials, ["body": steel])
        XCTAssertEqual(state.projectMaterials, [resin])
        XCTAssertEqual(PartMaterialLibrary.shared.customMaterials, library, "Agent materials never enter the library")
    }

    @MainActor
    func testCommitRetryUsesPersistedReceiptAfterTaskEndAndReopenWithoutDuplicateRevision() async throws {
        let fixture = try makeFixture()
        let state = try fixture.addProject()
        let issued = try fixture.server.access.create(name: "Writer", capabilities: [.commit])
        let task = try await begin(fixture.server, state: state, client: issued.client)
        let id = try XCTUnwrap(task["taskID"] as? String), taskID = try XCTUnwrap(UUID(uuidString: id))
        let expected = try XCTUnwrap(task["expectedStateToken"] as? String), snapshot = state.agentSnapshot()
        let revisionID = try state.commitExternalAgent(candidate(), taskID: taskID, artifactID: "candidate-1", expectedStateToken: expected, key: "retry-1", snapshot: snapshot)
        let arguments: [String: Any] = ["taskID": id, "artifactID": "candidate-1", "expectedStateToken": expected, "idempotencyKey": "retry-1"]
        let first = try metadata(try await fixture.server.call(name: "lad_commit", arguments: arguments, client: issued.client))
        XCTAssertEqual(first["revisionID"] as? String, revisionID.uuidString)
        XCTAssertEqual((first["persistence"] as? [String: Any])?["status"] as? String, "saved")
        do {
            _ = try await fixture.server.call(name: "lad_versions", arguments: ["taskID": id], client: issued.client)
            XCTFail("Completed tasks must not start additional CAD operations with a finished audit.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("task is complete")) }
        _ = try await fixture.server.call(name: "lad_task_end", arguments: ["taskID": id], client: issued.client)
        let retry = try metadata(try await fixture.server.call(name: "lad_commit", arguments: arguments, client: issued.client))
        XCTAssertEqual(retry["revisionID"] as? String, revisionID.uuidString)
        XCTAssertEqual(state.revisions.count, 1)
        var wrongArtifact = arguments
        wrongArtifact["artifactID"] = "another-candidate"
        do {
            _ = try await fixture.server.call(name: "lad_commit", arguments: wrongArtifact, client: issued.client)
            XCTFail("An idempotency key cannot authorize another candidate.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("another commit")) }

        let savedURL = try XCTUnwrap(state.projectURL)
        let saved = try ProjectStore.read(from: savedURL)
        let reopened = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: fixture.directory), python: "/usr/bin/true")
        reopened.loadProject(saved, from: savedURL)
        fixture.states.append(reopened)
        let coordinator = ProjectWindowCoordinator()
        coordinator.register(ProjectWindowSession(state: reopened), id: UUID(), sourceURL: savedURL)
        let freshServer = ExternalAgentServer(defaults: fixture.defaults, coordinator: coordinator)
        defer { freshServer.stop() }
        let afterReopen = try metadata(try await freshServer.call(name: "lad_commit", arguments: arguments, client: issued.client))
        XCTAssertEqual(afterReopen["revisionID"] as? String, revisionID.uuidString)
        XCTAssertEqual(reopened.revisions.count, 1)
        XCTAssertEqual(reopened.taskAudits.first?.commitArtifactID, "candidate-1")
    }

    @MainActor
    func testATaskStartsOnlyOnTheChosenOneOfSeveralOpenCopies() async throws {
        let fixture = try makeFixture()
        let files = try fixture.saveWithCopy()
        let original = try fixture.open(files.original), copy = try fixture.open(files.copy)
        let client = try fixture.server.access.create(name: "Writer", capabilities: [.commit]).client
        let projectID = original.projectDocumentID.uuidString
        XCTAssertEqual(copy.projectDocumentID.uuidString, projectID)
        func begin(_ token: String? = nil) async throws -> [String: Any] {
            var arguments = ["projectID": projectID, "request": "Inspect this design"]
            arguments["stateToken"] = token
            return try metadata(try await fixture.server.call(name: "lad_task_begin", arguments: arguments, client: client))
        }
        await assertConflict("2 open designs (“Bracket”, “Bracket copy”) have this projectID, as copies of one another. Pass the stateToken that lad_projects lists for the intended one.") {
            _ = try await begin()
        }
        XCTAssertTrue(original.taskAudits.isEmpty && copy.taskAudits.isEmpty)

        let listed = try await list(fixture.server, client)
        XCTAssertEqual(Set(listed.compactMap { $0["name"] as? String }), ["Bracket", "Bracket copy"])
        XCTAssertEqual(listed.compactMap { $0["folder"] as? String }, Array(repeating: ProjectSaveLocation.displayName(for: fixture.directory), count: 2))
        let token = try XCTUnwrap(listed.first { $0["name"] as? String == "Bracket copy" }?["stateToken"] as? String)
        // It still tells the copies apart once the design has changed.
        copy.hiddenSolids = [0]
        XCTAssertNotEqual(copy.agentStateToken, token)
        let task = try await begin(token)
        XCTAssertEqual(task["name"] as? String, "Bracket copy")
        XCTAssertEqual(task["expectedStateToken"] as? String, copy.agentStateToken)
        XCTAssertEqual(copy.taskAudits.count, 1)
        XCTAssertTrue(original.taskAudits.isEmpty)
        let status = try metadata(try await fixture.server.call(name: "lad_task_status", arguments: ["taskID": try XCTUnwrap(task["taskID"])], client: client))
        XCTAssertEqual(status["name"] as? String, "Bracket copy")

        // A token for a design since closed is no reason to use another.
        fixture.close(copy)
        await assertConflict("No open design has this projectID and stateToken. List the open designs again with lad_projects.") { _ = try await begin(token) }
        await assertConflict("No open design has this projectID and stateToken. List the open designs again with lad_projects.") { _ = try await begin("unknown") }
        XCTAssertTrue(original.taskAudits.isEmpty)
        let alone = try await begin()
        XCTAssertEqual(alone["name"] as? String, "Bracket")
        let remaining = try await list(fixture.server, client)
        XCTAssertEqual(remaining.count, 1)
        XCTAssertNil(remaining.first?["folder"])
    }

    @MainActor
    func testAccessToADesignDoesNotCoverItsCopies() async throws {
        let fixture = try makeFixture()
        let files = try fixture.saveWithCopy()
        var original = try fixture.open(files.original), copy = try fixture.open(files.copy)
        let id = original.projectDocumentID
        let client = try fixture.server.access.create(name: "Reader", capabilities: [], projectIDs: [id],
                                                      projectFiles: [try XCTUnwrap(original.externalAgentFile)]).client
        func assertOnly(_ state: AppState?, _ what: String, line: UInt = #line) async throws {
            let listed = try await list(fixture.server, client)
            XCTAssertEqual(listed.compactMap { $0["stateToken"] as? String }, state.map { [$0.agentStateToken] } ?? [], what, line: line)
            do {
                let task = try await begin(fixture.server, state: state ?? copy, client: client)
                XCTAssertEqual(task["name"] as? String, state?.projectDisplayName, what, line: line)
                _ = try await fixture.server.call(name: "lad_task_end", arguments: ["taskID": try XCTUnwrap(task["taskID"])], client: client)
            } catch { XCTAssertEqual(error.localizedDescription, state == nil ? ProjectAgentError.denied.localizedDescription : "", what, line: line) }
            XCTAssertTrue(copy.taskAudits.isEmpty, what, line: line)
        }
        try await assertOnly(original, "Both are open.")
        do {
            _ = try await fixture.server.call(name: "lad_task_begin", arguments: ["projectID": id.uuidString, "stateToken": copy.agentStateToken, "request": "Inspect"], client: client)
            XCTFail("A copy's token gives no access to it.")
        } catch { XCTAssertEqual(error.localizedDescription, ProjectAgentError.denied.localizedDescription) }
        await fixture.closeAndSave(original)
        try await assertOnly(nil, "Only the copy is open.")

        // The original gets another name in Finder, and the copy its former one.
        await fixture.closeAndSave(copy)
        let renamed = fixture.directory.appendingPathComponent("Shelf holder.lad")
        try FileManager.default.moveItem(at: files.original, to: renamed)
        try FileManager.default.moveItem(at: files.copy, to: files.original)
        copy = try fixture.open(files.original)
        try await assertOnly(nil, "Only the copy is open, in the original's place.")
        original = try fixture.open(renamed)
        try await assertOnly(original, "The original has another name.")

        // iCloud can deliver a version as a new package.
        await fixture.closeAndSave(original)
        let delivered = fixture.directory.appendingPathComponent(".delivered.lad")
        try FileManager.default.copyItem(at: renamed, to: delivered)
        _ = try FileManager.default.replaceItemAt(renamed, withItemAt: delivered)
        original = try fixture.open(renamed)
        try await assertOnly(original, "Its file was replaced by a newer version.")
        await fixture.closeAndSave(original)
        try FileManager.default.moveItem(at: renamed, to: fixture.directory.appendingPathComponent("Shelf.lad"))
        original = try fixture.open(fixture.directory.appendingPathComponent("Shelf.lad"))
        let restarted = ExternalAgentAccess(defaults: fixture.defaults)
        XCTAssertEqual(restarted.current(client.id)?.projectFiles?.map(\.path), [ProjectFileOrigin.canonicalURL(renamed).path])
        try await assertOnly(original, "The new package was renamed.")
        XCTAssertEqual(fixture.server.access.current(client.id)?.projectCount, 1)
    }

    @MainActor
    func testAccessToTwoCopiesAsksWhichOneToUse() async throws {
        let fixture = try makeFixture()
        let files = try fixture.saveWithCopy()
        let original = try fixture.open(files.original), copy = try fixture.open(files.copy)
        let client = try fixture.server.access.create(name: "Reader", capabilities: [], projectIDs: [original.projectDocumentID],
                                                      projectFiles: try [original, copy].map { try XCTUnwrap($0.externalAgentFile) }).client
        XCTAssertEqual(client.projectCount, 2)
        let listed = try await list(fixture.server, client)
        XCTAssertEqual(listed.count, 2)
        await assertConflict("2 open designs (“Bracket”, “Bracket copy”) have this projectID, as copies of one another. Pass the stateToken that lad_projects lists for the intended one.") {
            _ = try await self.begin(fixture.server, state: original, client: client)
        }
        fixture.close(original)
        let task = try await begin(fixture.server, state: copy, client: client)
        XCTAssertEqual(task["name"] as? String, "Bracket copy")
    }

    @MainActor
    func testAccessGivenBeforeADesignHasAFileStaysWithTheFileItGets() async throws {
        let fixture = try makeFixture()
        let state = try fixture.addProject()
        XCTAssertNil(state.externalAgentFile)
        let client = try fixture.server.access.create(name: "Writer", capabilities: [.commit], projectIDs: [state.projectDocumentID], projectFiles: []).client
        let another = try fixture.server.access.create(name: "Reader", capabilities: [], projectIDs: [state.projectDocumentID]).client
        let task = try await begin(fixture.server, state: state, client: client)
        let snapshot = state.agentSnapshot(), taskID = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(task["taskID"] as? String)))
        _ = try state.commitExternalAgent(candidate(), taskID: taskID, artifactID: "candidate", expectedStateToken: snapshot.stateToken, key: "first", snapshot: snapshot)
        try await state.flushExternalAgentCommit()
        let url = try XCTUnwrap(state.projectURL)
        _ = try await fixture.server.call(name: "lad_task_status", arguments: ["taskID": taskID.uuidString], client: client)
        XCTAssertEqual(fixture.server.access.current(client.id)?.projectFiles, [try XCTUnwrap(state.externalAgentFile)])

        let copyURL = url.deletingLastPathComponent().appendingPathComponent("Copy.lad")
        try FileManager.default.copyItem(at: url, to: copyURL)
        let copy = try fixture.open(copyURL)
        let listed = try await list(fixture.server, client)
        XCTAssertEqual(listed.compactMap { $0["stateToken"] as? String }, [state.agentStateToken])
        // Nothing tells which of them this client was meant to use.
        let unknown = try await list(fixture.server, another)
        XCTAssertTrue(unknown.isEmpty)
        await assertConflict("Several copies of this design are open, and this client was given access before its file was known. Ask the user to leave only the intended one open, then try again.") {
            _ = try await self.begin(fixture.server, state: state, client: another)
        }
        fixture.close(copy)
        let begun = try await begin(fixture.server, state: state, client: another)
        XCTAssertEqual(begun["name"] as? String, state.projectDisplayName)
    }

    @MainActor
    func testCommitRetryIsAnsweredForTheTasksOwnDesignWhenACopyIsOpen() async throws {
        let fixture = try makeFixture()
        let files = try fixture.saveWithCopy()
        let state = try fixture.open(files.original)
        let client = try fixture.server.access.create(name: "Writer", capabilities: [.commit]).client
        let task = try await begin(fixture.server, state: state, client: client)
        let id = try XCTUnwrap(task["taskID"] as? String), expected = try XCTUnwrap(task["expectedStateToken"] as? String)
        let revisionID = try state.commitExternalAgent(candidate(), taskID: try XCTUnwrap(UUID(uuidString: id)), artifactID: "candidate",
                                                       expectedStateToken: expected, key: "retry", snapshot: state.agentSnapshot())
        try await state.flushExternalAgentCommit()
        // The copies hold the commit and its receipt too.
        let copies = try (0..<4).map { index in
            let url = fixture.directory.appendingPathComponent("Later copy \(index).lad")
            try FileManager.default.copyItem(at: files.original, to: url)
            return try fixture.open(url)
        }
        let arguments: [String: Any] = ["taskID": id, "artifactID": "candidate", "expectedStateToken": expected, "idempotencyKey": "retry"]
        for ended in [false, true] {
            if ended { _ = try await fixture.server.call(name: "lad_task_end", arguments: ["taskID": id], client: client) }
            let retry = try metadata(try await fixture.server.call(name: "lad_commit", arguments: arguments, client: client))
            XCTAssertEqual(retry["revisionID"] as? String, revisionID.uuidString)
            XCTAssertEqual(retry["stateToken"] as? String, state.agentStateToken)
        }
        // Once it was closed, nothing tells which copy the task was for.
        fixture.close(state)
        for copy in copies.dropFirst(2) { fixture.close(copy) }
        await assertConflict("This commit is already in 2 open designs (“Later copy 0”, “Later copy 1”), which are copies of one another. Nothing was changed. Start a new task for further work.") {
            _ = try await fixture.server.call(name: "lad_commit", arguments: arguments, client: client)
        }
        fixture.close(copies[1])
        let alone = try metadata(try await fixture.server.call(name: "lad_commit", arguments: arguments, client: client))
        XCTAssertEqual(alone["stateToken"] as? String, copies[0].agentStateToken)
        XCTAssertEqual(copies[0].revisions.count, 1)
    }

    @MainActor
    func testFailedSavingKeepsAcceptedCommitRetryableUntilStorageIsFixed() async throws {
        let fixture = try makeFixture()
        let blockedDirectory = fixture.directory.appendingPathComponent("blocked-save-folder", isDirectory: true)
        try Data("This regular file deliberately blocks directory creation.".utf8).write(to: blockedDirectory)
        let state = try fixture.addProject(rootDirectory: blockedDirectory)
        let issued = try fixture.server.access.create(name: "Retrying writer", capabilities: [.commit])
        let task = try await begin(fixture.server, state: state, client: issued.client)
        let id = try XCTUnwrap(task["taskID"] as? String), taskID = try XCTUnwrap(UUID(uuidString: id))
        let expected = try XCTUnwrap(task["expectedStateToken"] as? String)
        let revisionID = try state.commitExternalAgent(candidate(), taskID: taskID, artifactID: "candidate-1",
            expectedStateToken: expected, key: "save-retry", snapshot: state.agentSnapshot())
        let arguments: [String: Any] = ["taskID": id, "artifactID": "candidate-1", "expectedStateToken": expected, "idempotencyKey": "save-retry"]
        let failed = try metadata(try await fixture.server.call(name: "lad_commit", arguments: arguments, client: issued.client))
        XCTAssertEqual(failed["committed"] as? Bool, true)
        XCTAssertEqual(failed["revisionID"] as? String, revisionID.uuidString)
        let persistence = try XCTUnwrap(failed["persistence"] as? [String: Any])
        XCTAssertEqual(persistence["status"] as? String, "failed")
        XCTAssertNotNil(persistence["error"] as? String)
        XCTAssertEqual(state.revisions.count, 1)
        XCTAssertTrue(state.hasUnsavedChanges)

        try FileManager.default.removeItem(at: blockedDirectory)
        try FileManager.default.createDirectory(at: blockedDirectory, withIntermediateDirectories: false)
        let retried = try metadata(try await fixture.server.call(name: "lad_commit", arguments: arguments, client: issued.client))
        XCTAssertEqual(retried["committed"] as? Bool, true)
        XCTAssertEqual(retried["revisionID"] as? String, revisionID.uuidString)
        XCTAssertEqual((retried["persistence"] as? [String: Any])?["status"] as? String, "saved")
        XCTAssertEqual(state.revisions.count, 1)
        XCTAssertFalse(state.hasUnsavedChanges)
        let saved = try ProjectStore.read(from: XCTUnwrap(state.projectURL))
        XCTAssertEqual(saved.revisions.map(\.id), [revisionID])
        XCTAssertEqual(saved.taskAudits?.first?.commitKey, "save-retry")
    }

    @MainActor
    func testLiveEndpointRejectsUntrustedRequestsAndUploadsExactTaskScopedBytes() async throws {
        let fixture = try makeFixture()
        let state = try fixture.addProject()
        let owner = try fixture.server.access.create(name: "Owner", capabilities: [.build])
        let other = try fixture.server.access.create(name: "Other", capabilities: [.build])
        try await fixture.start()
        let endpoint = try XCTUnwrap(fixture.server.endpoint), port = try XCTUnwrap(URLComponents(string: endpoint)?.port)
        let headers = ["host": "127.0.0.1:\(port)", "authorization": "Bearer \(owner.token)", "content-type": "application/json",
                       "mcp-protocol-version": "2025-11-25", "accept": "application/json, text/event-stream"]
        let ping = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}".utf8)
        var missingAuth = headers; missingAuth.removeValue(forKey: "authorization")
        XCTAssertEqual(fixture.server.admit(LoopbackHTTPRequest(method: "POST", target: "/mcp", headers: missingAuth, body: Data()))?.status, 401)
        var foreignHost = headers; foreignHost["host"] = "attacker.example:\(port)"
        XCTAssertEqual(fixture.server.admit(LoopbackHTTPRequest(method: "POST", target: "/mcp", headers: foreignHost, body: Data()))?.status, 403)
        var foreignOrigin = headers; foreignOrigin["origin"] = "https://attacker.example"
        XCTAssertEqual(fixture.server.admit(LoopbackHTTPRequest(method: "POST", target: "/mcp", headers: foreignOrigin, body: Data()))?.status, 403)
        var oversizedMCP = headers; oversizedMCP["content-length"] = String(4 * 1024 * 1024 + 1)
        XCTAssertEqual(fixture.server.admit(LoopbackHTTPRequest(method: "POST", target: "/mcp", headers: oversizedMCP, body: Data()))?.status, 413)
        XCTAssertEqual(fixture.server.admit(LoopbackHTTPRequest(method: "POST", target: "/m%63p", headers: oversizedMCP, body: Data()))?.status, 404,
                       "An encoded endpoint must not bypass the MCP body cap before accumulation.")
        let badID = Data("{\"jsonrpc\":\"2.0\",\"id\":true,\"method\":\"ping\"}".utf8)
        let invalidID = await fixture.server.handle(LoopbackHTTPRequest(method: "POST", target: "/mcp", headers: headers, body: badID))
        let invalidMethod = await fixture.server.handle(LoopbackHTTPRequest(method: "GET", target: "/mcp", headers: headers, body: Data()))
        let validPing = await fixture.server.handle(LoopbackHTTPRequest(method: "POST", target: "/mcp", headers: headers, body: ping))
        XCTAssertEqual(invalidID.status, 400)
        XCTAssertEqual(invalidMethod.status, 405)
        XCTAssertEqual(validPing.status, 200)

        var modernHeaders = headers
        modernHeaders["mcp-protocol-version"] = "2026-07-28"
        modernHeaders["mcp-method"] = "server/discover"
        let discover = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 2, "method": "server/discover", "params": ["_meta": ["io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": [:]]]])
        let discovered = await fixture.server.handle(LoopbackHTTPRequest(method: "POST", target: "/mcp", headers: modernHeaders, body: discover))
        XCTAssertEqual(discovered.status, 200)
        modernHeaders["mcp-method"] = "tools/call"
        let mismatched = await fixture.server.handle(LoopbackHTTPRequest(method: "POST", target: "/mcp", headers: modernHeaders, body: discover))
        XCTAssertEqual(mismatched.status, 400)

        let task = try await begin(fixture.server, state: state, client: owner.client)
        let uploadURL = try XCTUnwrap(task["uploadURL"] as? String), taskID = try XCTUnwrap(task["taskID"] as? String)
        var uploadHead = headers
        uploadHead["content-type"] = "application/octet-stream"
        uploadHead["content-length"] = String(ProjectAgentSession.maximumUploadBytes)
        let uploadTarget = "/tasks/\(taskID)/files?name=reference.bin"
        XCTAssertNil(fixture.server.admit(LoopbackHTTPRequest(method: "POST", target: uploadTarget, headers: uploadHead, body: Data())))
        uploadHead["authorization"] = "Bearer \(other.token)"
        XCTAssertEqual(fixture.server.admit(LoopbackHTTPRequest(method: "POST", target: uploadTarget, headers: uploadHead, body: Data()))?.status, 404,
                       "Another client must be rejected from headers before its claimed upload body arrives.")
        let data = Data([0, 255, 13, 10, 42])
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var uploadComponents = try XCTUnwrap(URLComponents(string: uploadURL))
        uploadComponents.queryItems = [URLQueryItem(name: "name", value: "référence.bin")]
        var upload = URLRequest(url: try XCTUnwrap(uploadComponents.url))
        upload.httpMethod = "POST"; upload.httpBody = data; upload.timeoutInterval = 5
        upload.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        upload.setValue("Bearer \(owner.token)", forHTTPHeaderField: "Authorization")
        let (uploaded, uploadResponse) = try await session.data(for: upload)
        XCTAssertEqual((uploadResponse as? HTTPURLResponse)?.statusCode, 201)
        let descriptor = try XCTUnwrap(JSONSerialization.jsonObject(with: uploaded) as? [String: Any])
        let downloadURL = try XCTUnwrap(descriptor["downloadURL"] as? String)
        var download = URLRequest(url: try XCTUnwrap(URL(string: downloadURL)))
        download.timeoutInterval = 5
        download.setValue("Bearer \(owner.token)", forHTTPHeaderField: "Authorization")
        let (downloaded, downloadResponse) = try await session.data(for: download)
        XCTAssertEqual((downloadResponse as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(downloaded, data)
        let disposition = try XCTUnwrap((downloadResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition"))
        XCTAssertTrue(disposition.unicodeScalars.allSatisfy(\.isASCII), "Unicode upload names need a safe HTTP header representation.")
        download.setValue("Bearer \(other.token)", forHTTPHeaderField: "Authorization")
        let (_, denied) = try await session.data(for: download)
        XCTAssertEqual((denied as? HTTPURLResponse)?.statusCode, 404)
        _ = try await fixture.server.call(name: "lad_task_cancel", arguments: ["taskID": taskID], client: owner.client)
        download.setValue("Bearer \(owner.token)", forHTTPHeaderField: "Authorization")
        let (_, canceled) = try await session.data(for: download)
        XCTAssertEqual((canceled as? HTTPURLResponse)?.statusCode, 404)
    }

    @MainActor
    func testNativeHTTPWorkflowBuildsRendersExportsCommitsAndReplaysSavedDesign() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for the full native HTTP CAD workflow.")
        }
        let fixture = try makeFixture()
        let python = try await CADRuntimeManager.resolvePython(EngineService.defaultPython)
        let state = try fixture.addProject(python: python)
        let issued = try fixture.server.access.create(name: "Native HTTP test", capabilities: [.build, .commit, .export])
        try await fixture.start()
        let endpoint = try XCTUnwrap(fixture.server.endpoint)
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        let listed = try metadata(try await httpTool(client, endpoint: endpoint, token: issued.token, name: "lad_projects", arguments: [:]))
        XCTAssertEqual((listed["projects"] as? [[String: Any]])?.count, 1)
        let task = try metadata(try await httpTool(client, endpoint: endpoint, token: issued.token, name: "lad_task_begin",
            arguments: ["projectID": state.projectDocumentID.uuidString, "request": "Create a 2 by 3 by 4 mm box", "model": "test-client-model"]))
        let taskID = try XCTUnwrap(task["taskID"] as? String), expected = try XCTUnwrap(task["expectedStateToken"] as? String)
        let source = Data("result = cq.Solid.makeBox(2, 3, 4)\n".utf8)
        let uploadURL = try XCTUnwrap(task["uploadURL"] as? String)
        var upload = URLRequest(url: try XCTUnwrap(URL(string: uploadURL + "?name=box.py")))
        upload.httpMethod = "POST"; upload.httpBody = source; upload.timeoutInterval = 10
        upload.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        upload.setValue("Bearer \(issued.token)", forHTTPHeaderField: "Authorization")
        let (uploaded, response) = try await client.data(for: upload)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 201)
        let programID = try XCTUnwrap((JSONSerialization.jsonObject(with: uploaded) as? [String: Any])?["fileID"] as? String)
        let built = try metadata(try await httpTool(client, endpoint: endpoint, token: issued.token, name: "lad_build",
            arguments: ["taskID": taskID, "programID": programID]))
        let artifactID = try XCTUnwrap(built["artifactID"] as? String)
        XCTAssertTrue(state.revisions.isEmpty, "Speculative builds must leave the live design unchanged.")
        let inspected = try metadata(try await httpTool(client, endpoint: endpoint, token: issued.token, name: "lad_inspect",
            arguments: ["taskID": taskID, "artifactID": artifactID, "kind": "summary"]))
        XCTAssertEqual(inspected["volume"] as? Double ?? -1, 24, accuracy: 1e-8)
        _ = try await httpTool(client, endpoint: endpoint, token: issued.token, name: "lad_validate", arguments: ["taskID": taskID, "artifactID": artifactID])
        _ = try await httpTool(client, endpoint: endpoint, token: issued.token, name: "lad_measure", arguments: ["taskID": taskID, "artifactID": artifactID, "solidIndices": [0]])
        let rendered = try await httpTool(client, endpoint: endpoint, token: issued.token, name: "lad_render",
            arguments: ["taskID": taskID, "artifactID": artifactID, "view": "isometric", "width": 256, "height": 256])
        let image = try XCTUnwrap((rendered["content"] as? [[String: Any]])?.first { $0["type"] as? String == "image" })
        let png = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(image["data"] as? String)))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertEqual(bitmap.pixelsWide, 256)
        XCTAssertEqual(bitmap.pixelsHigh, 256)
        var sampledColors = Set<String>()
        for y in stride(from: 0, to: 256, by: 16) {
            for x in stride(from: 0, to: 256, by: 16) {
                if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) {
                    sampledColors.insert("\(Int(color.redComponent * 255)),\(Int(color.greenComponent * 255)),\(Int(color.blueComponent * 255))")
                }
            }
        }
        XCTAssertGreaterThan(sampledColors.count, 3, "The native render must contain shaded CAD pixels, rather than only an empty background.")
        let renderEvent = try XCTUnwrap(state.taskAudits.first?.events.first { $0.title == "lad_render" && $0.status == "completed" })
        XCTAssertEqual(renderEvent.imageData, png, "Tool Activity must retain the exact PNG returned over MCP.")
        let exported = try await httpTool(client, endpoint: endpoint, token: issued.token, name: "lad_export_step", arguments: ["taskID": taskID, "artifactID": artifactID])
        let stepID = try XCTUnwrap(metadata(exported)["path"] as? String)
        // Clients that prefer structured content show their agent nothing else.
        for result in [rendered, exported] { XCTAssertNil(result["structuredContent"]) }
        let files = (exported["content"] as? [[String: Any]] ?? []).compactMap { item -> [String: Any]? in
            guard let text = item["text"] as? String, let bytes = text.data(using: .utf8) else { return nil }
            return try? JSONSerialization.jsonObject(with: bytes) as? [String: Any]
        }.flatMap { $0["files"] as? [[String: Any]] ?? [] }
        let file = try XCTUnwrap(files.first { $0["fileID"] as? String == stepID },
                                 "The text content must carry usable download references.")
        var download = URLRequest(url: try XCTUnwrap(URL(string: try XCTUnwrap(file["downloadURL"] as? String))))
        download.setValue("Bearer \(issued.token)", forHTTPHeaderField: "Authorization")
        let (step, stepResponse) = try await client.data(for: download)
        XCTAssertEqual((stepResponse as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(decoding: step.prefix(100), as: UTF8.self).contains("ISO-10303-21"))
        var commitArguments: [String: Any] = ["taskID": taskID, "artifactID": artifactID, "expectedStateToken": expected, "idempotencyKey": "http-box-commit"]
        do {
            _ = try await httpTool(client, endpoint: endpoint, token: issued.token, name: "lad_commit", arguments: commitArguments)
            XCTFail("A new design has no title or summary to fall back on.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Repeat the commit with title and summary."), error.localizedDescription) }
        XCTAssertTrue(state.revisions.isEmpty)
        commitArguments["title"] = "HTTP box"; commitArguments["summary"] = "A native external-agent box."
        let committed = try metadata(try await httpTool(client, endpoint: endpoint, token: issued.token, name: "lad_commit", arguments: commitArguments))
        XCTAssertEqual(committed["committed"] as? Bool, true)
        XCTAssertEqual((committed["persistence"] as? [String: Any])?["status"] as? String, "saved")
        XCTAssertEqual(state.revisions.count, 1)
        XCTAssertEqual(state.mesh?.volume ?? -1, 24, accuracy: 1e-8)
        XCTAssertTrue(state.messages.isEmpty)
        _ = try await httpTool(client, endpoint: endpoint, token: issued.token, name: "lad_task_end", arguments: ["taskID": taskID])
        let retried = try metadata(try await httpTool(client, endpoint: endpoint, token: issued.token, name: "lad_commit", arguments: commitArguments))
        XCTAssertEqual(retried["revisionID"] as? String, committed["revisionID"] as? String)
        XCTAssertEqual(state.revisions.count, 1)
        ProjectPackage.clearSessionCache()
        let saved = try ProjectStore.read(from: XCTUnwrap(state.projectURL))
        let recipe = try XCTUnwrap(saved.revisions.first?.model)
        XCTAssertEqual(Data(recipe.script.utf8), source)
        XCTAssertEqual([recipe.title, recipe.summary], ["HTTP box", "A native external-agent box."])
        XCTAssertNil(saved.revisions.first?.preview)
        XCTAssertTrue(saved.messages.isEmpty)
        let audit = try XCTUnwrap(saved.taskAudits?.first)
        XCTAssertTrue(audit.events.contains { $0.title == "lad_commit" && $0.status == "completed" })
        XCTAssertTrue(audit.events.contains { $0.title == "lad_build" && $0.files?.first?.data == source })
        XCTAssertEqual(audit.events.first { $0.id == renderEvent.id }?.imageData, png, "The render is part of the saved activity log.")
        XCTAssertTrue(audit.events.allSatisfy { $0.imageData == nil || $0.title == "lad_render" })
        let replay = try await EngineService().buildPreview(recipe, python: python, threads: 2)
        XCTAssertEqual(replay.volume, 24, accuracy: 1e-8)
        XCTAssertNotEqual(replay.brepPath, state.mesh?.brepPath, "Reopening must replay the portable program independently of the task's native cache.")
    }

    /// A long task issues hundreds of files. Repeating them all with every
    /// result would fill the agent's context.
    @MainActor
    func testResultsListOnlyTheFilesTheyNameAndTheTaskListsThemAll() async throws {
        let fixture = try makeFixture()
        let native = fixture.directory.appendingPathComponent("native.brep")
        try Data("DBRep_DrawableShape\n".utf8).write(to: native)
        let state = try fixture.addProject()
        var box = candidate().preview
        box.brepPath = native.path
        let snapshot = state.agentSnapshot(), earlier = UUID()
        try state.beginExternalAgentAudit(id: earlier, client: ProjectExternalAgentIdentity(clientID: "earlier", name: "Earlier"), request: "Create a box")
        _ = try state.commitExternalAgent(ProjectAgentCandidate(model: candidate().model, preview: box, colorChanges: []), taskID: earlier,
                                          artifactID: "box", expectedStateToken: snapshot.stateToken, key: "box", snapshot: snapshot)
        let issued = try fixture.server.access.create(name: "Long task", capabilities: [.build])
        try await fixture.start()
        let http = URLSession(configuration: .ephemeral)
        defer { http.invalidateAndCancel() }
        let begun = try await begin(fixture.server, state: state, client: issued.client)
        let taskID = try XCTUnwrap(begun["taskID"] as? String), uploadURL = try XCTUnwrap(begun["uploadURL"] as? String)
        func call(_ name: String, _ arguments: [String: Any] = [:]) async throws -> [String: Any] {
            try await fixture.server.call(name: name, arguments: arguments.merging(["taskID": taskID]) { $1 }, client: issued.client)
        }
        func files(_ result: [String: Any]) throws -> [[String: Any]] {
            let text = try XCTUnwrap((result["content"] as? [[String: Any]])?.last?["text"] as? String)
            return try XCTUnwrap((JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])?["files"] as? [[String: Any]])
        }
        func size(_ result: [String: Any]) throws -> Int { try JSONSerialization.data(withJSONObject: result, options: .withoutEscapingSlashes).count }

        let programID = try await uploadProgram(candidate().model.script, task: begun, token: issued.token)
        let first = try await call("lad_inspect")
        var named: [[String]] = [[programID]]
        // The program is the design's own, so its geometry needs no CAD engine.
        for number in 1...50 {
            let built = try await call("lad_build", ["programID": programID, "title": "Variant \(number)"])
            let values = try metadata(built), listed = try files(built).compactMap { $0["fileID"] as? String }
            XCTAssertEqual(Set(listed), Set([values["programID"], values["metadataPath"]].compactMap { $0 as? String }))
            XCTAssertEqual(listed.count, 2)
            XCTAssertTrue(Set(listed).isDisjoint(with: named.joined()), "Each build issues its own files.")
            named.append(listed)
        }
        let last = try await call("lad_inspect")
        XCTAssertEqual(try size(last), try size(first), "The same call costs the same late in a task.")
        XCTAssertEqual(try files(last).compactMap { $0["fileID"] as? String }, try files(first).compactMap { $0["fileID"] as? String },
                       "A result also lists files that earlier results named.")

        let status = try await call("lad_task_status")
        XCTAssertNil(try metadata(status)["files"])
        let all = try files(try await call("lad_task_status", ["includeFiles": true]))
        XCTAssertEqual(all.count, 103)
        let inspected = try files(first).compactMap { $0["fileID"] as? String }
        XCTAssertEqual(all.compactMap { $0["fileID"] as? String }, ([[programID], inspected] + named.dropFirst()).flatMap { $0 }, "Oldest first")
        for file in all {
            let id = try XCTUnwrap(file["fileID"] as? String), url = try XCTUnwrap(file["downloadURL"] as? String)
            XCTAssertEqual(url, uploadURL + "/" + id)
            var download = URLRequest(url: try XCTUnwrap(URL(string: url)))
            download.setValue("Bearer \(issued.token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await http.data(for: download)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            if file["name"] as? String == "program.py" { XCTAssertEqual(String(decoding: data, as: UTF8.self), candidate().model.script) }
        }
    }

    @MainActor
    func testACallMayTakeLongAndLeavingItEndsOnlyThatCall() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for builds over the external endpoint.")
        }
        let fixture = try makeFixture()
        let state = try fixture.addProject(python: try await CADRuntimeManager.resolvePython(EngineService.defaultPython))
        let issued = try fixture.server.access.create(name: "Long calls", capabilities: [.build, .commit])
        fixture.server.progressInterval = .milliseconds(100)
        try await fixture.start()
        let task = try await begin(fixture.server, state: state, client: issued.client)
        let taskID = try XCTUnwrap(task["taskID"] as? String)
        func build(taking seconds: Double) async throws -> [String: Any] {
            let source = "import time\ntime.sleep(\(seconds))\nresult = cq.Solid.makeBox(2, 3, 4)\n"
            let program = try await uploadProgram(source, task: task, token: issued.token)
            return ["taskID": taskID, "programID": program, "title": "Box", "summary": "A box."]
        }
        let agent = try ImpatientAgent(endpoint: XCTUnwrap(fixture.server.endpoint), token: issued.token)
        let quick = try await build(taking: 0), long = try await build(taking: 3), endless = try await build(taking: 600)

        let started = SuspendingClock.now
        let answered = try metadata(try await agent.call("lad_build", long, patience: .seconds(1)))
        XCTAssertNotNil(answered["artifactID"])
        XCTAssertGreaterThan(started.duration(to: .now), .seconds(3))
        XCTAssertGreaterThan(agent.progress, 10)
        fixture.server.expireTasks(at: started + .seconds(30 * 60 + 2))
        XCTAssertEqual(state.taskAudits.first?.status, "running", "A task is unused from the end of its last call.")

        let plain = try metadata(try await httpTool(URLSession(configuration: .ephemeral), endpoint: XCTUnwrap(fixture.server.endpoint), token: issued.token, name: "lad_build",
                                                    arguments: try await build(taking: 1)))
        XCTAssertNotNil(plain["artifactID"])

        let left = Task { try await agent.call("lad_build", endless, patience: .seconds(60)) }
        try await waitUntil { try state.taskAudits.first?.events.last?.status == "running" && !self.programProcesses().isEmpty }
        try await Task.sleep(for: .milliseconds(500))
        let working = try programProcesses()
        fixture.server.expireTasks(at: .now + .seconds(24 * 60 * 60))
        XCTAssertEqual(state.taskAudits.first?.status, "running", "A task in use never expires.")
        left.cancel()
        try await waitUntil { try !working.isSubset(of: self.programProcesses()) }
        try await waitUntil { state.taskAudits.first?.events.last?.status == "canceled" }

        let status = try metadata(try await agent.call("lad_task_status", ["taskID": taskID], patience: .seconds(1)))
        XCTAssertEqual(status["status"] as? String, "running")
        XCTAssertEqual(status["busy"] as? Bool, false)
        let built = try metadata(try await agent.call("lad_build", quick, patience: .seconds(1)))
        let committed = try metadata(try await agent.call("lad_commit", ["taskID": taskID, "artifactID": try XCTUnwrap(built["artifactID"]),
            "expectedStateToken": try XCTUnwrap(task["expectedStateToken"]), "idempotencyKey": "after"], patience: .seconds(1)))
        XCTAssertEqual(committed["committed"] as? Bool, true)
        XCTAssertEqual(state.revisions.count, 1)

        // The agent is gone for good.
        let abandoned = try await begin(fixture.server, state: state, client: issued.client)
        fixture.server.expireTasks(at: .now + .seconds(29 * 60))
        XCTAssertEqual(state.taskAudits.last?.status, "running")
        fixture.server.expireTasks(at: .now + .seconds(31 * 60))
        XCTAssertEqual(state.taskAudits.last?.id.uuidString, abandoned["taskID"] as? String)
        XCTAssertEqual(state.taskAudits.last?.status, "interrupted")
    }

    /// A worker that is stopped stands for one that loads or calculates, for
    /// as long as it takes to see that nobody waits for it.
    @MainActor
    func testEndingATaskOrClosingItsDesignStopsWhatItsCallWaitsFor() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for builds over the external endpoint.")
        }
        let fixture = try makeFixture()
        let python = try await CADRuntimeManager.resolvePython(EngineService.defaultPython)
        let issued = try fixture.server.access.create(name: "Leaving", capabilities: [.build])
        try await fixture.start()
        for (tool, worker) in [("lad_build", "--await-build"), ("lad_runtime", "--serve")] {
            for closing in [false, true] {
                let what = "\(tool), \(closing ? "design closed" : "task ended")"
                let state = try fixture.addProject(python: python)
                let task = try await begin(fixture.server, state: state, client: issued.client)
                let taskID = try XCTUnwrap(task["taskID"] as? String)
                var arguments = ["taskID": taskID]
                if tool == "lad_build" {
                    // A worker for the next build starts loading as this one ends.
                    arguments["programID"] = try await uploadProgram("result = cq.Solid.makeBox(1, 1, 1)\n", task: task, token: issued.token)
                    arguments.merge(["title": "Box", "summary": "A box."]) { $1 }
                    _ = try await fixture.server.call(name: tool, arguments: arguments, client: issued.client)
                }
                let earlier = tool == "lad_build" ? [] : try programProcesses(worker)
                var stopped = Set<String>()
                func stopWorker() async throws {
                    try await waitUntil { stopped = try self.programProcesses(worker).subtracting(earlier); return !stopped.isEmpty }
                    for process in stopped { Darwin.kill(try XCTUnwrap(pid_t(process)), SIGSTOP) }
                }
                if tool == "lad_build" {
                    try await stopWorker()
                    arguments["programID"] = try await uploadProgram("result = cq.Solid.makeBox(2, 3, 4)\n", task: task, token: issued.token)
                }
                let left = expectation(description: "The call ends, \(what)")
                let call = Task {
                    defer { left.fulfill() }
                    return try await fixture.server.call(name: tool, arguments: arguments, client: issued.client)
                }
                if tool == "lad_runtime" { try await stopWorker() }
                try await waitUntil { state.taskAudits.first?.events.last { $0.title == tool }?.status == "running" }
                if closing { await state.prepareToQuit() }
                else { _ = try await fixture.server.call(name: "lad_task_end", arguments: ["taskID": taskID], client: issued.client) }
                await fulfillment(of: [left], timeout: 15)
                try await waitUntil { try self.programProcesses(worker).isDisjoint(with: stopped) }
                for process in stopped where try programProcesses(worker).contains(process) { Darwin.kill(try XCTUnwrap(pid_t(process)), SIGKILL) }
                if case .failure(let error) = await call.result { XCTAssertTrue(error is CancellationError, "\(what): \(error)") }
                else { XCTFail("The call of an ended task has a result, \(what).") }
            }
        }
    }

    /// A commit waits while LAD prepares the preview of a design just opened.
    @MainActor
    func testACommitWaitsForThePreviewUnlessItsClientLeaves() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for builds over the external endpoint.")
        }
        let fixture = try makeFixture()
        let state = try fixture.addProject(python: try await CADRuntimeManager.resolvePython(EngineService.defaultPython))
        let opened = ProjectRevision(model: ModelSpec(title: "Slow box", summary: "A box.", units: "mm",
                                                      script: "import time\ntime.sleep(600)\nresult = cq.Solid.makeBox(1, 1, 1)\n"))
        state.revisions = [opened]; state.selectedRevisionID = opened.id
        XCTAssertTrue(state.loadStoredRevision())
        let issued = try fixture.server.access.create(name: "Committer", capabilities: [.build, .commit])
        try await fixture.start()
        let task = try await begin(fixture.server, state: state, client: issued.client)
        let taskID = try XCTUnwrap(task["taskID"] as? String)
        let program = try await uploadProgram("result = cq.Solid.makeBox(2, 3, 4)\n", task: task, token: issued.token)
        let built = try metadata(try await fixture.server.call(name: "lad_build", arguments: ["taskID": taskID, "programID": program, "title": "Box", "summary": "A box."],
                                                               client: issued.client))
        /// Returns once only the preview is left to wait for.
        func commit(_ key: String) async throws -> Task<[String: Any], Error> {
            let arguments = ["taskID": taskID, "artifactID": try XCTUnwrap(built["artifactID"]), "idempotencyKey": key,
                             "expectedStateToken": try XCTUnwrap(task["expectedStateToken"])]
            let commit = Task { try await fixture.server.call(name: "lad_commit", arguments: arguments, client: issued.client) }
            var status: [String: Any]
            repeat {
                try await Task.sleep(for: .milliseconds(100))
                status = try metadata(try await fixture.server.call(name: "lad_task_status", arguments: ["taskID": taskID], client: issued.client))
            } while status["busy"] as? Bool == true
            return commit
        }
        let left = try await commit("left")
        left.cancel()
        let waiting = try await commit("waiting")
        XCTAssertTrue(state.isWorking)
        XCTAssertEqual(state.revisions.map(\.id), [opened.id])
        state.cancel()
        let committed = try metadata(try await waiting.value)
        XCTAssertEqual(state.revisions.map(\.id.uuidString), [opened.id.uuidString, committed["revisionID"] as? String])
        do { _ = try await left.value; XCTFail("Nobody waits for this commit.") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
    }

    @MainActor
    func testAPermissionRequestWaitsForTheUserAndIsWithdrawnWhenItsCallEnds() async throws {
        TestScreen.hold()
        _ = NSApplication.shared
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required for native permission dialogs.") }
        let fixture = try makeFixture()
        let state = try fixture.addProject(), windowID = UUID()
        fixture.coordinator.register(ProjectWindowSession(state: state), id: windowID, sourceURL: nil)
        let window = NSWindow(contentRect: NSRect(x: 160, y: 160, width: 520, height: 300), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let anchor = ProjectWindowAnchor()
        window.contentView = anchor
        anchor.configure(id: windowID, state: state, coordinator: fixture.coordinator)
        window.orderFront(nil)
        defer { anchor.disconnect(); window.close() }
        let issued = try fixture.server.access.create(name: "Asking", capabilities: [.build])
        fixture.server.progressInterval = .milliseconds(100)
        try await fixture.start()
        var arguments: [[String: Any]] = []
        for _ in 0..<2 {
            let task = try await begin(fixture.server, state: state, client: issued.client)
            arguments.append(["taskID": try XCTUnwrap(task["taskID"]), "operation": "Use a helper", "reason": "Analyze this design"])
        }
        let agent = try ImpatientAgent(endpoint: XCTUnwrap(fixture.server.endpoint), token: issued.token)

        let left = arguments.map { arguments in Task { try await agent.call("lad_request_permission", arguments, patience: .seconds(60)) } }
        try await waitUntil { window.attachedSheet != nil && state.taskAudits.allSatisfy { $0.events.last?.status == "running" } }
        let working = try await begin(fixture.server, state: state, client: issued.client)
        _ = try await agent.call("lad_versions", ["taskID": try XCTUnwrap(working["taskID"])], patience: .seconds(1))
        left.forEach { $0.cancel() }
        try await waitUntil { window.attachedSheet == nil }
        XCTAssertEqual(state.taskAudits.map(\.status), ["running", "running", "running"])

        let asked = Task { try await agent.call("lad_request_permission", arguments[0], patience: .seconds(1)) }
        try await waitUntil { window.attachedSheet != nil }
        try await Task.sleep(for: .seconds(2))
        func buttons(in view: NSView) -> [NSButton] { [view as? NSButton].compactMap { $0 } + view.subviews.flatMap(buttons) }
        try XCTUnwrap(buttons(in: try XCTUnwrap(window.attachedSheet?.contentView)).first { $0.title == "Allow" }).performClick(nil)
        let decision = try metadata(try await asked.value)
        XCTAssertEqual(decision["allowed"] as? Bool, true)
    }

    @MainActor
    func testTwoSessionsOfOneClientUseTheSameRequestNumbers() async throws {
        TestScreen.hold()
        _ = NSApplication.shared
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required for native permission dialogs.") }
        let fixture = try makeFixture()
        let state = try fixture.addProject(), windowID = UUID()
        fixture.coordinator.register(ProjectWindowSession(state: state), id: windowID, sourceURL: nil)
        let window = NSWindow(contentRect: NSRect(x: 160, y: 160, width: 520, height: 300), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let anchor = ProjectWindowAnchor()
        window.contentView = anchor
        anchor.configure(id: windowID, state: state, coordinator: fixture.coordinator)
        window.orderFront(nil)
        defer { anchor.disconnect(); window.close() }
        let issued = try fixture.server.access.create(name: "Asking", capabilities: [.build])
        try await fixture.start()
        let endpoint = try XCTUnwrap(URL(string: try XCTUnwrap(fixture.server.endpoint)))

        @Sendable func send(_ message: [String: Any], session: String?) async throws -> (body: Data, response: HTTPURLResponse) {
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"; request.timeoutInterval = 60
            for (name, value) in ["Content-Type": "application/json", "Accept": "application/json, text/event-stream", "Authorization": "Bearer \(issued.token)",
                                  "MCP-Protocol-Version": "2025-11-25", "Mcp-Session-Id": session] {
                request.setValue(value, forHTTPHeaderField: name)
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: message.merging(["jsonrpc": "2.0"]) { $1 })
            let (body, response) = try await URLSession.shared.data(for: request)
            return (body, try XCTUnwrap(response as? HTTPURLResponse))
        }
        var sessions: [String] = [], calls: [Task<(body: Data, response: HTTPURLResponse), Error>] = []
        for _ in 0..<2 {
            let begun = try await send(["id": 0, "method": "initialize", "params": ["protocolVersion": "2025-11-25"]], session: nil)
            XCTAssertEqual(begun.response.statusCode, 200)
            sessions.append(begun.response.value(forHTTPHeaderField: "Mcp-Session-Id") ?? "")
        }
        for session in sessions {
            let begun = try await begin(fixture.server, state: state, client: issued.client)
            let task = try XCTUnwrap(begun["taskID"] as? String)
            calls.append(Task {
                try await send(["id": 1, "method": "tools/call", "params": ["name": "lad_request_permission", "arguments": [
                    "taskID": task, "operation": "Use a helper", "reason": "Analyze this design"]]], session: session)
            })
            // The first is asked now, and the second once that is withdrawn.
            try await waitUntil { window.attachedSheet != nil && state.taskAudits.allSatisfy { $0.events.last?.status == "running" } }
        }
        let asked = window.attachedSheet

        let notice = try await send(["method": "notifications/cancelled", "params": ["requestId": 1]], session: sessions[0])
        XCTAssertEqual(notice.response.statusCode, 202)
        let ended = try await calls[0].value
        XCTAssertEqual(ended.response.statusCode, 204)
        try await waitUntil { window.attachedSheet != nil && window.attachedSheet !== asked }
        func buttons(in view: NSView) -> [NSButton] { [view as? NSButton].compactMap { $0 } + view.subviews.flatMap(buttons) }
        try XCTUnwrap(buttons(in: try XCTUnwrap(window.attachedSheet?.contentView)).first { $0.title == "Allow" }).performClick(nil)
        let answer = try await calls[1].value
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: answer.body) as? [String: Any])
        XCTAssertEqual(reply["id"] as? Int, 1)
        let decision = try metadata(try XCTUnwrap(reply["result"] as? [String: Any], "\(reply)"))
        XCTAssertEqual(decision["allowed"] as? Bool, true)
    }

    @MainActor
    func testPermissionRequestsFollowTheChoiceOfTheirDesign() async throws {
        let fixture = try makeFixture()
        _ = NSApplication.shared
        let states = try [fixture.addProject(), fixture.addProject()]
        for state in states {
            // The design's window, outside of every screen: nothing is asked.
            let id = UUID(), anchor = ProjectWindowAnchor()
            fixture.coordinator.register(ProjectWindowSession(state: state), id: id, sourceURL: nil)
            let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 520, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = anchor
            anchor.configure(id: id, state: state, coordinator: fixture.coordinator)
            window.orderFrontRegardless()
            addTeardownBlock { @MainActor in anchor.disconnect(); window.close() }
        }
        let issued = try fixture.server.access.create(name: "Asking", capabilities: [.build])
        try await fixture.start()
        let agent = try ImpatientAgent(endpoint: XCTUnwrap(fixture.server.endpoint), token: issued.token)
        var tasks: [Any] = []
        for state in states {
            let task = try await begin(fixture.server, state: state, client: issued.client)
            tasks.append(try XCTUnwrap(task["taskID"]))
        }
        for choices in [[AgentPermissionPolicy.alwaysAllow, .alwaysDeny], [.alwaysDeny, .alwaysAllow]] {
            for (state, choice) in zip(states, choices) { state.permissions.choose(choice, for: state.permissionDesign) }
            for (task, choice) in zip(tasks, choices) {
                let decision = try metadata(try await agent.call("lad_request_permission", ["taskID": task, "operation": "Use a helper", "reason": "Analyze this design"], patience: .seconds(20)))
                XCTAssertEqual(decision["allowed"] as? Bool, choice == .alwaysAllow)
                XCTAssertEqual(decision["rememberedPolicy"] as? String, choice.rawValue)
            }
        }
    }

    /// The processes that run a design's program, or wait to run the next one.
    private func programProcesses(_ mode: String = "--(await-build|request)") throws -> Set<String> {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-P", String(ProcessInfo.processInfo.processIdentifier), "-f", "worker.py \(mode)"]
        process.standardOutput = output
        try process.run()
        let list = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Set(String(decoding: list, as: UTF8.self).split(separator: "\n").map(String.init))
    }

    @MainActor
    private func waitUntil(line: UInt = #line, _ condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while try !condition() {
            guard ContinuousClock.now < deadline else { XCTFail("Timed out.", line: line); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @MainActor
    func testAToolCallWithANumberOutOfRangeIsRefused() async throws {
        let fixture = try makeFixture()
        let state = try fixture.addProject()
        let client = try fixture.server.access.create(name: "Agent", capabilities: [.read, .build]).client
        let begun = try await begin(fixture.server, state: state, client: client)
        let task = try XCTUnwrap(begun["taskID"] as? String)
        for (name, arguments, place) in [
            ("lad_render", #""jointPositions":{"hinge":-1e999}"#, "jointPositions.hinge"),
            ("lad_mesh_compare", #""contextID":"c","targetID":"t","scope":{"box":[0,-1e999]}"#, "scope.box[1]")
        ] {
            let body = #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"\#(name)","arguments":{"taskID":"\#(task)",\#(arguments)}}}"#
            let response = await fixture.server.handleMCP(LoopbackHTTPRequest(method: "POST", target: "/mcp", headers: [
                "content-type": "application/json", "accept": "*/*", "mcp-protocol-version": "2025-11-25"], body: Data(body.utf8)), client: client)
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
            XCTAssertEqual(reply["id"] as? Int, 7)
            let error = try XCTUnwrap(reply["error"] as? [String: Any], String(describing: reply))
            XCTAssertEqual(error["code"] as? Int, -32602)
            XCTAssertEqual(error["message"] as? String, "The number at \(place) in the tool arguments is out of range.")
        }
    }

    @MainActor
    private func uploadProgram(_ source: String, task: [String: Any], token: String) async throws -> String {
        var upload = URLRequest(url: try XCTUnwrap(URL(string: "\(try XCTUnwrap(task["uploadURL"] as? String))?name=program.py")))
        upload.httpMethod = "POST"; upload.httpBody = Data(source.utf8); upload.timeoutInterval = 10
        upload.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        upload.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (uploaded, _) = try await URLSession(configuration: .ephemeral).data(for: upload)
        return try XCTUnwrap((JSONSerialization.jsonObject(with: uploaded) as? [String: Any])?["fileID"] as? String)
    }

    /// Behaves as Claude Code 2.1.354 was seen to do: it leaves a call without
    /// a word when the head of the response, or progress reported for its own
    /// token, doesn't come in time (60 and 300 seconds there).
    @MainActor
    private final class ImpatientAgent {
        private let session = URLSession(configuration: .ephemeral)
        private let endpoint: URL, token: String
        private var lastID = 0
        private(set) var progress = 0

        init(endpoint: String, token: String) throws {
            self.endpoint = try XCTUnwrap(URL(string: endpoint)); self.token = token
        }
        deinit { session.invalidateAndCancel() }

        func call(_ name: String, _ arguments: [String: Any], patience: Duration) async throws -> [String: Any] {
            lastID += 1; progress = 0
            let id = lastID
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"; request.timeoutInterval = 120
            for (name, value) in ["Content-Type": "application/json", "Accept": "application/json, text/event-stream", "Authorization": "Bearer \(token)",
                                  "MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "tools/call", "Mcp-Name": name] {
                request.setValue(value, forHTTPHeaderField: name)
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "method": "tools/call", "params": [
                "name": name, "arguments": arguments, "_meta": ["progressToken": id, "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                                                                "io.modelcontextprotocol/clientCapabilities": [:]] as [String: Any]]])
            var heard = ContinuousClock.now
            let work = Task { [session, request] in
                let (bytes, response) = try await session.bytes(for: request)
                heard = .now
                let isStream = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") == "text/event-stream"
                for try await line in bytes.lines where !isStream || line.hasPrefix("data: ") {
                    let message = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.dropFirst(isStream ? 6 : 0).utf8)) as? [String: Any])
                    if message["id"] as? Int == id {
                        let result = try XCTUnwrap(message["result"] as? [String: Any], line)
                        guard result["isError"] as? Bool != true else { throw LADError.message(line) }
                        return result
                    }
                    guard message["method"] as? String == "notifications/progress",
                          (message["params"] as? [String: Any])?["progressToken"] as? Int == id else { continue }
                    heard = .now; self.progress += 1
                }
                throw LADError.message("The response ended without an answer.")
            }
            let watch = Task {
                while ContinuousClock.now - heard < patience { try await Task.sleep(for: .milliseconds(20)) }
                work.cancel()
            }
            defer { watch.cancel() }
            return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        }
    }

    @MainActor
    /// Accepts anything but doesn't ask for event streams, so even a long call is answered with plain JSON.
    private func httpTool(_ client: URLSession, endpoint: String, token: String, name: String, arguments: [String: Any]) async throws -> [String: Any] {
        var request = URLRequest(url: try XCTUnwrap(URL(string: endpoint)))
        request.httpMethod = "POST"; request.timeoutInterval = 120
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("2025-11-25", forHTTPHeaderField: "MCP-Protocol-Version")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": UUID().uuidString, "method": "tools/call", "params": ["name": name, "arguments": arguments]])
        let (data, response) = try await client.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, String(decoding: data, as: UTF8.self))
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let result = try XCTUnwrap(envelope["result"] as? [String: Any], String(decoding: data, as: UTF8.self))
        guard result["isError"] as? Bool != true else {
            throw LADError.message("\(name): \(String(decoding: data, as: UTF8.self))")
        }
        return result
    }

    @MainActor
    private func begin(_ server: ExternalAgentServer, state: AppState, client: ExternalAgentClient) async throws -> [String: Any] {
        try metadata(try await server.call(name: "lad_task_begin", arguments: ["projectID": state.projectDocumentID.uuidString, "request": "Inspect this design"], client: client))
    }

    @MainActor
    private func list(_ server: ExternalAgentServer, _ client: ExternalAgentClient) async throws -> [[String: Any]] {
        let listed = try metadata(try await server.call(name: "lad_projects", arguments: [:], client: client))
        return try XCTUnwrap(listed["projects"] as? [[String: Any]])
    }

    @MainActor
    private func assertConflict(_ message: String, line: UInt = #line, _ operation: @MainActor () async throws -> Void) async {
        do { try await operation(); XCTFail("The request must be refused.", line: line) }
        catch ProjectAgentError.conflict(let explanation) { XCTAssertEqual(explanation, message, line: line) }
        catch { XCTFail("\(error)", line: line) }
    }

    private func metadata(_ result: [String: Any]) throws -> [String: Any] {
        let contents = try XCTUnwrap(result["content"] as? [[String: Any]])
        let text = try XCTUnwrap(contents.first?["text"] as? String)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    /// macOS makes no panel at times, such as while the display sleeps.
    @MainActor
    func testOpeningADesignFailsWhenMacOSMakesNoOpenPanel() async throws {
        let fixture = try makeFixture()
        let client = try fixture.server.access.create(name: "Manager", capabilities: [.manageProjects]).client
        let method = try XCTUnwrap(class_getInstanceMethod(NSOpenPanel.self, NSSelectorFromString("initWithContentRect:styleMask:backing:defer:")))
        let noPanel: @convention(block) (AnyObject, NSRect, UInt, UInt, Bool) -> AnyObject? = { _, _, _, _, _ in nil }
        let original = method_setImplementation(method, imp_implementationWithBlock(noPanel))
        defer { method_setImplementation(method, original) }
        final class Outcome { var error: Error?; var returned = false }
        let outcome = Outcome(), finished = expectation(description: "The request returns.")
        Task { @MainActor in
            do { _ = try await fixture.server.call(name: "lad_project_open", arguments: [:], client: client) } catch { outcome.error = error }
            outcome.returned = true
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertTrue(outcome.returned, "The request must not wait for a panel macOS never made.")
        XCTAssertEqual(outcome.error?.localizedDescription, "macOS could not show the Open panel.")
    }

    @MainActor
    func testSettingsListEachOpenCopyOnItsOwnAndTellItWhereNamesAreTheSame() async throws {
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required to show Settings.") }
        let fixture = try makeFixture()
        try await fixture.start()
        let files = try fixture.saveWithCopy()
        let long = String(repeating: "Bracket for the long shelf in the workshop ", count: 4) + "end"
        var urls = [files.original, files.copy]
        for (folder, name) in [("Elsewhere", "Bracket"), ("\(long) A", long), ("\(long) B", long)] {
            let folder = fixture.directory.appendingPathComponent(folder, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            urls.append(folder.appendingPathComponent("\(name).lad"))
            try FileManager.default.copyItem(at: files.original, to: urls.last!)
        }
        for url in urls { _ = try fixture.open(url) }

        // As in Settings, with labels in a color nothing else has.
        _ = NSApplication.shared
        let host = NSHostingView(rootView: Form { ExternalAgentSettingsView(server: fixture.server) }
            .formStyle(.grouped).foregroundStyle(Color(.sRGB, red: 1, green: 0, blue: 1)).frame(width: 650, height: 620))
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 650, height: 620), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        func views<V: NSView>(_ type: V.Type, in view: NSView) -> [V] { (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) } }
        func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: host) }
        func switches() -> [NSSwitch] { views(NSSwitch.self, in: host).sorted { frame($0).minY < frame($1).minY } }
        func waitForSwitches(_ count: Int) async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(2)
            while switches().count != count, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            try await Task.sleep(for: .milliseconds(100))
            return switches().count == count
        }
        let shown = try await waitForSwitches(1)
        XCTAssertTrue(shown)
        let scroll = try XCTUnwrap(views(NSScrollView.self, in: host).first), document = try XCTUnwrap(scroll.documentView)
        // Add client is the last row.
        for y in stride(from: document.frame.height - 24, to: document.frame.height - 60, by: -6) where switches().count == 1 {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: host.convert(NSPoint(x: 34, y: y), to: nil), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        let opened = try await waitForSwitches(7)
        XCTAssertTrue(opened, "The form to add a client is open.")
        switches().last?.performClick(nil)
        let listed = try await waitForSwitches(12)
        XCTAssertTrue(listed, "Each open copy can be chosen once \u{201c}All designs\u{201d} is off.")
        document.scroll(NSPoint(x: 0, y: document.frame.height))
        try await Task.sleep(for: .milliseconds(300))

        let rows = Array(switches().suffix(5))
        let name = ("Bracket copy" as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width
        // At 1x and at 2x, whichever the display is, and in both appearances.
        for (scale, appearance) in [(1, .aqua), (1, .darkAqua), (2, .aqua), (2, .darkAqua)] as [(CGFloat, NSAppearance.Name)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(200))
            let sizes = try labelSizes(of: rows, in: host, scale: scale)
            let what = "\(Int(scale))x \(appearance.rawValue): \(sizes)"
            XCTAssertEqual(sizes.filter { $0.width > name * 0.7 && $0.width < name * 1.4 }.count, 1, "A name of its own stands alone, \(what)")
            XCTAssertEqual(sizes.filter { $0.width > name * 2.5 }.count, 4, "The folder tells the others apart, \(what)")
            XCTAssertEqual(sizes.filter { $0.height > 75 }.count, 2, "Long names and folders show in full, \(what)")
        }

        XCTAssertTrue(rows.allSatisfy { $0.state == .off })
        for (index, row) in rows.enumerated() {
            row.performClick(nil)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(switches().suffix(5).map { $0.state == .on }, rows.indices.map { $0 <= index }, "Choosing a copy chooses it alone.")
        }
    }

    @MainActor
    func testOnlyAnotherPortRestartsTheServer() async throws {
        let fixture = try makeFixture()
        let state = try fixture.addProject()
        let client = try fixture.server.access.create(name: "Working", capabilities: [.build]).client
        try await fixture.start()
        let begun = try await begin(fixture.server, state: state, client: client)
        let task = ["taskID": try XCTUnwrap(begun["taskID"])]
        let endpoint = fixture.server.endpoint
        let window = try showSettings(fixture.server)
        func enterPort(_ port: Int?) throws {
            let field = try XCTUnwrap(views(NSTextField.self, in: window).first { $0.isEditable && Int($0.stringValue) != nil })
            XCTAssertTrue(window.makeFirstResponder(field))
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            if let port { editor.selectAll(nil); editor.insertText(String(port), replacementRange: editor.selectedRange()) }
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        }
        try await waitUntil { views(NSTextField.self, in: window).contains { Int($0.stringValue) == fixture.server.preferredPort } }

        try enterPort(nil)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(fixture.server.isRunning)
        XCTAssertEqual(fixture.server.endpoint, endpoint)
        _ = try await fixture.server.call(name: "lad_task_status", arguments: task, client: client)

        // A port in use: the server is off, and Return tries again.
        let other = LoopbackHTTPServer { _ in LoopbackHTTPResponse(status: 204) }
        let taken = Int(try await other.start())
        try enterPort(taken)
        try await waitUntil { fixture.server.error != nil }
        XCTAssertFalse(fixture.server.isRunning)
        do { _ = try await fixture.server.call(name: "lad_task_status", arguments: task, client: client); XCTFail("Another port ends the work of every agent.") } catch {}
        other.stop()
        try enterPort(nil)
        try await waitUntil { fixture.server.isRunning }
        XCTAssertEqual(fixture.server.endpoint, "http://127.0.0.1:\(taken)/mcp")
        XCTAssertNil(fixture.server.error)
    }

    @MainActor
    func testTheServerRunsAfterItIsTurnedOffAndOnQuickly() async throws {
        let fixture = try makeFixture()
        try await fixture.start()
        for round in 0..<30 {
            for on in round % 2 == 0 ? [false, true] : [false, true, false, true] { fixture.server.enabled = on }
            try await waitUntil { fixture.server.isRunning || fixture.server.error != nil }
            XCTAssertTrue(fixture.server.isRunning, "Round \(round): \(fixture.server.error ?? "")")
            guard fixture.server.isRunning else { return }
        }
    }

    @MainActor
    func testSettingsTellWhyTheServerStoppedByItself() async throws {
        let fixture = try makeFixture()
        let state = try fixture.addProject()
        let client = try fixture.server.access.create(name: "Working", capabilities: [.build]).client
        try await fixture.start()
        _ = try await begin(fixture.server, state: state, client: client)
        let window = try showSettings(fixture.server)
        try await Task.sleep(for: .milliseconds(300))
        func red(_ name: String) throws -> Int {
            try [NSAppearance.Name.aqua, .darkAqua].map { appearance in
                window.appearance = NSAppearance(named: appearance)
                window.displayIfNeeded()
                return try drawn(XCTUnwrap(window.contentView), scale: 1, name: "\(name)-\(appearance.rawValue)").count { red, green, blue in
                    red - green > 90 && red - blue > 90
                }
            }.min() ?? 0
        }
        let running = try red("running")
        // Nothing known makes the system end it, so its report is made up.
        for failure in [NWListener.State.failed(.posix(.ENETDOWN)), .cancelled] {
            let endpoint = try XCTUnwrap(fixture.server.endpoint)
            try XCTUnwrap(fixture.server.server?.listener?.stateUpdateHandler)(failure)
            try await waitUntil { !fixture.server.isRunning }
            XCTAssertNil(fixture.server.endpoint)
            XCTAssertTrue(fixture.server.enabled)
            let error = try XCTUnwrap(fixture.server.error)
            XCTAssertTrue(error.hasPrefix("The local MCP server stopped: ") && error.contains(failure == .cancelled ? "canceled" : "Network is down"), error)
            XCTAssertThrowsError(try fixture.server.configuration(token: "client-token"))
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertGreaterThan(try red("stopped"), running + 100, "The reason shows in Settings.")

            fixture.server.enabled = false
            fixture.server.enabled = true
            try await waitUntil { fixture.server.isRunning }
            XCTAssertEqual(fixture.server.endpoint, endpoint)
            XCTAssertNil(fixture.server.error)
        }
        XCTAssertEqual(state.taskAudits.map(\.status), ["canceled"])
    }

    @MainActor
    func testSettingsCountTheDesignsOfAClient() async throws {
        let fixture = try makeFixture()
        for count in [2, 1] {
            try fixture.server.access.create(name: "Client \(count)", capabilities: [.build], projectIDs: Set((0..<count).map { _ in UUID() }))
        }
        try await fixture.start()
        let window = try showSettings(fixture.server), host = try XCTUnwrap(window.contentView)
        try await Task.sleep(for: .milliseconds(300))
        let expected = ["2 authorized designs", "1 authorized design"].map {
            ($0 as NSString).size(withAttributes: [.font: NSFont.preferredFont(forTextStyle: .caption1)]).width
        }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            window.displayIfNeeded()
            let drawing = try drawn(host, scale: 2, name: "counts-\(appearance.rawValue)")
            // The lines of text at the left, from the top. A line between rows is longer.
            var lines: [(left: Int, right: Int)] = [], inLine = false
            for y in 0..<drawing.bitmap.pixelsHigh {
                let found = (40..<1240).filter { x in let color = drawing.color(x, y); return color.red - color.green > 25 && color.blue - color.green > 25 }
                let text = found.filter { $0 < 800 }
                if let left = text.first, let right = text.last, found.count < 1000 {
                    if inLine, let line = lines.last { lines[lines.count - 1] = (min(line.left, left), max(line.right, right)) } else { lines.append((left, right)) }
                    inLine = true
                } else { inLine = false }
            }
            // Each client has three lines, and "Add client" follows the last.
            guard lines.count > 7 else { XCTFail("\(lines)"); continue }
            for (line, expected) in zip([lines[lines.count - 5], lines[lines.count - 2]], expected) {
                XCTAssertEqual(CGFloat(line.right - line.left) / 2, expected, accuracy: 2.5, "\(lines) in \(appearance.rawValue)")
            }
        }
    }

    /// As in Settings, with labels in a color nothing else has.
    @MainActor
    private func showSettings(_ server: ExternalAgentServer) throws -> NSWindow {
        TestScreen.hold()
        _ = NSApplication.shared
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required to show Settings.") }
        let window = KeyWindow(contentRect: NSRect(x: 40, y: 40, width: 650, height: 620), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Form { ExternalAgentSettingsView(server: server) }
            .formStyle(.grouped).foregroundStyle(Color(.sRGB, red: 1, green: 0, blue: 1)).frame(width: 650, height: 620))
        window.orderFront(nil)
        addTeardownBlock { @MainActor in window.orderOut(nil); window.contentView = nil; window.close() }
        return window
    }

    @MainActor
    private func views<V: NSView>(_ type: V.Type, in window: NSWindow) -> [V] {
        func found(in view: NSView) -> [V] { (view as? V).map { [$0] } ?? view.subviews.flatMap { found(in: $0) } }
        return window.contentView.map { found(in: $0) } ?? []
    }

    /// The colors a view draws, each from 0 to 255.
    private struct Drawing {
        let bitmap: NSBitmapImageRep
        func color(_ x: Int, _ y: Int) -> (red: Int, green: Int, blue: Int) {
            let first = bitmap.bitmapFormat.contains(.alphaFirst) ? 1 : 0
            let pixel = bitmap.bitmapData! + y * bitmap.bytesPerRow + x * bitmap.bitsPerPixel / 8 + first
            return (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
        }
        func count(_ matches: (Int, Int, Int) -> Bool) -> Int {
            (0..<bitmap.pixelsHigh).reduce(0) { count, y in
                count + (0..<bitmap.pixelsWide).count { x in let color = color(x, y); return matches(color.red, color.green, color.blue) }
            }
        }
    }

    /// With `LAD_RENDER_DIR` set, the image is written to that folder.
    @MainActor
    private func drawn(_ host: NSView, scale: CGFloat, name: String) throws -> Drawing {
        let space = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)).colorSpace
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width * scale), pixelsHigh: Int(host.bounds.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)?.retagging(with: space))
        bitmap.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        if let folder = ProcessInfo.processInfo.environment["LAD_RENDER_DIR"] {
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("settings-\(name).png"))
        }
        XCTAssertNotNil(bitmap.bitmapData)
        return Drawing(bitmap: bitmap)
    }

    /// How far the magenta labels beside these switches reach, over all their lines.
    @MainActor
    private func labelSizes(of rows: [NSSwitch], in host: NSView, scale: CGFloat) throws -> [NSSize] {
        let drawing = try drawn(host, scale: scale, name: "\(Int(scale))x-\(host.effectiveAppearance.name.rawValue)"), bitmap = drawing.bitmap
        func isLabel(_ x: Int, _ y: Int) -> Bool {
            let color = drawing.color(x, y)
            return color.red - color.green > 90 && color.blue - color.green > 90
        }
        let frames = rows.map { $0.convert($0.bounds, to: host) }
        return frames.indices.map { index in
            // Every line of a label begins at the left, where no button is.
            let top = Int((frames[index].minY - 2) * scale), left = Int(30 * scale)
            let end = index + 1 < frames.count ? Int((frames[index + 1].minY - 2) * scale) : bitmap.pixelsHigh
            let bottom = (top..<end).last { y in (left..<Int(190 * scale)).contains { isLabel($0, y) } } ?? top
            let right = (left..<Int((frames[index].minX - 4) * scale)).last { x in (top...bottom).contains { isLabel(x, $0) } } ?? left
            return NSSize(width: CGFloat(right - left) / scale, height: CGFloat(bottom - top) / scale)
        }
    }

    private func candidate() -> ProjectAgentCandidate {
        let model = ModelSpec(title: "External box", summary: "A box created by an external agent.", units: "mm", script: "result = cq.Solid.makeBox(2, 3, 4)\n")
        let preview = PreviewMesh(vertices: [], triangles: [], edges: [], bounds: [0, 0, 0, 2, 3, 4], volume: 24, area: 52,
            solids: 1, faces: 6, buildSeconds: 0, threads: 1, stepPath: "/temporary/box.step", parts: [PartNode(id: "body", name: "Body", solidIndices: [0])])
        return ProjectAgentCandidate(model: model, preview: preview, colorChanges: [])
    }

    @MainActor
    private func makeFixture() throws -> Fixture {
        let fixture = try Fixture()
        addTeardownBlock { await fixture.close() }
        return fixture
    }

    @MainActor
    private final class Fixture {
        let directory: URL
        let defaults = TestPreferences().defaults
        let coordinator = ProjectWindowCoordinator()
        let server: ExternalAgentServer
        var states: [AppState] = []
        private var windows: [ObjectIdentifier: UUID] = [:]

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-external-server-test-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            server = ExternalAgentServer(defaults: defaults, coordinator: coordinator)
        }

        func addProject(python: String = "/usr/bin/true", rootDirectory: URL? = nil) throws -> AppState {
            let root = rootDirectory ?? directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root), python: python, thumbnailRenderer: { _, _ in throw CancellationError() })
            state.newProject()
            coordinator.register(ProjectWindowSession(state: state), id: UUID(), sourceURL: nil)
            states.append(state)
            return state
        }

        /// A saved design and a copy of it, neither of them open.
        func saveWithCopy() throws -> (original: URL, copy: URL) {
            let original = directory.appendingPathComponent("Bracket.lad"), copy = directory.appendingPathComponent("Bracket copy.lad")
            try ProjectStore.write(LADProject(messages: [], revisions: [], projectID: UUID(), projectName: "Bracket"), to: original)
            try FileManager.default.copyItem(at: original, to: copy)
            return (original, copy)
        }

        func open(_ url: URL) throws -> AppState {
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory.appendingPathComponent("Default", isDirectory: true)),
                                 python: "/usr/bin/true", thumbnailRenderer: { _, _ in throw CancellationError() })
            state.loadProject(try ProjectAutosaveStore.readProject(from: url), from: url)
            let window = UUID()
            coordinator.register(ProjectWindowSession(state: state), id: window, sourceURL: url)
            windows[ObjectIdentifier(state)] = window
            states.append(state)
            return state
        }

        func close(_ state: AppState) {
            if let window = windows.removeValue(forKey: ObjectIdentifier(state)) { coordinator.windowClosed(window) }
        }

        func closeAndSave(_ state: AppState) async {
            close(state)
            await state.prepareToQuit()
        }

        /// Another process can take the free port before the server does; then
        /// it gets another one.
        func start() async throws {
            for attempt in 1... {
                let probe = LoopbackHTTPServer { _ in LoopbackHTTPResponse(status: 204) }
                let port = try await probe.start()
                probe.stop()
                server.preferredPort = Int(port)
                if !server.enabled { server.enabled = true }
                // The server's error stays until it runs.
                for _ in 0..<200 where !server.isRunning && (attempt > 1 || server.error == nil) {
                    try await Task.sleep(for: .milliseconds(10))
                }
                if server.isRunning { return }
                if attempt == 5 { throw LADError.message(server.error ?? "The test loopback endpoint did not become ready.") }
            }
        }

        func close() async {
            server.stop()
            for state in states { await state.prepareToQuit() }
            try? FileManager.default.removeItem(at: directory)
            ProjectPackage.clearSessionCache()
        }
    }
}
