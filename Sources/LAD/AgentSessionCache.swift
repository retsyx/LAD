import Foundation

/// One design's agent conversation on this Mac: the design's file and its
/// projectID together. A copy of the file gets its own conversation, and a
/// different design later saved at the same path never continues another's.
struct AgentConversationKey: Codable, Hashable, Sendable {
    var path: String
    var projectID: UUID
}

/// This Mac's record of designs' agent conversations, so a reopened design
/// continues its conversation in the same task workspace. The agents keep the
/// sessions themselves; an entry holds only their IDs. Entries unused for 30
/// days, or beyond the most recently used 1,000, are dropped, and workspaces no
/// entry refers to are removed when the cache loads. Deleting the cache only
/// costs continuity.
@MainActor
final class AgentSessionCache {
    struct Entry: Codable, Equatable {
        var key: AgentConversationKey
        var vendor: AgentVendor
        var sessionID: String
        /// The workspace folder's name in the cache directory.
        var workspace: String
        var lastUsed: Date
        /// The conversation's own `unreceivedAfter`, `failedRequests`,
        /// `guidance` and `webPages`.
        var unreceivedAfter: UUID?
        var failedRequests: Int?
        var guidance: String?
        var webPages: [String]?
    }

    /// The app enables its cache once at launch, before any design opens.
    /// Other hosts, including tests, have none unless they create their own.
    static var shared: AgentSessionCache?
    static let retention: TimeInterval = 30 * 24 * 60 * 60

    nonisolated static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LAD/Agents", isDirectory: true)
    }

    let directory: URL
    let maximumEntries: Int
    /// Removes the workspaces no entry referred to when the cache loaded, and
    /// what LAD quit before it had removed.
    private(set) var cleanup: Task<Void, Never>?
    private let now: @Sendable () -> Date
    /// Most recently used first.
    private(set) var entries: [Entry] = []
    /// The conversations still in memory: those of open designs, and of closed
    /// ones whose agent is still ending.
    private var conversations: [InMemory] = []
    private struct InMemory { weak var conversation: AgentConversation? }
    private var indexURL: URL { directory.appendingPathComponent("sessions.json") }

    /// No conversation uses an unreferenced workspace before the cache that
    /// would hand it out exists, so loading can remove those workspaces.
    init(directory: URL = defaultDirectory, maximumEntries: Int = 1_000, now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.maximumEntries = maximumEntries
        self.now = now
        let manager = FileManager.default
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let data = try? Data(contentsOf: indexURL), let saved = try? JSONDecoder().decode([Entry].self, from: data) {
            entries = saved
        }
        if prune() { save() }
        let kept = Set(entries.map(\.workspace))
        let unused = ((try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey])) ?? []).filter {
            let isWorkspace = (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true && !kept.contains($0.lastPathComponent)
            return isWorkspace || $0.lastPathComponent.hasPrefix(AgentWorkspaceRemoval.prefix)
        }
        if !unused.isEmpty {
            cleanup = Task.detached(priority: .utility) { for url in unused { AgentWorkspaceRemoval.remove(url) } }
        }
    }

    /// The design's conversation with this agent, if this Mac still has it.
    func conversation(for key: AgentConversationKey, vendor: AgentVendor) -> AgentConversation? {
        var changed = prune()
        defer { if changed { save() } }
        let index = entries.firstIndex { $0.key == key }
        let workspace = index.map { entries[$0].workspace }
        if let conversation = conversations.lazy.compactMap(\.conversation).first(where: {
            $0.project == key || $0.workspace.lastPathComponent == workspace
        }) {
            // Another open design continues it, so this one needs its own.
            guard !conversation.isOpen else { return nil }
            if conversation.vendor == vendor { return conversation }
            conversation.project = nil
            conversation.keepsWorkspace = false
        }
        guard let index else { return nil }
        let entry = entries[index]
        // A design keeps one conversation with one agent.
        if entry.vendor == vendor, let conversation = try? AgentConversation(vendor: vendor,
            workspace: directory.appendingPathComponent(entry.workspace, isDirectory: true), sessionID: entry.sessionID) {
            conversation.unreceivedAfter = entry.unreceivedAfter
            conversation.failedRequests = entry.failedRequests ?? 0
            conversation.guidance = entry.guidance
            conversation.webPages = entry.webPages ?? []
            use(conversation, for: key)
            return conversation
        }
        entries.remove(at: index)
        changed = true
        return nil
    }

    /// The conversation is this design's from now on, also before the agent has
    /// a session to keep.
    func use(_ conversation: AgentConversation, for key: AgentConversationKey) {
        conversation.project = key
        conversations.removeAll { $0.conversation == nil || $0.conversation === conversation }
        conversations.append(InMemory(conversation: conversation))
    }

    /// Keeps the conversation's session for the design's next opening, under
    /// the design's current file; a renamed design keeps its workspace.
    func store(_ conversation: AgentConversation, for key: AgentConversationKey) {
        use(conversation, for: key)
        guard let sessionID = conversation.sessionID else { return }
        let workspace = conversation.workspace.lastPathComponent
        entries.removeAll { $0.key == key || $0.workspace == workspace }
        entries.insert(Entry(key: key, vendor: conversation.vendor, sessionID: sessionID, workspace: workspace, lastUsed: now(),
                             unreceivedAfter: conversation.unreceivedAfter,
                             failedRequests: conversation.failedRequests == 0 ? nil : conversation.failedRequests,
                             guidance: conversation.guidance,
                             webPages: conversation.webPages.isEmpty ? nil : conversation.webPages), at: 0)
        conversation.keepsWorkspace = true
        _ = prune()
        save()
    }

    /// Drops a conversation that will not continue.
    func forget(_ conversation: AgentConversation) {
        let count = entries.count
        entries.removeAll { $0.workspace == conversation.workspace.lastPathComponent }
        if entries.count != count { save() }
    }

    /// Drops entries past their retention or beyond the most recently used.
    private func prune() -> Bool {
        let cutoff = now().addingTimeInterval(-Self.retention)
        let kept = Array(entries.sorted { $0.lastUsed > $1.lastUsed }.filter { $0.lastUsed > cutoff }.prefix(maximumEntries))
        defer { entries = kept }
        return kept != entries
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }
}
