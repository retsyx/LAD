import Combine
import Foundation

/// Per-design execution history. Only Tool Activity observes this stream;
/// document saving receives explicit dirty/save callbacks instead of forwarding
/// every tool update through the workspace's observable state.
@MainActor
final class ProjectActivityStore: ObservableObject {
    @Published private(set) var tasks: [ProjectTaskAudit] = []
    private(set) var activeTaskID: UUID?
    let images = ProjectActivityImages()

    var onChange: (() -> Void)?
    var onSaveRequested: (() -> Void)?
    private var saveTask: Task<Void, Never>?

    deinit { saveTask?.cancel() }

    func beginCodex(userMessageID: UUID, agent: AgentVendor? = nil, model: String, effort: String) {
        let task = ProjectTaskAudit(userMessageID: userMessageID, agent: agent?.rawValue, model: model, reasoningEffort: effort)
        tasks.append(task)
        activeTaskID = task.id
    }

    func beginExternal(id: UUID, client: ProjectExternalAgentIdentity, request: String,
                       model: String?, effort: String?) throws {
        guard tasks.count < 10_000 else {
            throw LADError.message("The design is unavailable for another agent task.")
        }
        let task = ProjectTaskAudit(id: id, model: model, reasoningEffort: effort, externalClient: client, request: request)
        try ProjectStore.validateTaskAudits([task], messages: [])
        tasks.append(task)
    }

    func task(id: UUID) -> ProjectTaskAudit? { tasks.first { $0.id == id } }

    func record(_ incoming: ProjectActivityEvent, taskID: UUID? = nil) {
        guard let id = taskID ?? activeTaskID, let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        var event = ProjectStore.savable(incoming)
        event.imageData = nil
        if event.category == "tool", event.status == "completed", let image = incoming.imageData {
            if ProjectActivityEvent.savedImageTools.contains(event.title) {
                if ProjectActivityEvent.isSavedImage(image) { event.imageData = image }
            } else if event.title == "imageView" {
                images.store(image, for: ProjectActivityImageKey(taskID: id, eventID: event.id))
            }
        }
        if let item = tasks[index].events.firstIndex(where: { $0.id == event.id }) {
            let previous = tasks[index].events[item]
            event.date = previous.date
            if event.input == nil { event.input = previous.input }
            if event.output == nil { event.output = previous.output }
            if event.files == nil { event.files = previous.files }
            if event.imageData == nil, event.category == "tool",
               ProjectActivityEvent.savedImageTools.contains(event.title) { event.imageData = previous.imageData }
            guard previous != event else { return }
            tasks[index].events[item] = event
        } else { tasks[index].events.append(event) }
        onChange?()
        scheduleSave()
    }

    /// Steering may be acknowledged just after the initiating task completes.
    /// Its captured audit ID still owns the accepted supplemental message.
    func acknowledgeSteering(taskID: UUID, requestID: UUID, messageID: UUID, content: String, turn: String) {
        guard let index = tasks.firstIndex(where: { $0.id == taskID }) else { return }
        tasks[index].additionalUserMessageIDs = (tasks[index].additionalUserMessageIDs ?? []) + [messageID]
        tasks[index].events.append(ProjectActivityEvent(id: "steer:\(requestID.uuidString)", category: "steering",
            title: "Additional design information sent", status: "completed", input: content,
            output: "Accepted by task turn \(turn)."))
    }

    func finishActive(status: String) {
        guard let id = activeTaskID, let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        finish(index: index, status: status)
        activeTaskID = nil
    }

    @discardableResult
    func finishExternal(id: UUID, status: String) -> Bool {
        guard let index = tasks.firstIndex(where: { $0.id == id }),
              tasks[index].externalClient != nil, tasks[index].status == "running" else { return false }
        finish(index: index, status: status)
        return true
    }

    func isRunningExternal(id: UUID) -> Bool {
        tasks.contains { $0.id == id && $0.externalClient != nil && $0.status == "running" }
    }

    func externalReceipt(clientID: String, key: String) -> ProjectTaskAudit? {
        tasks.first { $0.externalClient?.clientID == clientID && $0.commitKey == key }
    }

    /// Called synchronously after the design accepts the validated candidate.
    func recordExternalCommit(taskID: UUID, revisionID: UUID, key: String, artifactID: String) {
        guard let index = tasks.firstIndex(where: { $0.id == taskID }) else { return }
        tasks[index].committedRevisionID = revisionID
        tasks[index].commitKey = key
        tasks[index].commitArtifactID = artifactID
        tasks[index].status = "completed"
        tasks[index].finishedAt = Self.finishDate(of: tasks[index])
    }

    func restore(_ saved: [ProjectTaskAudit] = []) {
        images.reset()
        replaceTasks(with: saved)
    }

    /// Shows a newer file's tasks. The images of this session's tasks stay.
    func replaceTasks(with saved: [ProjectTaskAudit]) {
        cancelPendingSave()
        activeTaskID = nil
        tasks = saved.map(Self.stopped)
    }

    /// Takes in the tasks another Mac ran, while those running here go on.
    func updateTasks(from saved: [ProjectTaskAudit]) {
        let running = Dictionary(tasks.filter { $0.status == "running" }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let updated = saved.map { running[$0.id] ?? Self.stopped($0) }
        if tasks != updated { tasks = updated }
    }

    private static func stopped(_ task: ProjectTaskAudit) -> ProjectTaskAudit {
        guard task.status == "running" else { return task }
        var task = task
        task.status = "interrupted"
        task.finishedAt = finishDate(of: task)
        for item in task.events.indices where task.events[item].status == "running" { task.events[item].status = "interrupted" }
        return task
    }

    /// Any immediate document snapshot includes all audit edits, so its save
    /// consumes the pending activity timer as well.
    func cancelPendingSave() {
        saveTask?.cancel()
        saveTask = nil
    }

    private func finish(index: Int, status: String) {
        for item in tasks[index].events.indices where tasks[index].events[item].status == "running" {
            tasks[index].events[item].status = status == "completed" ? "interrupted" : status
        }
        tasks[index].status = status
        tasks[index].finishedAt = Self.finishDate(of: tasks[index])
    }

    /// Now, but never before the task started: the clock may have stepped back
    /// since, or another Mac's clock may be ahead of this one's.
    private static func finishDate(of task: ProjectTaskAudit) -> Date { max(task.startedAt, Date()) }

    private func scheduleSave() {
        guard saveTask == nil else { return }
        saveTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            self.saveTask = nil
            self.onSaveRequested?()
        }
    }
}
