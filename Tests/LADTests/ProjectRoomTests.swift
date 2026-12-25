import CryptoKit
import Foundation
import XCTest
@testable import LAD

/// A design accepts only what it can still save with everything the running
/// request then adds, and says what is full instead of failing to save.
final class ProjectRoomTests: XCTestCase {
    private static let saveNew = "Save New continues from the current version in a new design."

    // MARK: Accepting

    /// A question adds no version. The agent hears that the design holds no
    /// more, and one it delivers anyway goes back to it for an answer.
    @MainActor
    func testADesignWithTheMostVersionsStillTakesAQuestion() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let turns = fixture.directory.appendingPathComponent("turns")
        let codex = try FakeCodex(body: """
        if [ -e '\(turns.path)' ]; then
        printf '%s' '{"status":"message","message":"The bore is 16 mm wide.","model":null}' > model.json
        else
        touch '\(turns.path)'
        printf '%s' '{"status":"ready","message":"","model":{"artifactID":"a-build","title":"Bracket","summary":"A bracket.","reorganizePartIDs":[]}}' > model.json
        fi
        """, resumable: true)
        defer { codex.remove() }
        fixture.preferences.defaults.set(codex.executable.path, forKey: CodexExecutable.preferenceKey)
        let state = fixture.state()
        state.revisions = (0..<ProjectStore.maximumRevisions).map { _ in ProjectRevision(model: .bracket) }
        state.prompt = "How wide is the bore?"
        state.submit()
        try await fixture.waitForWork(state)
        XCTAssertNil(state.error)
        XCTAssertEqual(state.messages.last?.content, "The bore is 16 mm wide.")
        XCTAssertEqual(state.revisions.count, ProjectStore.maximumRevisions)
        let inputs = try codex.rpcRequests().filter { $0["method"] as? String == "turn/start" }.map { request in
            let input = try XCTUnwrap((request["params"] as? [String: Any])?["input"] as? [[String: Any]])
            return input.compactMap { $0["text"] as? String }.joined()
        }
        XCTAssertEqual(inputs.count, 2)
        XCTAssertTrue(inputs.first?.contains("VERSION HISTORY: 1000 saved versions. The design holds no more, so respond with a message") == true, inputs.first ?? "")
        XCTAssertEqual(inputs.last?.contains("This design has 1,000 versions, the most a design holds. \(Self.saveNew)"), true)
        await state.prepareToQuit()
        XCTAssertFalse(state.hasUnsavedChanges, state.saveStatus ?? "")
    }

    @MainActor
    func testTheLastRequestAConversationTakesStillSaves() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state()
        let limit = ProjectStore.maximumMessages - ProjectRoom.requestMessages
        state.messages = (0...limit).map { ChatMessage(role: "user", content: "Note \($0)") }
        state.prompt = "Add a lid"
        state.submit()
        XCTAssertEqual(state.error, "This design's conversation is close to 10,000 messages, the most a design holds. \(Self.saveNew)")
        XCTAssertEqual(state.prompt, "Add a lid")
        XCTAssertEqual(state.messages.count, limit + 1)

        state.messages.removeLast()
        state.submit()
        XCTAssertGreaterThan(state.messages.count, limit)
        try await fixture.waitForWork(state)
        await state.prepareToQuit()
        XCTAssertFalse(state.hasUnsavedChanges, state.saveStatus ?? "")
        let url = try XCTUnwrap(state.projectURL)
        ProjectPackage.discardSession(at: url)
        XCTAssertEqual(try ProjectStore.read(from: url).messages.map(\.id), state.messages.map(\.id))
    }

    /// An agent that writes without end leaves the room its answer needs.
    @MainActor
    func testARequestWhoseProgressFillsTheConversationIsStillSaved() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let codex = try FakeCodex(body: """
        /usr/bin/python3 -c 'import json
        for number in range(400):
            item = {"id": f"update-{number}", "type": "agent_message", "phase": "commentary", "text": f"Update {number}."}
            print(json.dumps({"type": "item.completed", "item": item}), flush=True)'
        printf '%s' '{"status":"message","message":"The bore is 16 mm wide.","model":null}' > model.json
        """)
        defer { codex.remove() }
        fixture.preferences.defaults.set(codex.executable.path, forKey: CodexExecutable.preferenceKey)
        let state = fixture.state()
        let limit = ProjectStore.maximumMessages - ProjectRoom.requestMessages
        state.messages = (0..<limit).map { ChatMessage(role: "user", content: "Note \($0)") }
        state.prompt = "How wide is the bore?"
        state.submit()
        try await fixture.waitForWork(state)
        XCTAssertNil(state.error)
        let added = state.messages.dropFirst(limit).map(\.content)
        XCTAssertEqual(added.first, "How wide is the bore?")
        XCTAssertEqual(added.dropFirst().dropLast(2), (0..<(ProjectRoom.requestMessages - ProjectRoom.resultMessages - 1)).map { "Update \($0)." }[...])
        XCTAssertEqual(added.suffix(2), ["The design is full, so later progress messages are not listed.", "The bore is 16 mm wide."])
        await state.prepareToQuit()
        XCTAssertFalse(state.hasUnsavedChanges, state.saveStatus ?? "")
        let url = try XCTUnwrap(state.projectURL)
        ProjectPackage.discardSession(at: url)
        XCTAssertEqual(try ProjectStore.read(from: url).messages.map(\.id), state.messages.map(\.id))
    }

    @MainActor
    func testARequestNeedsRoomForItsActivity() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state()
        let limit = ProjectStore.maximumEvents - ProjectRoom.requestEvents
        var task = ProjectTaskAudit()
        task.events = (0...limit).map { ProjectActivityEvent(id: "\($0)", category: "tool", title: "lad_measure", status: "completed") }
        state.projectActivity.replaceTasks(with: [task])
        state.prompt = "Add a lid"
        state.submit()
        XCTAssertEqual(state.error, "This design's tool activity is close to the most a design holds. \(Self.saveNew)")
        XCTAssertEqual(state.prompt, "Add a lid")
        XCTAssertThrowsError(try state.beginExternalAgentAudit(id: UUID(), client: fixture.client, request: "Add a lid"))
        XCTAssertEqual(state.taskAudits.count, 1)

        task.events.removeLast()
        state.projectActivity.replaceTasks(with: [task])
        state.submit()
        XCTAssertEqual(state.messages.first?.content, "Add a lid")
        try await fixture.waitForWork(state)
        await state.prepareToQuit()
    }

    func testARequestNeedsRoomForItsHistory() {
        let limit = ProjectPackage.maximumMetadataBytes - ProjectRoom.requestMetadataBytes
        XCTAssertNoThrow(try ProjectRoom(metadataBytes: limit).requireRequest())
        XCTAssertThrowsError(try ProjectRoom(metadataBytes: limit + 1).requireRequest()) { error in
            XCTAssertEqual(error.localizedDescription, "This design's history is close to the most a design holds. \(Self.saveNew)")
        }
    }

    @MainActor
    func testRequestsAttachmentsVersionsAndDocumentsNeedRoomForTheirFiles() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state()
        let stored = 1_000_000
        state.revisions = [ProjectRevision(model: Self.model(inputBytes: stored))]
        let scripts = ModelSpec.bracket.script.utf8.count
        state.maximumFileBytes = ProjectRoom.requestFileBytes + stored + scripts + 100
        let small = fixture.directory.appendingPathComponent("small.py"), large = fixture.directory.appendingPathComponent("large.py")
        try Data(repeating: 65, count: 80).write(to: small)
        try Data(repeating: 66, count: 101).write(to: large)

        // Attachments.
        state.attachSourceFiles(urls: [large])
        try await fixture.wait { !state.isReadingPromptAttachments }
        XCTAssertTrue(state.pendingAttachments.isEmpty)
        XCTAssertEqual(state.error, "This design's files are close to 65 MB, the most a design holds, which leaves no room for these attachments. \(Self.saveNew)")
        state.error = nil
        state.attachSourceFiles(urls: [small])
        try await fixture.wait { !state.isReadingPromptAttachments }
        XCTAssertEqual(state.pendingAttachments.map(\.name), ["small.py"])
        XCTAssertNil(state.error)

        // Documents, beside the draft's attachment.
        let document = fixture.directory.appendingPathComponent("Note.txt")
        try Data(repeating: 67, count: 21).write(to: document)
        let refusals = await state.addLibraryFiles([document], to: nil)
        XCTAssertEqual(refusals.count, 1)
        XCTAssertTrue(refusals.first?.hasSuffix(Self.saveNew) == true, refusals.first ?? "")
        XCTAssertFalse(state.library.items.contains { $0.name == "Note.txt" })
        try Data(repeating: 67, count: 20).write(to: document)
        let accepted = await state.addLibraryFiles([document], to: nil)
        XCTAssertEqual(accepted, [])

        // A request, with room to the byte and then without.
        state.maximumFileBytes -= 1
        state.prompt = "Add a lid"
        state.submit()
        XCTAssertEqual(state.prompt, "Add a lid")
        XCTAssertEqual(state.pendingAttachments.map(\.name), ["small.py"])
        XCTAssertTrue(state.messages.isEmpty)
        XCTAssertEqual(state.error, "This design's files are close to 65 MB, the most a design holds, which leaves no room for another request. "
                       + "Remove documents from its library to make room, or choose Save New to continue from the current version in a new design.",
                       "Only the library can give back that byte.")
        state.maximumFileBytes += 1
        state.submit()
        XCTAssertEqual(state.messages.first?.content, "Add a lid")
        try await fixture.waitForWork(state)
        await state.prepareToQuit()
        XCTAssertFalse(state.hasUnsavedChanges, state.saveStatus ?? "")
    }

    @MainActor
    func testAnotherAgentsVersionNeedsRoomButItsPartColorsDoNot() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state()
        func commit(_ candidate: ProjectAgentCandidate, artifact: String) throws -> UUID {
            let task = UUID(), snapshot = state.agentSnapshot()
            try state.beginExternalAgentAudit(id: task, client: fixture.client, request: "Change the box")
            defer { state.finishExternalAgentAudit(id: task, status: "completed") }
            return try state.commitExternalAgent(candidate, taskID: task, artifactID: artifact,
                                                 expectedStateToken: snapshot.stateToken, key: task.uuidString, snapshot: snapshot)
        }
        let input = 1_000_000
        state.maximumFileBytes = ProjectRoom.resultFileBytes + 10_000
        XCTAssertThrowsError(try commit(Self.candidate(Self.model(inputBytes: state.maximumFileBytes - 500_000)), artifact: "candidate")) { error in
            XCTAssertEqual(error.localizedDescription,
                "This design's files are close to 16 MB, the most a design holds, which leaves no room for the new version. \(Self.saveNew)")
        }
        XCTAssertTrue(state.revisions.isEmpty)
        state.maximumFileBytes = ProjectStore.maximumFileBytes
        let model = Self.model(inputBytes: input)
        let version = try commit(Self.candidate(model), artifact: "candidate")
        XCTAssertEqual(state.revisions.map(\.id), [version])

        state.revisions = (1..<ProjectStore.maximumRevisions).map { _ in ProjectRevision(model: .bracket) } + state.revisions
        XCTAssertThrowsError(try commit(Self.candidate(.bracket), artifact: "candidate")) { error in
            XCTAssertEqual(error.localizedDescription, "This design has 1,000 versions, the most a design holds. \(Self.saveNew)")
        }
        XCTAssertEqual(state.revisions.count, ProjectStore.maximumRevisions)
        let red = PartColor(red: 0.8, green: 0.1, blue: 0.1)
        XCTAssertEqual(try commit(Self.candidate(model, colors: [CADPartColorChange(partID: "body", color: red)]), artifact: "current"), version)
        XCTAssertEqual(state.revisions.last?.partColors?["body"], red)
        await state.prepareToQuit()
    }

    // MARK: The queue

    @MainActor
    func testAFullDesignPausesTheQueueAndKeepsItsRequests() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state()
        state.isWorking = true
        state.prompt = "Add a lid"
        state.submit()
        XCTAssertEqual(state.queuedRequests.count, 1)
        state.messages = (0...(ProjectStore.maximumMessages - ProjectRoom.requestMessages)).map { ChatMessage(role: "user", content: "Note \($0)") }
        state.isWorking = false
        try await fixture.wait { state.queuePaused }
        XCTAssertEqual(state.queuedRequests.map(\.content), ["Add a lid"])
        XCTAssertFalse(state.messages.contains { $0.content == "Add a lid" })
        XCTAssertEqual(state.queuePauseReason, "This design's conversation is close to 10,000 messages, the most a design holds. \(Self.saveNew)")
        XCTAssertEqual(state.error, state.queuePauseReason)
        await state.prepareToQuit()
    }

    @MainActor
    func testQueuedRequestsTooLongToSaveTogetherStayInTheComposer() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state()
        state.isWorking = true
        state.prompt = "Add a lid"
        state.submit()
        let first = try XCTUnwrap(state.queuedRequests.first)
        let long = String(repeating: "a", count: 999_000)
        for _ in 0..<40 where state.error == nil { state.prompt = long; state.submit() }
        XCTAssertEqual(state.error, "The queued requests are too long to save together. Shorten this one, or wait until the next one is sent.")
        XCTAssertEqual(state.prompt, long)
        let queued = state.queuedRequests
        XCTAssertEqual(queued.count, 17)

        state.prompt = ""; state.error = nil
        state.beginEditingQueuedRequest(id: first.id)
        state.prompt = long
        state.submit()
        XCTAssertNotNil(state.error)
        XCTAssertEqual(state.editingQueuedRequestID, first.id)
        XCTAssertEqual(state.prompt, long)
        XCTAssertEqual(state.queuedRequests, queued)
        state.cancelEditingQueuedRequest()

        // The longest queue and draft save and open together.
        state.prompt = long
        await state.prepareToQuit()
        XCTAssertFalse(state.hasUnsavedChanges, state.saveStatus ?? "")
        let url = try XCTUnwrap(state.projectURL)
        ProjectPackage.discardSession(at: url)
        XCTAssertEqual(try ProjectStore.read(from: url).queuedRequests?.map(\.content), queued.map(\.content))
    }

    // MARK: A running request

    @MainActor
    func testActivityOfAFullDesignDropsItsImagesAndThenItsText() throws {
        let activity = ProjectActivityStore(), limit = 100_000
        var other = 0
        activity.fileRoom = {
            var files = ProjectStoredFiles()
            for task in activity.tasks { files.add(task) }
            return limit - other - files.bytes
        }
        activity.beginCodex(userMessageID: UUID(), agent: .codex, model: "test", effort: "high")
        func record(_ id: String, output: String = "{}", image: Int = 0) throws -> ProjectActivityEvent {
            activity.record(ProjectActivityEvent(id: id, category: "tool", title: "lad_render", status: "completed", output: output,
                                                 files: image > 0 ? [ProjectActivityFile(name: "\(id).py", path: "\(id).py", data: Data(id.utf8))] : nil,
                                                 image: image > 0 ? ProjectActivityImage(Self.png(id, bytes: image)) : nil))
            return try XCTUnwrap(activity.tasks.first?.events.last { $0.id == id })
        }
        XCTAssertNotNil(try record("first", image: 60_000).imageData)
        let second = try record("second", output: "Rendered.", image: 60_000)
        XCTAssertNil(second.imageData)
        XCTAssertNil(second.files)
        XCTAssertEqual(second.output, "Rendered.\n\nThe design is full, so LAD did not keep this step’s image or files.")
        XCTAssertNotNil(try record("third", image: 30_000).imageData, "Whatever still fits is kept.")
        let long = try record("fourth", output: String(repeating: "a", count: 20_000))
        XCTAssertEqual(long.output, "The design is full, so LAD did not keep this step’s details.")
        XCTAssertEqual(try record("fifth", output: "Short").output, "Short")

        other = -1_000_000 // The user removed documents from the library.
        XCTAssertNotNil(try record("sixth", image: 60_000).imageData)
        other = 0 // And added others.
        activity.measureRoom()
        XCTAssertNil(try record("seventh", image: 60_000).imageData)
        XCTAssertNotNil(activity.tasks.first?.events.first { $0.id == "sixth" }?.imageData, "What was kept stays.")
    }

    @MainActor
    func testActivityMeasuresTheDesignOnlyAsItFillsUp() {
        let activity = ProjectActivityStore()
        var measured = 0
        activity.fileRoom = { measured += 1; return 500_000_000 }
        activity.beginCodex(userMessageID: UUID(), agent: .codex, model: "test", effort: "high")
        for index in 0..<1_000 {
            activity.record(ProjectActivityEvent(id: "\(index)", category: "command", title: "ls", status: "completed", output: "\(index)"))
        }
        XCTAssertLessThanOrEqual(measured, 2)
    }

    @MainActor
    func testActivityEndsWithANoteWhenADesignHoldsNoMoreSteps() throws {
        for fullHistory in [false, true] {
            let activity = ProjectActivityStore()
            func event(_ id: String, status: String = "completed") -> ProjectActivityEvent {
                ProjectActivityEvent(id: id, category: "command", title: "ls", status: status)
            }
            var earlier = ProjectTaskAudit()
            earlier.events = fullHistory ? [] : (1..<(ProjectStore.maximumEvents - ProjectRoom.resultEvents)).map { event("\($0)") }
            activity.replaceTasks(with: [earlier])
            activity.beginCodex(userMessageID: UUID(), agent: .codex, model: "test", effort: "high")
            let task = try XCTUnwrap(activity.activeTaskID)
            activity.record(event("open", status: "running"))
            if fullHistory { activity.hasHistoryRoom = { false } }
            activity.record(event("late"))
            activity.record(event("later"))
            activity.acknowledgeSteering(taskID: task, requestID: UUID(), messageID: UUID(), content: "Also a hinge", turn: "1")
            activity.record(event("open"))
            let events = try XCTUnwrap(activity.tasks.last).events
            XCTAssertEqual(events.count, 2)
            XCTAssertEqual(events.last?.title, "The design is full, so later steps are not listed")
            XCTAssertEqual(events.first?.status, "completed", "A listed step still finishes.")
            XCTAssertEqual(activity.tasks.last?.additionalUserMessageIDs?.count, 1)
        }
    }

    @MainActor
    func testARequestThatFillsTheDesignIsStillSaved() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state()
        state.maximumFileBytes = ProjectRoom.requestFileBytes + 10_000
        state.prompt = "Add a lid"
        state.submit()
        let task = try XCTUnwrap(state.projectActivity.activeTaskID)
        for index in 0..<90 {
            state.recordTaskEvent(ProjectActivityEvent(id: "render-\(index)", category: "tool", title: "lad_render", status: "completed",
                output: #"{"image_path": "render-\#(index).png"}"#, image: ProjectActivityImage(Self.png("\(index)", bytes: 1_000_000))), taskID: task)
        }
        try await fixture.waitForWork(state)
        await state.prepareToQuit()
        XCTAssertFalse(state.hasUnsavedChanges, state.saveStatus ?? "")
        let url = try XCTUnwrap(state.projectURL)
        ProjectPackage.discardSession(at: url)
        let saved = try ProjectStore.read(from: url)
        let events = saved.taskAudits?.first?.events.filter { $0.title == "lad_render" } ?? []
        XCTAssertEqual(events.count, 90)
        let images = events.compactMap(\.imageData)
        XCTAssertEqual(images.count, 48, "Activity leaves room for the request's result.")
        XCTAssertLessThanOrEqual(try ProjectArchive.split(saved).assets.values.reduce(0) { $0 + $1.byteCount },
                                 state.maximumFileBytes - ProjectRoom.resultFileBytes)
        XCTAssertEqual(events.last?.output, "{\"image_path\": \"render-89.png\"}\n\nThe design is full, so LAD did not keep this step’s image or files.")
    }

    @MainActor
    func testTheAgentReservesRoomForFilesItsResultBrings() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state()
        state.maximumFileBytes = ProjectRoom.resultFileBytes + 5_000_000
        let connection = state.libraryConnection()
        try connection.reserveFiles(["a": 3_000_000], [])
        XCTAssertThrowsError(try connection.reserveFiles(["b": 2_500_000], [])) { error in
            XCTAssertEqual(error.localizedDescription, "The design has room for 2.0 MB of files, and this one takes 2.5 MB. "
                           + "Use a smaller file, or tell the user that the design is full. \(Self.saveNew)")
        }
        try connection.reserveFiles(["c": 2_000_000], [])
        try connection.reserveFiles(["c": 2_000_000], []) // The same file takes no more.
        XCTAssertThrowsError(try connection.reserveFiles(["b": 3_100_000], ["a"]))
        try connection.reserveFiles(["b": 3_000_000], ["a"])
        state.prompt = "Add a lid"
        state.maximumFileBytes = ProjectStore.maximumFileBytes
        state.submit() // Another request starts with nothing set aside.
        state.maximumFileBytes = ProjectRoom.resultFileBytes + 5_000_000
        XCTAssertNoThrow(try connection.reserveFiles(["a": 4_900_000], []))
        try await fixture.waitForWork(state)
        await state.prepareToQuit()
    }

    /// An answer the agent gives before it goes on with its request brings its
    /// images at once. They count as the conversation's then, and no longer as
    /// room set aside.
    @MainActor
    func testAnEarlierAnswersImagesAreNoLongerSetAside() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state(), size = 1_000_000
        state.maximumFileBytes = ProjectRoom.resultFileBytes + 2 * size
        let connection = state.libraryConnection()
        let images = (0..<3).map { index in
            let data = Self.png("\(index)", bytes: size)
            return SourceAttachment(name: "View \(index).png", path: "/view-\(index).png", content: "", sha256: SHA256.hexDigest(data), imageData: data)
        }
        func reserve(_ image: SourceAttachment, insteadOf replaced: [SourceAttachment] = []) throws {
            try connection.reserveFiles([image.sha256: image.byteCount], replaced.map(\.sha256))
        }
        try reserve(images[0])
        let (content, attachments) = state.keepingImages([images[0]], of: "First answer.")
        XCTAssertEqual(attachments, [images[0]])
        state.messages.append(ChatMessage(role: "assistant", content: content, attachments: attachments, phase: "response"))
        XCTAssertNoThrow(try reserve(images[1]), "The first image counts once.")
        XCTAssertThrowsError(try reserve(images[2], insteadOf: [images[0]]), "The conversation keeps an image the agent replaces later.")
        XCTAssertNoThrow(try reserve(images[2], insteadOf: [images[1]]))
    }

    func testInformationAddedToARequestNeedsRoomForTheAnswersStillToCome() {
        let limit = ProjectStore.maximumMessages - ProjectRoom.requestMessages
        XCTAssertNoThrow(try ProjectRoom(messages: limit - 3).requireRequest(answers: 3))
        XCTAssertThrowsError(try ProjectRoom(messages: limit - 2).requireRequest(answers: 3))
    }

    @MainActor
    func testAResponseKeepsTheImagesTheDesignHasRoomFor() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state()
        let images = (0..<3).map { index in
            let data = Self.png("\(index)", bytes: 400_000)
            return SourceAttachment(name: "View \(index).png", path: "/view-\(index).png", content: "", sha256: SHA256.hexDigest(data), imageData: data)
        }
        var (content, kept) = state.keepingImages(images, of: "Done.")
        XCTAssertEqual(content, "Done.")
        XCTAssertEqual(kept, images)
        state.maximumFileBytes = ProjectRoom.minimumFileBytes + 900_000
        (content, kept) = state.keepingImages(images, of: "Done.")
        XCTAssertEqual(content, "Done.\n\nThe design is full, so LAD did not keep an image of this response.")
        XCTAssertEqual(kept, Array(images.prefix(2)))
        state.maximumFileBytes = 0
        (content, kept) = state.keepingImages(images, of: "Done.")
        XCTAssertEqual(content, "Done.\n\nThe design is full, so LAD did not keep 3 images of this response.")
        XCTAssertNil(kept)
        let longest = String(repeating: "a", count: 1_000_000)
        XCTAssertEqual(state.keepingImages(images, of: longest).0, longest, "A longer message would not save.")
    }

    // MARK: Counting

    func testFilesCountOnceAndOnlyWhenTheirBytesAreEqual() {
        func bytes(_ add: (inout ProjectStoredFiles) -> Void) -> Int {
            var files = ProjectStoredFiles()
            add(&files)
            return files.bytes
        }
        func event(_ output: String? = nil, image: Data? = nil) -> ProjectActivityEvent {
            ProjectActivityEvent(id: "a", category: "tool", title: "lad_render", status: "completed", output: output, image: image.map(ProjectActivityImage.init))
        }
        let start = String(repeating: "a", count: 100), long = start + "1" + start, other = start + "2" + start
        XCTAssertEqual(bytes { $0.add(event(long)); $0.add(event(long)) }, 201)
        XCTAssertEqual(bytes { $0.add(event(long)); $0.add(event(other)) }, 402)
        XCTAssertEqual(bytes { $0.add(event("\u{E9}")); $0.add(event("e\u{301}")) }, 5, "Texts that only read alike are stored apart.")
        XCTAssertEqual(bytes { $0.add(event("")); $0.add(event("")) }, 0)
        let first = Self.png("", bytes: 500)
        var second = first
        second[499] ^= 1
        XCTAssertEqual(bytes { $0.add(event(image: first)); $0.add(event(image: Data(first))) }, 500)
        XCTAssertEqual(bytes { $0.add(event(image: first)); $0.add(event(image: second)) }, 1_000)
    }

    /// A limit that counts less than the package stores would accept what
    /// can't be saved.
    func testEveryFileADesignStoresIsCounted() throws {
        let data = Self.png("shared", bytes: 3_000)
        func image(_ name: String, _ data: Data) -> SourceAttachment {
            SourceAttachment(name: name, path: "/\(name)", content: "", sha256: SHA256.hexDigest(data), imageData: data)
        }
        func source(_ name: String, _ content: String) -> SourceAttachment {
            SourceAttachment(name: name, path: "/\(name)", content: content, sha256: SHA256.hexDigest(Data(content.utf8)))
        }
        var step = ModelSpec.bracket
        step.sourceSTEP = Data("ISO-10303-21;\nSTEP".utf8)
        var project = LADProject(messages: [ChatMessage(role: "user", content: "Import", attachments: [image("a.png", data), source("a.py", "width = 1")])],
                                 revisions: [ProjectRevision(model: Self.model(inputBytes: 2_000)), ProjectRevision(model: step), ProjectRevision(model: .bracket)],
                                 selectedRevisionID: nil)
        project.queuedRequests = [ProjectQueuedRequest(content: "Next", attachments: [source("b.py", "width = 2"), image("a.png", data)])]
        project.draftAttachments = [source("c.py", "width = 3")]
        var task = ProjectTaskAudit()
        task.externalClient = ProjectExternalAgentIdentity(clientID: "test", name: "Test")
        task.request = "An outside request"
        task.events = [ProjectActivityEvent(id: "1", category: "tool", title: "lad_render", status: "completed", input: "in", output: "out",
                                            files: [ProjectActivityFile(name: "model.py", path: "model.py", data: Data("width = 4".utf8))], image: ProjectActivityImage(Self.png("own", bytes: 4_000)))]
        project.taskAudits = [task]
        var library = ProjectLibrary()
        try library.addDocument(named: "Note.txt", data: Data("Anodize black".utf8), in: nil, by: .user)
        project.library = library.items

        var files = ProjectStoredFiles()
        for message in project.messages { files.add(message.attachments) }
        for request in project.queuedRequests ?? [] { files.add(request.attachments) }
        files.add(project.draftAttachments)
        for revision in project.revisions { files.add(revision.model) }
        for task in project.taskAudits ?? [] { files.add(task) }
        for item in project.library ?? [] { files.add(item) }
        let stored = try ProjectArchive.split(project).assets.values.reduce(0) { $0 + $1.byteCount }
        XCTAssertGreaterThan(stored, 9_000)
        XCTAssertGreaterThanOrEqual(files.bytes, stored)
        XCTAssertLessThan(files.bytes, stored + 100)
    }

    // MARK: Fixtures

    private static func png(_ id: String, bytes: Int) -> Data {
        var data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(id.utf8)
        data.append(Data(count: bytes - data.count))
        return data
    }

    private static func model(inputBytes: Int) -> ModelSpec {
        var model = ModelSpec.bracket
        let data = Data("ISO-10303-21;\n".utf8) + Data(repeating: 32, count: inputBytes - 14)
        model.inputAssets = [CADInputAsset(id: "import", name: "import.step", format: "step", data: data)]
        return model
    }

    private static func candidate(_ model: ModelSpec, colors: [CADPartColorChange] = []) -> ProjectAgentCandidate {
        let preview = PreviewMesh(vertices: [], triangles: [], edges: [], bounds: [0, 0, 0, 2, 3, 4], volume: 24, area: 52,
            solids: 1, faces: 6, buildSeconds: 0, threads: 1, stepPath: "/temporary/box.step", parts: [PartNode(id: "body", name: "Body", solidIndices: [0])])
        return ProjectAgentCandidate(model: model, preview: preview, colorChanges: colors)
    }

    @MainActor
    private struct Fixture {
        let directory: URL
        let preferences: TestPreferences
        let client = ProjectExternalAgentIdentity(clientID: "test-client", name: "Test assistant")

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-room-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            preferences = TestPreferences(codex: directory.appendingPathComponent("missing-codex").path)
        }

        func state() -> AppState {
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), python: "/usr/bin/true",
                                 thumbnailRenderer: { _, _ in throw CancellationError() }, defaults: preferences.defaults)
            state.newProject()
            return state
        }

        func wait(until done: @MainActor () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(60)
            while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(done())
        }

        func waitForWork(_ state: AppState) async throws { try await wait { !state.isWorking } }

        func cleanUp() {
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
