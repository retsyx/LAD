import AppKit

/// How a design answers its agents' requests for permission.
enum AgentPermissionPolicy: String, Codable, CaseIterable, Sendable {
    case ask
    case alwaysAllow
    case alwaysDeny

    var title: String {
        switch self {
        case .ask: return "Ask each time"
        case .alwaysAllow: return "Always allow"
        case .alwaysDeny: return "Always deny"
        }
    }

    var symbol: String {
        switch self {
        case .ask: return "hand.raised"
        case .alwaysAllow: return "checkmark.shield"
        case .alwaysDeny: return "xmark.shield"
        }
    }
}

/// This Mac's record of the designs that do not ask each time. It is never part
/// of a design, so a design cannot bring permissions with it. Like the agent
/// conversations, a choice belongs to the design's file and projectID together:
/// a copy of the file starts without one. Whatever is missing or unreadable
/// means asking each time.
struct AgentPermissionChoices {
    private struct Entry: Codable {
        var project: AgentConversationKey
        var choice: AgentPermissionPolicy
    }

    static var defaultURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("LAD/permissions.json")
    }

    /// Without a file, choices last only as long as this value.
    private let url: URL?
    private var choices: [AgentConversationKey: AgentPermissionPolicy] = [:]
    var isEmpty: Bool { choices.isEmpty }

    init(url: URL? = nil) {
        self.url = url
        guard let url, let data = try? Data(contentsOf: url),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return }
        for value in entries {
            // One entry that cannot be read does not cost the others.
            guard JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value),
                  let entry = try? JSONDecoder().decode(Entry.self, from: data), entry.choice != .ask else { continue }
            choices[entry.project] = entry.choice
        }
    }

    subscript(project: AgentConversationKey) -> AgentPermissionPolicy {
        get { choices[project] ?? .ask }
        set {
            guard newValue != self[project] else { return }
            choices[project] = newValue == .ask ? nil : newValue
            save()
        }
    }

    mutating func removeAll() {
        choices = [:]
        save()
    }

    private func save() {
        guard let url else { return }
        let manager = FileManager.default
        do {
            guard !choices.isEmpty else { throw CocoaError(.fileNoSuchFile) }
            let entries = choices.map { Entry(project: $0.key, choice: $0.value) }.sorted { ($0.project.path, $0.project.projectID.uuidString) < ($1.project.path, $1.project.projectID.uuidString) }
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(entries).write(to: url, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            // A record that no longer holds must not come back at the next launch.
            try? manager.removeItem(at: url)
        }
    }
}

/// An open design, whose choice answers its agents' requests. It follows the
/// design's file. Windows that show the same file share its choice; a design
/// without a file keeps its own until it has one.
@MainActor
final class AgentPermissionProject {
    fileprivate(set) var file: AgentConversationKey?
    fileprivate var choiceWithoutFile = AgentPermissionPolicy.ask
    fileprivate var onEnd: (@Sendable () -> Void)?
    /// The windows that show the design, the one used last first. Without
    /// this, its questions show outside any window.
    var windows: (@MainActor () -> [NSWindow])?

    nonisolated init() {}

    init(windows: (@MainActor () -> [NSWindow])?) { self.windows = windows }

    deinit { onEnd?() }

    fileprivate func isSame(as other: AgentPermissionProject) -> Bool { self === other || file != nil && file == other.file }
}

extension AgentPermissionController {
    func choice(for project: AgentPermissionProject) -> AgentPermissionPolicy {
        project.file.map { choices[$0] } ?? project.choiceWithoutFile
    }

    /// Waiting requests of the design are answered by the new choice, or keep
    /// waiting. Unless it allows, a running task loses its network access.
    func choose(_ choice: AgentPermissionPolicy, for project: AgentPermissionProject) {
        guard choice != self.choice(for: project) else { return }
        objectWillChange.send()
        store(choice, for: project)
        if choice != .alwaysAllow { revokeAccess { $0.isSame(as: project) } }
        answerByChoice()
    }

    /// Every design asks each time again, whether or not it is open. That
    /// includes a request the user allowed by itself.
    func resetAll() {
        objectWillChange.send()
        choices.removeAll()
        for project in projects.allObjects { project.choiceWithoutFile = .ask }
        revokeAccess { _ in true }
    }

    var canReset: Bool {
        !choices.isEmpty || !accesses.isEmpty || projects.allObjects.contains { $0.choiceWithoutFile != .ask }
    }

    /// The design has this file now. Its first one takes the choice made before,
    /// and a renamed or moved one keeps its choice. When the window goes on with
    /// another design, that design's own choice applies.
    func follow(_ file: AgentConversationKey?, for project: AgentPermissionProject) {
        let former = project.file
        guard former != file else { return }
        objectWillChange.send()
        let choice = self.choice(for: project)
        // Another window of the design may have followed the file already.
        let isFollowed = projects.allObjects.contains { $0 !== project && $0.file != nil && $0.file == file }
        project.file = file
        project.choiceWithoutFile = .ask
        if let file, !isFollowed, former == nil ? choice != .ask : former?.projectID == file.projectID {
            if let former { choices[former] = .ask }
            choices[file] = choice
        }
        projects.add(project)
        if choice == .alwaysAllow, self.choice(for: project) != .alwaysAllow { revokeAccess { $0 === project } }
        answerByChoice()
    }

    /// A design saved over this file is another copy, which has no choice yet.
    func forget(_ file: AgentConversationKey) {
        let project = AgentPermissionProject()
        project.file = file
        choose(.ask, for: project)
    }

    private func store(_ choice: AgentPermissionPolicy, for project: AgentPermissionProject) {
        if let file = project.file { choices[file] = choice; return }
        project.choiceWithoutFile = choice
        projects.add(project)
        project.onEnd = { [weak self] in Task { @MainActor in self?.objectWillChange.send() } }
    }
}
