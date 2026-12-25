import Foundation
import XCTest
@testable import LAD

/// A design's agent conversation outlives the open design on this Mac.
final class AgentSessionCacheTests: XCTestCase {
    @MainActor
    func testReopenedProjectContinuesItsConversationInItsWorkspace() async throws {
        let cache = AgentSessionCache(directory: try cacheDirectory())
        let fixture = try FakeCodex(responseJSON: try reply("Ready."), delay: 0.01, resumable: true)
        defer { fixture.remove() }
        let project = AgentConversationKey(path: "/Designs/Bracket.lad", projectID: UUID())
        let opened = CodexService(sessions: cache)
        _ = try await opened.generate(project: project, prompt: "Analyze the board", current: nil, history: [],
            executable: fixture.executable.path, model: "", onProgress: { _ in })
        let workspace = try workingDirectory(fixture)
        XCTAssertEqual(workspace.deletingLastPathComponent().resolvingSymlinksInPath(), cache.directory.resolvingSymlinksInPath())
        let manager = FileManager.default
        try Data("outline 80 x 50".utf8).write(to: workspace.appendingPathComponent("notes.txt"))
        try manager.createDirectory(at: workspace.appendingPathComponent("context"), withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: workspace.appendingPathComponent("tmp/scratch"))
        opened.endConversation()
        XCTAssertTrue(manager.fileExists(atPath: workspace.appendingPathComponent("notes.txt").path),
                      "Closing the design keeps its cached workspace.")
        for name in AgentConversation.restagedFolders + ["tmp"] {
            XCTAssertFalse(manager.fileExists(atPath: workspace.appendingPathComponent(name).path),
                           "Closing the design leaves out \(name).")
        }

        // The design reopens after LAD relaunches.
        let reopened = CodexService(sessions: AgentSessionCache(directory: cache.directory))
        _ = try await reopened.generate(project: project, prompt: "Add mounting holes", current: nil,
            history: [ChatMessage(role: "user", content: "Analyze the board")],
            executable: fixture.executable.path, model: "", onProgress: { _ in })
        XCTAssertEqual(try threadMethods(fixture), ["thread/start", "thread/resume"])
        XCTAssertEqual(try fixture.threadRequest()["threadId"] as? String, "thread")
        XCTAssertEqual(try workingDirectory(fixture), workspace)
        XCTAssertTrue(try String(contentsOf: fixture.inputURL, encoding: .utf8).hasPrefix("CONTINUING THIS DESIGN'S CONVERSATION\n"))
        XCTAssertEqual(try String(contentsOf: workspace.appendingPathComponent("notes.txt"), encoding: .utf8), "outline 80 x 50")
        reopened.endConversation()
    }

    @MainActor
    func testCopiesAndOtherProjectsAtTheSamePathStartTheirOwnConversations() async throws {
        let cache = AgentSessionCache(directory: try cacheDirectory())
        let fixture = try FakeCodex(responseJSON: try reply("Ready."), delay: 0.01, resumable: true)
        defer { fixture.remove() }
        let original = AgentConversationKey(path: "/Designs/Bracket.lad", projectID: UUID())
        let copy = AgentConversationKey(path: "/Designs/Bracket copy.lad", projectID: original.projectID)
        let replacement = AgentConversationKey(path: original.path, projectID: UUID())
        var workspaces: [URL] = []
        for project in [original, copy, replacement] {
            let service = CodexService(sessions: cache)
            _ = try await service.generate(project: project, prompt: "Analyze the board", current: nil, history: [],
                executable: fixture.executable.path, model: "", onProgress: { _ in })
            workspaces.append(try workingDirectory(fixture))
            service.endConversation()
        }
        XCTAssertEqual(try threadMethods(fixture), ["thread/start", "thread/start", "thread/start"])
        XCTAssertEqual(Set(workspaces).count, 3)
        XCTAssertEqual(Set(cache.entries.map(\.key)), [original, copy, replacement])
    }

    @MainActor
    func testCachedConversationTheAgentCannotResumeIsReplaced() async throws {
        let cache = AgentSessionCache(directory: try cacheDirectory())
        let project = AgentConversationKey(path: "/Designs/Bracket.lad", projectID: UUID())
        let first = try FakeCodex(responseJSON: try reply("Ready."), delay: 0.01, resumable: true)
        defer { first.remove() }
        let opened = CodexService(sessions: cache)
        _ = try await opened.generate(project: project, prompt: "Analyze the board", current: nil, history: [],
            executable: first.executable.path, model: "", onProgress: { _ in })
        let original = try workingDirectory(first)
        opened.endConversation()

        // The agent no longer has the session.
        let second = try FakeCodex(responseJSON: try reply("Ready."), delay: 0.01, resumable: false)
        defer { second.remove() }
        let reopened = CodexService(sessions: cache)
        _ = try await reopened.generate(project: project, prompt: "Add mounting holes", current: nil, history: [],
            executable: second.executable.path, model: "", onProgress: { _ in })
        XCTAssertEqual(try threadMethods(second), ["thread/resume", "thread/start"])
        let replacement = try workingDirectory(second)
        XCTAssertNotEqual(replacement, original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertEqual(cache.entries.map(\.workspace), [replacement.lastPathComponent])
        reopened.endConversation()
    }

    @MainActor
    func testReopenedProjectsSessionStillReceivesTheRequestThatNeverReachedIt() async throws {
        let cache = AgentSessionCache(directory: try cacheDirectory())
        let fixture = try FakeCodex(responseJSON: try reply("Ready."), delay: 0.01, resumable: true)
        defer { fixture.remove() }
        let project = AgentConversationKey(path: "/Designs/Bracket.lad", projectID: UUID())
        let opened = CodexService(sessions: cache)
        _ = try await opened.generate(project: project, prompt: "Analyze the board", current: nil, history: [],
            executable: fixture.executable.path, model: "", onProgress: { _ in })
        var history = [ChatMessage(role: "user", content: "Analyze the board"),
                       ChatMessage(role: "assistant", content: "Ready.", phase: "response")]
        try fixture.failNextResume()
        do {
            _ = try await opened.generate(project: project, prompt: "Add mounting holes", current: nil, history: history,
                executable: fixture.executable.path, model: "", onProgress: { _ in })
            XCTFail("The request must fail when the app-server stops before resuming.")
        } catch {}
        opened.endConversation()

        history += [ChatMessage(role: "user", content: "Add mounting holes"),
                    ChatMessage(role: "system", content: "Design could not be completed.")]
        let reopened = CodexService(sessions: AgentSessionCache(directory: cache.directory))
        _ = try await reopened.generate(project: project, prompt: "Try again", current: nil, history: history,
            executable: fixture.executable.path, model: "", onProgress: { _ in })
        XCTAssertEqual(try threadMethods(fixture), ["thread/start", "thread/resume", "thread/resume"])
        XCTAssertTrue(try String(contentsOf: fixture.inputURL, encoding: .utf8).contains(
            "SINCE YOUR LAST TURN:\nASSISTANT [response]: Ready.\n\nUSER: Add mounting holes\n\nSYSTEM: Design could not be completed.\n\nUSER REQUEST:\nTry again"))
        reopened.endConversation()
    }

    @MainActor
    func testFailuresInARowOutlastReopening() throws {
        let cache = AgentSessionCache(directory: try cacheDirectory())
        let project = AgentConversationKey(path: "/Designs/Bracket.lad", projectID: UUID())
        let failing = try conversation(in: cache, session: "s1")
        failing.failedRequests = 1
        cache.store(failing, for: project)
        XCTAssertEqual(AgentSessionCache(directory: cache.directory).conversation(for: project, vendor: .codex)?.failedRequests, 1)
    }

    @MainActor
    func testEntriesExpireAfterThirtyDaysUnused() throws {
        let clock = TestClock()
        let cache = AgentSessionCache(directory: try cacheDirectory(), now: { clock.date })
        let project = AgentConversationKey(path: "/Designs/Bracket.lad", projectID: UUID())
        try cache.store(conversation(in: cache, session: "s1"), for: project)
        clock.advance(days: 29)
        XCTAssertEqual(cache.conversation(for: project, vendor: .codex)?.sessionID, "s1",
                       "Opening a design does not count as using its conversation.")
        clock.advance(days: 2)
        XCTAssertNil(cache.conversation(for: project, vendor: .codex))
        XCTAssertTrue(cache.entries.isEmpty)
    }

    @MainActor
    func testLeastRecentlyUsedEntriesBeyondTheLimitAreDropped() async throws {
        let clock = TestClock()
        let directory = try cacheDirectory()
        let cache = AgentSessionCache(directory: directory, maximumEntries: 2, now: { clock.date })
        let projects = (0..<3).map { AgentConversationKey(path: "/Designs/\($0).lad", projectID: UUID()) }
        let conversations = try (0..<3).map { try conversation(in: cache, session: "s\($0)") }
        for index in [0, 1, 0, 2] {
            clock.advance(days: 1)
            cache.store(conversations[index], for: projects[index])
        }
        XCTAssertEqual(cache.entries.map(\.key), [projects[2], projects[0]],
                       "Using a design's conversation again makes it the most recent.")

        // Relaunching removes the workspace that no entry refers to.
        let relaunched = AgentSessionCache(directory: directory, maximumEntries: 2, now: { clock.date })
        await relaunched.cleanup?.value
        XCTAssertEqual(relaunched.entries.map(\.sessionID), ["s2", "s0"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: conversations[0].workspace.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: conversations[1].workspace.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: conversations[2].workspace.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("sessions.json").path))
    }

    @MainActor
    func testRenamedProjectKeepsItsConversation() throws {
        let cache = AgentSessionCache(directory: try cacheDirectory())
        let before = AgentConversationKey(path: "/Designs/Bracket.lad", projectID: UUID())
        let after = AgentConversationKey(path: "/Designs/Mount.lad", projectID: before.projectID)
        let kept = try conversation(in: cache, session: "s1")
        cache.store(kept, for: before)
        cache.store(kept, for: after)
        XCTAssertNil(cache.conversation(for: before, vendor: .codex))
        XCTAssertEqual(cache.conversation(for: after, vendor: .codex)?.workspace, kept.workspace)
        XCTAssertEqual(cache.entries.count, 1)
    }

    @MainActor
    func testAnotherAgentDoesNotContinueTheConversation() throws {
        let cache = AgentSessionCache(directory: try cacheDirectory())
        let project = AgentConversationKey(path: "/Designs/Bracket.lad", projectID: UUID())
        try cache.store(conversation(in: cache, session: "s1"), for: project)
        XCTAssertNil(cache.conversation(for: project, vendor: .claude))
        XCTAssertNil(cache.conversation(for: project, vendor: .codex), "A design keeps one conversation with one agent.")
    }

    /// Its agent can still be ending when a design is closed and opened again.
    /// Two conversations in one workspace would work in it at once.
    @MainActor
    func testAWorkspaceHasOneConversationInMemory() throws {
        let cache = AgentSessionCache(directory: try cacheDirectory())
        let project = AgentConversationKey(path: "/Designs/Bracket.lad", projectID: UUID())
        let copy = AgentConversationKey(path: "/Designs/Mount.lad", projectID: project.projectID)
        for session in [nil, "s1"] {
            let first = try AgentConversation(vendor: .codex, in: cache.directory)
            first.isOpen = true
            first.sessionID = session
            cache.store(first, for: project)
            XCTAssertEqual(cache.entries.count, session == nil ? 0 : 1)
            XCTAssertNil(cache.conversation(for: project, vendor: .codex), "Another window continues it.")
            first.isOpen = false
            XCTAssertTrue(cache.conversation(for: project, vendor: .codex) === first)

            // Saved as another file, it leaves the first file's design without one.
            cache.use(first, for: copy)
            first.isOpen = true
            XCTAssertNil(cache.conversation(for: project, vendor: .codex))
            XCTAssertNil(cache.conversation(for: copy, vendor: .codex))

            // The other agent replaces it, whatever becomes of its request.
            first.isOpen = false
            XCTAssertNil(cache.conversation(for: copy, vendor: .claude))
            XCTAssertNil(first.project)
            XCTAssertFalse(first.keepsWorkspace)
            XCTAssertNil(cache.conversation(for: copy, vendor: .codex))
        }
    }

    @MainActor
    private func conversation(in cache: AgentSessionCache, session: String) throws -> AgentConversation {
        let conversation = try AgentConversation(vendor: .codex, in: cache.directory)
        conversation.sessionID = session
        return conversation
    }

    private func cacheDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-AgentSessions-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func reply(_ message: String) throws -> String {
        let object: [String: Any] = ["status": "message", "message": message, "model": NSNull(), "assetIDs": []]
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func workingDirectory(_ fixture: FakeCodex) throws -> URL {
        URL(fileURLWithPath: try String(contentsOf: fixture.workingDirectoryURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func threadMethods(_ fixture: FakeCodex) throws -> [String] {
        try fixture.rpcRequests().compactMap { $0["method"] as? String }.filter { $0.hasPrefix("thread/") }
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_800_000_000)
    var date: Date { lock.lock(); defer { lock.unlock() }; return value }
    func advance(days: Double) { lock.lock(); value += days * 86_400; lock.unlock() }
}
