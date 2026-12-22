import XCTest
@testable import LAD

final class ProjectActivityStoreTests: XCTestCase {
    @MainActor
    func testAcknowledgedSteeringRemainsLinkedAfterTaskCompletion() throws {
        let store = ProjectActivityStore()
        let userID = UUID(), supplementalID = UUID(), requestID = UUID()
        store.beginCodex(userMessageID: userID, model: "test", effort: "high")
        let taskID = try XCTUnwrap(store.activeTaskID)
        store.record(ProjectActivityEvent(id: "inspect", category: "tool", title: "lad_inspect", status: "running"))
        store.finishActive(status: "completed")
        store.acknowledgeSteering(taskID: taskID, requestID: requestID, messageID: supplementalID,
                                 content: "Keep the mounting holes", turn: "turn-1")
        store.record(ProjectActivityEvent(id: "late", category: "tool", title: "lad_inspect", status: "completed"))
        let task = try XCTUnwrap(store.task(id: taskID))
        XCTAssertNil(store.activeTaskID)
        XCTAssertEqual(task.status, "completed")
        XCTAssertEqual(task.additionalUserMessageIDs, [supplementalID])
        XCTAssertEqual(task.events.map(\.id), ["inspect", "steer:\(requestID.uuidString)"])
        XCTAssertEqual(task.events.map(\.status), ["interrupted", "completed"])
        store.cancelPendingSave()
    }

    @MainActor
    func testRestoreCancelsOldActivitySaveAndClearsActiveTask() async throws {
        let store = ProjectActivityStore()
        var changes = 0
        store.onChange = { changes += 1 }
        let obsoleteSave = expectation(description: "Restoring another design cancels the old activity save")
        obsoleteSave.isInverted = true
        store.onSaveRequested = { obsoleteSave.fulfill() }
        store.beginCodex(userMessageID: UUID(), model: "test", effort: "high")
        let oldID = try XCTUnwrap(store.activeTaskID)
        store.record(ProjectActivityEvent(id: "old", category: "tool", title: "lad_inspect", status: "running"))
        store.restore()
        store.record(ProjectActivityEvent(id: "late", category: "tool", title: "lad_inspect", status: "completed"), taskID: oldID)
        XCTAssertEqual(changes, 1)
        XCTAssertNil(store.activeTaskID)
        XCTAssertTrue(store.tasks.isEmpty)
        await fulfillment(of: [obsoleteSave], timeout: 1.1)
    }

    /// Whatever an agent reports and wherever the Mac's clock goes, the
    /// design's activity can be saved and read again.
    @MainActor
    func testImplausibleActivityIsRecordedSoThatTheDesignStillSaves() throws {
        let store = ProjectActivityStore()
        let user = ChatMessage(role: "user", content: "Make a bracket")
        store.beginCodex(userMessageID: user.id, model: "test", effort: "high")
        let long = String(repeating: "é", count: 10_000)
        let source = ProjectActivityFile(name: "program.py", path: "/task/program.py", data: Data("result = 1".utf8))
        let events = [
            ProjectActivityEvent(id: "clock", category: "command", title: "ls", status: "completed", durationSeconds: -3_600),
            ProjectActivityEvent(id: "endless", category: "command", title: "ls", status: "completed", durationSeconds: .infinity),
            ProjectActivityEvent(id: "blank", category: "command", title: " \n", status: "completed", input: ""),
            ProjectActivityEvent(id: "search", category: "web_search", title: "\0", status: "completed"),
            ProjectActivityEvent(id: "long", category: "tool", title: long, status: "completed"),
            ProjectActivityEvent(id: "tool\u{1b}[0m" + long, category: "tool", title: "Look up", status: "running"),
            ProjectActivityEvent(id: "tool\u{1b}[0m" + long, category: "tool", title: "Look up", status: "completed", output: "Found"),
            ProjectActivityEvent(id: "files", category: "tool", title: "lad_build", status: "completed",
                                 files: (0..<70).map { ProjectActivityFile(name: "part.py", path: "/task/part\($0).py", data: Data()) } + [source, source])
        ]
        for event in events { store.record(event) }
        store.finishActive(status: "completed")
        store.cancelPendingSave()

        let recorded = try XCTUnwrap(store.tasks.first?.events)
        XCTAssertEqual(recorded.prefix(5).map(\.id), ["clock", "endless", "blank", "search", "long"])
        XCTAssertEqual(recorded.prefix(4).map(\.title), ["ls", "ls", "Command", "Web Search"])
        XCTAssertEqual(recorded[0].durationSeconds, 0)
        XCTAssertNil(recorded[1].durationSeconds)
        XCTAssertTrue(long.hasPrefix(recorded[4].title))
        XCTAssertGreaterThan(recorded[4].title.utf8.count, 16_000)
        XCTAssertEqual(recorded.count, 7, "An event keeps its identity through its updates.")
        XCTAssertEqual(recorded[5].status, "completed")
        XCTAssertEqual(recorded[5].output, "Found")
        try assertSaves(store.tasks, messages: [user])
    }

    /// The Mac's clock stepped back while a task ran, or the task began on a
    /// Mac whose clock is ahead.
    @MainActor
    func testATaskThatStartedLaterThanNowNeverFinishesBeforeItsStart() throws {
        let user = ChatMessage(role: "user", content: "Make a bracket")
        let client = ProjectExternalAgentIdentity(clientID: "client", name: "Client")
        let ahead = Date().addingTimeInterval(3_600)
        let running = ProjectTaskAudit(userMessageID: user.id, startedAt: ahead, model: "test", reasoningEffort: "high")
        let store = ProjectActivityStore()
        store.restore([running])
        XCTAssertEqual(store.tasks.first?.status, "interrupted")
        XCTAssertEqual(store.tasks.first?.finishedAt, ahead)
        try assertSaves(store.tasks, messages: [user])

        store.updateTasks(from: [running])
        XCTAssertEqual(store.tasks.first?.finishedAt, ahead)

        let external = UUID()
        try store.beginExternal(id: external, client: client, request: "Inspect", model: nil, effort: nil)
        XCTAssertTrue(store.finishExternal(id: external, status: "completed"))
        let task = try XCTUnwrap(store.task(id: external))
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(task.finishedAt), task.startedAt)
        XCTAssertLessThan(try XCTUnwrap(task.finishedAt), ahead, "A plausible finish keeps the current time.")
        store.cancelPendingSave()
    }

    private func assertSaves(_ tasks: [ProjectTaskAudit], messages: [ChatMessage], file: StaticString = #filePath, line: UInt = #line) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-Activity-\(UUID()).lad")
        defer { ProjectPackage.discardSession(at: url); try? FileManager.default.removeItem(at: url) }
        let project = LADProject(messages: messages, revisions: [], projectID: UUID(), taskAudits: tasks)
        XCTAssertNoThrow(try ProjectPackage.write(project, to: url), file: file, line: line)
        ProjectPackage.discardSession(at: url)
        XCTAssertEqual(try ProjectPackage.read(from: url).taskAudits, tasks, file: file, line: line)
    }
}
