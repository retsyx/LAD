import Foundation
import XCTest
@testable import LAD

/// A design's agent conversation outlives the open design on this Mac.
final class AgentSessionCacheTests: XCTestCase {
    @MainActor
    func testReopenedDesignContinuesItsConversationInItsWorkspace() async throws {
        let cache = AgentSessionCache(directory: try cacheDirectory())
        let fixture = try FakeCodex(responseJSON: try reply("Ready."), delay: 0.01, resumable: true)
        defer { fixture.remove() }
        let design = AgentConversationKey(path: "/Designs/Bracket.lad", projectID: UUID())
        let opened = CodexService(sessions: cache)
        _ = try await opened.generate(design: design, prompt: "Analyze the board", current: nil, history: [],
            executable: fixture.executable.path, model: "", onProgress: { _ in })
        let workspace = try workingDirectory(fixture)
        XCTAssertEqual(workspace.deletingLastPathComponent().resolvingSymlinksInPath(), cache.directory.resolvingSymlinksInPath())
        try Data("outline 80 x 50".utf8).write(to: workspace.appendingPathComponent("notes.txt"))
        opened.endConversation()
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.appendingPathComponent("notes.txt").path),
                      "Closing the design keeps its cached workspace.")

        // The design reopens after LAD relaunches.
        let reopened = CodexService(sessions: AgentSessionCache(directory: cache.directory))
        _ = try await reopened.generate(design: design, prompt: "Add mounting holes", current: nil,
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
    func testCopiesAndOtherDesignsAtTheSamePathStartTheirOwnConversations() async throws {
        let cache = AgentSessionCache(directory: try cacheDirectory())
        let fixture = try FakeCodex(responseJSON: try reply("Ready."), delay: 0.01, resumable: true)
        defer { fixture.remove() }
        let original = AgentConversationKey(path: "/Designs/Bracket.lad", projectID: UUID())
        let copy = AgentConversationKey(path: "/Designs/Bracket copy.lad", projectID: original.projectID)
        let replacement = AgentConversationKey(path: original.path, projectID: UUID())
        var workspaces: [URL] = []
        for design in [original, copy, replacement] {
            let service = CodexService(sessions: cache)
            _ = try await service.generate(design: design, prompt: "Analyze the board", current: nil, history: [],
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
        let design = AgentConversationKey(path: "/Designs/Bracket.lad", projectID: UUID())
        let first = try FakeCodex(responseJSON: try reply("Ready."), delay: 0.01, resumable: true)
        defer { first.remove() }
        let opened = CodexService(sessions: cache)
        _ = try await opened.generate(design: design, prompt: "Analyze the board", current: nil, history: [],
            executable: first.executable.path, model: "", onProgress: { _ in })
        let original = try workingDirectory(first)
        opened.endConversation()

        // The agent no longer has the session.
        let second = try FakeCodex(responseJSON: try reply("Ready."), delay: 0.01, resumable: false)
        defer { second.remove() }
        let reopened = CodexService(sessions: cache)
        _ = try await reopened.generate(design: design, prompt: "Add mounting holes", current: nil, history: [],
            executable: second.executable.path, model: "", onProgress: { _ in })
        XCTAssertEqual(try threadMethods(second), ["thread/resume", "thread/start"])
        let replacement = try workingDirectory(second)
        XCTAssertNotEqual(replacement, original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertEqual(cache.entries.map(\.workspace), [replacement.lastPathComponent])
        reopened.endConversation()
    }

    @MainActor
    func testEntriesExpireAfterThirtyDaysUnused() throws {
        let clock = TestClock()
        let cache = AgentSessionCache(directory: try cacheDirectory(), now: { clock.date })
        let design = AgentConversationKey(path: "/Designs/Bracket.lad", projectID: UUID())
        try cache.store(conversation(in: cache, session: "s1"), for: design)
        clock.advance(days: 29)
        XCTAssertEqual(cache.conversation(for: design, vendor: .codex)?.sessionID, "s1",
                       "Opening a design does not count as using its conversation.")
        clock.advance(days: 2)
        XCTAssertNil(cache.conversation(for: design, vendor: .codex))
        XCTAssertTrue(cache.entries.isEmpty)
    }

    @MainActor
    func testLeastRecentlyUsedEntriesBeyondTheLimitAreDropped() async throws {
        let clock = TestClock()
        let directory = try cacheDirectory()
        let cache = AgentSessionCache(directory: directory, maximumEntries: 2, now: { clock.date })
        let designs = (0..<3).map { AgentConversationKey(path: "/Designs/\($0).lad", projectID: UUID()) }
        let conversations = try (0..<3).map { try conversation(in: cache, session: "s\($0)") }
        for index in [0, 1, 0, 2] {
            clock.advance(days: 1)
            cache.store(conversations[index], for: designs[index])
        }
        XCTAssertEqual(cache.entries.map(\.key), [designs[2], designs[0]],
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
    func testRenamedDesignKeepsItsConversation() throws {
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
        let design = AgentConversationKey(path: "/Designs/Bracket.lad", projectID: UUID())
        try cache.store(conversation(in: cache, session: "s1"), for: design)
        XCTAssertNil(cache.conversation(for: design, vendor: .claude))
        XCTAssertNil(cache.conversation(for: design, vendor: .codex), "A design keeps one conversation with one agent.")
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
