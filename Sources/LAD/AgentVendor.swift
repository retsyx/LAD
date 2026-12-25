import AppKit
import Foundation

/// The installed agent that performs a project's design requests. Each project
/// records its agent together with that agent's model and reasoning choice.
enum AgentVendor: String, Codable, CaseIterable, Sendable, Identifiable {
    case codex, claude

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .codex: return "Codex"
        case .claude: return "Claude"
        }
    }

    var setupMessage: String {
        switch self {
        case .codex: return CodexExecutable.setupMessage
        case .claude: return ClaudeExecutable.setupMessage
        }
    }

    /// An explicit (hidden) path preference is authoritative; otherwise the
    /// supported installations are discovered automatically.
    func configuredExecutable(defaults: UserDefaults) -> String {
        switch self {
        case .codex:
            return CodexExecutable.configuredPath(override: defaults.string(forKey: CodexExecutable.preferenceKey))
        case .claude:
            return ClaudeExecutable.configuredPath(override: defaults.string(forKey: ClaudeExecutable.preferenceKey))
        }
    }

    func resolveExecutable(_ requested: String) -> URL? {
        switch self {
        case .codex: return CodexExecutable.resolve(requested)
        case .claude: return ClaudeExecutable.resolve(requested)
        }
    }

    func isInstalled(defaults: UserDefaults) -> Bool { resolveExecutable(configuredExecutable(defaults: defaults)) != nil }

    private var preferenceKey: String {
        switch self {
        case .codex: return CodexExecutable.preferenceKey
        case .claude: return ClaudeExecutable.preferenceKey
        }
    }

    /// An explicit executable preference is authoritative even after its file
    /// disappears, so that agent remains a deliberate choice rather than being
    /// silently replaced by another installation or account.
    func isAvailable(defaults: UserDefaults) -> Bool {
        let explicit = defaults.string(forKey: preferenceKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !explicit.isEmpty || isInstalled(defaults: defaults)
    }
}

/// The agent for new designs. When both agents are installed, the user makes
/// one explicit choice, which Settings can change later; each design then
/// keeps its own agent selection.
enum AgentVendorPreference {
    static let preferenceKey = "agentVendor"
    static let changed = Notification.Name("LADAgentVendorPreferenceChanged")

    static func stored(defaults: UserDefaults) -> AgentVendor? {
        defaults.string(forKey: preferenceKey).flatMap(AgentVendor.init(rawValue:))
    }

    static func availableVendors(defaults: UserDefaults) -> Set<AgentVendor> {
        Set(AgentVendor.allCases.filter { $0.isAvailable(defaults: defaults) })
    }

    /// An explicit choice is authoritative, like an explicit executable path.
    /// Without one, a sole available agent is used; Codex remains the fallback.
    static func defaultVendor(stored: AgentVendor?, available: Set<AgentVendor>) -> AgentVendor {
        if let stored { return stored }
        if available.count == 1, let only = available.first { return only }
        return .codex
    }

    static func defaultVendor(defaults: UserDefaults) -> AgentVendor {
        defaultVendor(stored: stored(defaults: defaults), available: availableVendors(defaults: defaults))
    }

    static func needsChoice(stored: AgentVendor?, available: Set<AgentVendor>) -> Bool {
        stored == nil && available.count > 1
    }

    static func choose(_ vendor: AgentVendor, defaults: UserDefaults) {
        defaults.set(vendor.rawValue, forKey: preferenceKey)
        NotificationCenter.default.post(name: changed, object: nil)
    }
}

@MainActor
enum AgentVendorChoicePrompt {
    /// Ask once, at the first launch that finds both agents installed.
    static func presentIfNeeded() {
        let available = AgentVendorPreference.availableVendors(defaults: .standard)
        guard AgentVendorPreference.needsChoice(stored: AgentVendorPreference.stored(defaults: .standard), available: available) else { return }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Choose an agent for new designs"
        alert.informativeText = "Codex and Claude are both installed. Each design can switch agents later from the model menu."
        alert.addButton(withTitle: "Codex")
        alert.addButton(withTitle: "Claude")
        let response = alert.runModal()
        AgentVendorPreference.choose(response == .alertSecondButtonReturn ? .claude : .codex, defaults: .standard)
    }
}

/// A final response the agent completed before it went on to information added
/// to its task.
struct AgentTaskResponse: Sendable, Equatable {
    var data: Data
    /// How many of the task's additions the agent had taken in by then.
    var additions: Int
}

/// One private agent process and one task per LAD generation. Additional user
/// input joins that same task only after the agent acknowledges it.
protocol AgentTaskJob: AnyObject, Sendable {
    var canSteer: Bool { get }
    var currentTurnID: String? { get }
    /// The agent's own thread or session once the task has started or resumed
    /// it. It stays readable after the task ends so the design's next request
    /// can continue that conversation.
    var conversationID: String? { get }
    /// Whether the agent took this task's request into its conversation.
    var receivedRequest: Bool { get }
    /// The responses completed before the one `run` returns, oldest first.
    /// They stand even if the task then fails or stops.
    var earlierResponses: [AgentTaskResponse] { get }
    func run(input: Data, imagePaths: [String]) async throws -> Data
    func steer(text: String, imagePaths: [String]) async throws -> String
    func cancel()
    /// Task sandboxes start without network access, unless the request has it
    /// already. An allowed permission decision enables it for the rest of the task.
    func grantNetworkAccess(for operation: String)
    /// Takes that back at once. The commands that have it cannot lose it alone,
    /// so they and the agent end, and `run` throws `AgentNetworkAccessRevoked`.
    /// The agent's session stays for a task without network access to continue.
    func revokeNetworkAccess()
    /// How many of the messages added to this task the agent took in.
    var takenAdditions: Int { get }
    /// The web pages that searches found, as far as LAD decides what the agent
    /// reads. Codex reads the pages it asks for from its service's own copies.
    var foundWebPages: [String] { get }
    func addWebPages(namedIn text: String)
}

extension AgentTaskJob {
    var foundWebPages: [String] { [] }
    func addWebPages(namedIn text: String) {}
}

extension CodexAppServerJob: AgentTaskJob {}

struct AgentNetworkAccessRevoked: Error {}

/// The agent cannot continue the design's conversation, so the request can run
/// in a new one. Only the agent's own report decides this. Other failures leave
/// the conversation to continue, unless it keeps failing and a new session
/// completes the request.
struct AgentConversationUnavailable: LocalizedError {
    enum Reason: Sendable {
        /// The agent does not have the session to resume, or cannot give it
        /// LAD's current design instructions. Nothing was started.
        case missing
        /// The session's context stayed full after the agent's own compaction.
        case full
        /// The model's API refuses the session's history, so every turn that
        /// sends it fails the same way.
        case rejected
    }
    let reason: Reason
    let detail: String
    var errorDescription: String? {
        reason == .missing ? "The earlier design conversation could not be resumed. \(detail)" : detail
    }
}

/// One open design's continuing agent conversation and its private task
/// workspace. Each request resumes the agent's own thread or session in the
/// same workspace, so what the agent already read and analyzed stays in its
/// context. Once this Mac's session cache holds it, closing the design keeps
/// both for the design's next opening. Both end when its agent changes, the
/// agent cannot continue the conversation, or the cache drops it; any other
/// workspace is removed when the conversation closes.
final class AgentConversation: @unchecked Sendable {
    let vendor: AgentVendor
    let workspace: URL
    /// The agent's thread or session; nil until a task has started one.
    var sessionID: String?
    /// Set while the session cache refers to the workspace.
    var keepsWorkspace = false
    /// The design whose conversation it is; nil if it has no file, and once
    /// another conversation replaced this one.
    var project: AgentConversationKey?
    /// Whether an open design continues it. The agent of a request that was
    /// stopped by closing the design can still be ending.
    var isOpen = false
    /// Whether a request works in the session and its workspace, and the
    /// requests waiting for it to end.
    @MainActor private var isWorking = false
    @MainActor private var waiting: [CheckedContinuation<Void, Never>] = []
    /// The last message the design had saved before the first request that
    /// did not reach the session. The session's knowledge ends at the latest
    /// user message up to this one; nil while every request reached it.
    var unreceivedAfter: UUID?
    /// Requests in a row that failed in the session or could not resume it.
    var failedRequests = 0
    /// The digest of the guidance the session received last (`AgentGuidance`);
    /// nil when it is not known.
    var guidance: String?
    /// The pages that its web searches found (`AgentWebPages`).
    var webPages: [String] = []

    init(vendor: AgentVendor, in directory: URL = FileManager.default.temporaryDirectory) throws {
        self.vendor = vendor
        workspace = directory.appendingPathComponent("LAD-\(vendor.displayName)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    /// A cached conversation, which continues in its kept workspace.
    init(vendor: AgentVendor, workspace: URL, sessionID: String) throws {
        self.vendor = vendor
        self.workspace = workspace
        self.sessionID = sessionID
        keepsWorkspace = true
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    /// Returns when no other request works in the session. A stopped one does
    /// until its agent ended, for about a second at most, and only then is it
    /// known whether there is a session to continue.
    @MainActor func beginRequest() async {
        guard isWorking else { isWorking = true; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    @MainActor func endRequest() {
        if waiting.isEmpty { isWorking = false } else { waiting.removeFirst().resume() }
    }

    /// A kept workspace keeps only the agent's own files and environments:
    /// LAD restages its folders for every request, and the task's temporary
    /// files end with the conversation.
    deinit {
        let directory = workspace.deletingLastPathComponent()
        if !keepsWorkspace {
            // Its name is its own, so it can also be removed where it is.
            if !AgentWorkspaceRemoval.discard(workspace, in: directory) { AgentWorkspaceRemoval.removeLater(workspace) }
        } else {
            for name in Self.restagedFolders + ["tmp"] {
                AgentWorkspaceRemoval.discard(workspace.appendingPathComponent(name), in: directory)
            }
        }
    }

    /// LAD restages its own folders for every request; the agent's files and
    /// any isolated environments elsewhere in the workspace remain.
    static let restagedFolders = ["context", "artifacts", ".lad-tools"]

    func prepareForRequest() throws {
        let manager = FileManager.default
        for name in Self.restagedFolders {
            let url = workspace.appendingPathComponent(name)
            if (try? url.checkResourceIsReachable()) == true || (try? manager.destinationOfSymbolicLink(atPath: url.path)) != nil {
                try manager.removeItem(at: url)
            }
        }
        for name in ["tmp", ".cache"] {
            let url = workspace.appendingPathComponent(name, isDirectory: true)
            var info = stat()
            if lstat(url.path, &info) == 0, info.st_mode & S_IFMT != S_IFDIR { try manager.removeItem(at: url) }
            try manager.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }
}

/// Removes what agents leave behind. An environment an agent installed can hold
/// tens of thousands of files, so nothing waits for its removal.
enum AgentWorkspaceRemoval {
    /// Begins the name of what waits for its removal. If LAD quits before that,
    /// the session cache removes it when it next loads.
    static let prefix = "LAD-Removed-"
    static let queue = DispatchQueue(label: "LAD.agent-workspace-removal", qos: .utility)

    /// Moves an item, which may not exist, out of its place at once and removes
    /// it later. Returns false if it had to stay.
    @discardableResult
    static func discard(_ url: URL, in directory: URL) -> Bool {
        let discarded = directory.appendingPathComponent(prefix + UUID().uuidString)
        if rename(url.path, discarded.path) != 0 {
            if errno == ENOENT { return true }
            // A folder without write permission cannot change its parent.
            guard errno == EACCES, fchmodat(AT_FDCWD, url.path, 0o700, AT_SYMLINK_NOFOLLOW) == 0,
                  rename(url.path, discarded.path) == 0 else { return false }
        }
        removeLater(discarded)
        return true
    }

    static func removeLater(_ url: URL) { queue.async { remove(url) } }

    /// Removes a file, link or folder. Links are never followed. Package
    /// installs can leave folders without write permission, which need it first.
    static func remove(_ url: URL) {
        if (try? FileManager.default.removeItem(at: url)) != nil { return }
        guard let root = strdup(url.path) else { return }
        defer { free(root) }
        var paths = [root, nil]
        guard let tree = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return }
        while let entry = fts_read(tree) {
            if Int32(entry.pointee.fts_info) == FTS_D, entry.pointee.fts_statp.pointee.st_mode & S_IRWXU != S_IRWXU {
                fchmodat(AT_FDCWD, entry.pointee.fts_accpath, 0o700, AT_SYMLINK_NOFOLLOW)
            }
        }
        fts_close(tree)
        try? FileManager.default.removeItem(at: url)
    }
}

/// The messages an agent writes while it works. They show as it wrote them,
/// with any code. Agents report their reasoning and the output of tools apart
/// from messages, but can send the task's final answer, which is for LAD, as one.
enum AgentCommentary {
    /// A message's text without blank lines around it; nil when it is the
    /// final answer or, while more of it may arrive, could still become that.
    static func visibleText(_ raw: String, isComplete: Bool = true) -> String? {
        let lines = raw.firstIndex { !$0.isWhitespace }.map { raw[..<$0].lastIndex(where: \.isNewline).map(raw.index(after:)) ?? raw.startIndex }
        guard let lines, let last = raw.lastIndex(where: { !$0.isWhitespace }) else { return nil }
        let text = raw[lines...last]
        return isAnswer(text, isComplete: isComplete) ? nil : bounded(text)
    }

    /// The final answer is a JSON object and nothing else, or that in a code
    /// block. A part of one is not a message either.
    private static func isAnswer(_ text: Substring, isComplete: Bool) -> Bool {
        var object = text.drop(while: \.isWhitespace)
        let mark = object.first
        let fence = mark == "`" || mark == "~" ? object.prefix { $0 == mark } : ""
        if !fence.isEmpty {
            object = object[fence.endIndex...]
            guard fence.count >= 3 else { return !isComplete && object.isEmpty }
            guard let line = object.firstIndex(where: \.isNewline) else { return !isComplete && !object.contains("`") }
            object = object[line...].drop(while: \.isWhitespace)
        }
        guard object.first == "{" else { return !isComplete && object.isEmpty }
        switch object.dropFirst().first(where: { !$0.isWhitespace }) {
        case nil: return !isComplete
        case "\"", "}": break
        default: return false
        }
        guard let end = endOfObject(object) else { return true }
        let rest = object[end...].drop(while: \.isWhitespace)
        guard rest.allSatisfy({ $0 == mark }), !fence.isEmpty || rest.isEmpty else { return false }
        guard isComplete else { return true }
        let answer = (try? JSONSerialization.jsonObject(with: Data(object[..<end].utf8))) as? [String: Any]
        return answer?["status"] is String && answer?["message"] is String
    }

    /// Where the JSON object that a text starts with ends.
    private static func endOfObject(_ text: Substring) -> String.Index? {
        var depth = 0, isInString = false, isEscaped = false
        for index in text.utf8.indices {
            switch text.utf8[index] {
            case _ where isEscaped: isEscaped = false
            case UInt8(ascii: "\\") where isInString: isEscaped = true
            case UInt8(ascii: "\""): isInString.toggle()
            case UInt8(ascii: "{") where !isInString: depth += 1
            case UInt8(ascii: "}") where !isInString:
                depth -= 1
                if depth == 0 { return text.utf8.index(after: index) }
            default: break
            }
        }
        return nil
    }

    /// A design keeps messages of up to 1 MB (`ProjectStore`).
    static let maximumBytes = 1_000_000

    private static func bounded(_ text: Substring) -> String {
        guard text.utf8.count > maximumBytes else { return String(text) }
        let note = "\n\n[The rest of this message is too long to show.]"
        var end = text.utf8.index(text.startIndex, offsetBy: maximumBytes - note.utf8.count)
        while text.utf8[end] & 0xC0 == 0x80 { end = text.utf8.index(before: end) } // Never inside a character.
        return text[..<end] + note
    }
}
