import Foundation
import XCTest
@testable import LAD

/// An agent can leave an environment of tens of thousands of files in its
/// workspace, so the main thread only moves away what a conversation leaves.
@MainActor
final class AgentWorkspaceRemovalTests: XCTestCase {
    private let manager = FileManager.default

    func testADiscardedWorkspaceIsMovedAwayAtOnceAndRemovedInTheBackground() async throws {
        let directory = try folder(), outside = try folder(named: "outside")
        let workspace = try {
            let conversation = try AgentConversation(vendor: .claude, in: directory)
            try installEnvironment(in: conversation.workspace, linkingTo: outside)
            AgentWorkspaceRemoval.queue.suspend()
            return conversation.workspace
        }()
        let left = contents(directory)
        AgentWorkspaceRemoval.queue.resume()
        XCTAssertFalse(manager.fileExists(atPath: workspace.path))
        XCTAssertEqual(left.count, 1, "Nothing is removed on the main thread: \(left)")
        try await waitUntilEmpty(directory)
        try assertUntouched(outside)
    }

    func testAKeptWorkspaceLosesOnlyLADsFoldersAndTemporaryFiles() async throws {
        let directory = try folder(), outside = try folder(named: "outside")
        let workspace = try {
            let conversation = try AgentConversation(vendor: .codex, in: directory)
            conversation.keepsWorkspace = true
            try installEnvironment(in: conversation.workspace.appendingPathComponent("venv"), linkingTo: outside)
            try installEnvironment(in: conversation.workspace.appendingPathComponent("tmp"), linkingTo: outside)
            try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: conversation.workspace.appendingPathComponent("tmp").path)
            try manager.createSymbolicLink(at: conversation.workspace.appendingPathComponent("context"), withDestinationURL: outside)
            try Data("{}".utf8).write(to: conversation.workspace.appendingPathComponent("artifacts"))
            AgentWorkspaceRemoval.queue.suspend()
            return conversation.workspace
        }()
        let kept = contents(workspace), left = contents(directory)
        AgentWorkspaceRemoval.queue.resume()
        XCTAssertEqual(kept, ["venv"])
        XCTAssertEqual(left.count, 4, "Nothing is removed on the main thread: \(left)")
        try await waitUntilEmpty(directory, but: [workspace.lastPathComponent])
        try assertUntouched(outside)
    }

    /// Its task can still be ending when a design is closed and opened again.
    func testAConversationThatEndsLeavesTheFoldersOfTheSameWorkspaceReopened() async throws {
        let directory = try folder()
        var first: AgentConversation? = try AgentConversation(vendor: .codex, in: directory)
        first?.keepsWorkspace = true
        let workspace = try XCTUnwrap(first).workspace
        var second: AgentConversation? = try AgentConversation(vendor: .codex, workspace: workspace, sessionID: "s1")
        try second?.prepareForRequest()
        try manager.createDirectory(at: workspace.appendingPathComponent("context"), withIntermediateDirectories: false)
        first = nil
        XCTAssertEqual(contents(workspace), [".cache", "context", "tmp"])
        second = nil
        XCTAssertEqual(contents(workspace), [".cache"])
        try await waitUntilEmpty(directory, but: [workspace.lastPathComponent])
    }

    func testWhatARemovalLeftIsRemovedWhenTheCacheLoadsAgain() async throws {
        let directory = try folder(), outside = try folder(named: "outside")
        let cache = AgentSessionCache(directory: directory)
        try {
            let discarded = try AgentConversation(vendor: .claude, in: directory)
            try installEnvironment(in: discarded.workspace, linkingTo: outside)
            let kept = try AgentConversation(vendor: .claude, in: directory)
            kept.sessionID = "s1"
            try manager.createSymbolicLink(at: kept.workspace.appendingPathComponent("context"), withDestinationURL: outside)
            try Data("notes".utf8).write(to: kept.workspace.appendingPathComponent("notes.txt"))
            cache.store(kept, for: AgentConversationKey(path: "/Designs/Bracket.lad", projectID: UUID()))
            // LAD quits before the removal begins.
            AgentWorkspaceRemoval.queue.suspend()
        }()
        defer { AgentWorkspaceRemoval.queue.resume() }
        XCTAssertEqual(contents(directory).count, 4)
        let relaunched = AgentSessionCache(directory: directory)
        await relaunched.cleanup?.value
        let kept = try XCTUnwrap(relaunched.entries.first).workspace
        XCTAssertEqual(contents(directory), [kept, "sessions.json"].sorted())
        XCTAssertEqual(contents(directory.appendingPathComponent(kept)), ["notes.txt"])
        try assertUntouched(outside)
    }

    func testAWorkspaceThatCannotBeMovedIsRemovedWhereItIs() async throws {
        let directory = try folder()
        let workspace = try {
            let conversation = try AgentConversation(vendor: .claude, in: directory)
            try Data("notes".utf8).write(to: conversation.workspace.appendingPathComponent("notes.txt"))
            try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
            return conversation.workspace
        }()
        AgentWorkspaceRemoval.queue.sync {}
        XCTAssertEqual(contents(workspace), [], "Its folder alone cannot be removed.")
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
    }

    /// Package folders without write permission, one that cannot even be
    /// listed, and links to a folder and a file outside.
    private func installEnvironment(in folder: URL, linkingTo outside: URL) throws {
        let package = folder.appendingPathComponent("lib/site-packages/package"), closed = package.appendingPathComponent("closed")
        try manager.createDirectory(at: closed, withIntermediateDirectories: true)
        for file in [package.appendingPathComponent("module.py"), closed.appendingPathComponent("data")] {
            try Data("x".utf8).write(to: file)
            try manager.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        }
        try manager.createSymbolicLink(at: package.appendingPathComponent("folder"), withDestinationURL: outside)
        try manager.createSymbolicLink(at: package.appendingPathComponent("file"), withDestinationURL: outside.appendingPathComponent("file"))
        try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: closed.path)
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: package.path)
    }

    private func assertUntouched(_ outside: URL, line: UInt = #line) throws {
        XCTAssertEqual(try String(contentsOf: outside.appendingPathComponent("file"), encoding: .utf8), "theirs", line: line)
        XCTAssertEqual(try manager.attributesOfItem(atPath: outside.path)[.posixPermissions] as? Int, 0o555, line: line)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: outside.path)
    }

    private func contents(_ folder: URL) -> [String] { ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    private func waitUntilEmpty(_ folder: URL, but kept: [String] = [], line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while contents(folder) != kept, .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(contents(folder), kept, line: line)
    }

    /// The outside folder holds a file and cannot be written to.
    private func folder(named name: String = "Agents") throws -> URL {
        let folder = manager.temporaryDirectory.appendingPathComponent("LAD-WorkspaceRemoval-\(UUID().uuidString)/\(name)", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        if name == "outside" {
            try Data("theirs".utf8).write(to: folder.appendingPathComponent("file"))
            try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        }
        return folder
    }
}
