import Darwin
import Foundation

/// A lost acknowledgement is not proof that the additional information was
/// rejected. The queue must pause instead of silently replaying uncertain input.
enum CodexSteeringError: LocalizedError {
    /// The task takes no more information; nothing was sent.
    case unavailable
    case rejected(String)
    case uncertain(String)

    var mayHaveBeenAccepted: Bool {
        if case .uncertain = self { return true }
        return false
    }
    var errorDescription: String? {
        switch self {
        case .unavailable: return "The running task ended before it received this request. It remains queued."
        case .rejected(let detail): return "The running task did not accept this request. It remains queued.\n\n\(detail)"
        case .uncertain(let detail): return "Delivery to the running task could not be confirmed. The request remains queued; review the result before resuming.\n\n\(detail)"
        }
    }
}

/// One private app-server process per LAD generation. It starts the design's
/// thread, or resumes it so the agent keeps its earlier context, and runs one
/// turn. The input pipe stays open so additional information can steer it.
final class CodexAppServerJob: @unchecked Sendable {
    private enum Purpose: Equatable { case initialize, configuration, threadStart, instructionsUpdate, turnStart, steer, interrupt }
    private struct PendingRPC {
        var purpose: Purpose
        var deadline: SuspendingClock.Instant?
        var expectedTurnID: String?
        var continuation: CheckedContinuation<String, Error>?
    }
    private enum Terminal {
        case completed(Data), failed(String), signInRequired(String), contextFull(String), interrupted
    }
    private struct Message {
        var text: String
        var phase: String?
    }

    private let process = Process()
    private lazy var pipes = AgentProcessPipes(process)
    private let lock = NSLock()
    private var cancelled = false
    /// It was stopped to take back its network access.
    private var revoked = false
    private var canceledAt: SuspendingClock.Instant?
    private var running = false
    private var finished = false
    /// The app-server no longer reads what LAD writes.
    private var inputClosed = false
    private var threadID: String?
    private var turnID: String?
    /// The started or resumed thread; unlike `threadID`, kept after shutdown.
    private var establishedThreadID: String?
    /// The thread took the request into a turn.
    private var startedTurn = false
    /// Turn sandboxes have no network access until a permission grant.
    private var networkAccess: Bool
    private var networkRestartPending = false
    private var networkOperation = ""
    private var terminal: Terminal?
    private var completedAt: SuspendingClock.Instant?
    private var completedResponses: [AgentTaskResponse] = []
    /// The IDs LAD gave the information it added to the turn.
    private var additionIDs = Set<String>()
    private var takenAdditionCount = 0
    private var nextRequestID = 1
    private var pending: [Int: PendingRPC] = [:]
    private var outbound: [Data] = []
    private var publishedAvailability = false
    private let directory: URL
    private let activityWorkspace: CADAgentWorkspace?
    private let model: String
    private let effort: String?
    private let schema: Data
    /// LAD's tools, as `CADAgentBridge.codexServer` describes them.
    private let server: [String: Any]
    private let instructions: String
    private let resumeThreadID: String?
    /// The instructions to add to a resumed thread that holds other ones.
    private let instructionsUpdate: String?
    private let onProgress: @Sendable (String) -> Void
    private let onMessage: @Sendable (CodexProgressMessage) -> Void
    private let onActivity: @Sendable (ProjectActivityEvent) -> Void
    private let onSteeringAvailability: @Sendable (Bool) -> Void
    private let onEarlierResponse: @Sendable () -> Void
    // Stream state below is touched only by the utility I/O thread.
    private var serverName = "lad"
    private var lines = AgentLineBuffer(maximumBytes: CodexAppServerJob.maximumEventBytes)
    private var messages: [String: Message] = [:]
    private var emittedCommentary: [String: (text: String, date: Date)] = [:]
    private var activityStarts: [String: Date] = [:]
    private var commandOutputs: [String: String] = [:]
    private var commandItems: [String: [String: Any]] = [:]
    private var commandOutputBytes = 0
    private var incompleteCommands = Set<String>()
    private var lastCommandUpdate: [String: Date] = [:]
    /// Plans with steps left, by the thread they are for.
    private var unfinishedPlans: [(thread: String, event: ProjectActivityEvent)] = []
    private var finalResponse: String?
    private var finalResponseID: String?
    /// Final messages that already are earlier responses.
    private var earlierResponseIDs = Set<String>()
    private var receivedAdditions = Set<String>()
    /// Codex features that offer tools outside the task's sandbox, or that
    /// would add servers to the user's configuration.
    private static let featuresOutsideTheSandbox = ["apps", "plugins", "browser_use", "browser_use_external",
                                                    "computer_use", "in_app_browser", "skill_mcp_dependency_install"]
    private static let maximumEventBytes = 32_000_000
    private static let maximumFinalBytes = 4_000_000

    init(executable: URL, arguments: [String], directory: URL, model: String, effort: String?, schema: Data,
         server: [String: Any], instructions: String = "", resumeThreadID: String? = nil, instructionsUpdate: String? = nil,
         networkAccess: Bool = false,
         onProgress: @escaping @Sendable (String) -> Void,
         onMessage: @escaping @Sendable (CodexProgressMessage) -> Void,
         onActivity: @escaping @Sendable (ProjectActivityEvent) -> Void,
         onSteeringAvailability: @escaping @Sendable (Bool) -> Void,
         onEarlierResponse: @escaping @Sendable () -> Void = {},
         environment overrides: [String: String]) {
        self.directory = directory
        activityWorkspace = try? CADAgentWorkspace(directory: directory)
        self.model = model
        self.effort = effort
        self.schema = schema
        self.server = server
        self.instructions = instructions
        self.resumeThreadID = resumeThreadID
        self.instructionsUpdate = instructionsUpdate
        self.networkAccess = networkAccess
        self.onProgress = onProgress
        self.onMessage = onMessage
        self.onActivity = onActivity
        self.onSteeringAvailability = onSteeringAvailability
        self.onEarlierResponse = onEarlierResponse
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        var environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        environment["PATH"] = [executable.deletingLastPathComponent().path, environment["PATH"] ?? "/usr/bin:/bin",
                               "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin"].joined(separator: ":")
        environment["NO_COLOR"] = "1"
        environment.merge(overrides) { _, new in new }
        process.environment = environment
        _ = pipes
    }

    var canSteer: Bool {
        lock.lock(); defer { lock.unlock() }
        return !cancelled && !finished && !inputClosed && terminal == nil && threadID != nil && turnID != nil
    }
    var currentTurnID: String? {
        lock.lock(); defer { lock.unlock() }
        return !cancelled && !finished && terminal == nil ? turnID : nil
    }
    var conversationID: String? {
        lock.lock(); defer { lock.unlock() }
        return establishedThreadID
    }
    var receivedRequest: Bool {
        lock.lock(); defer { lock.unlock() }
        return startedTurn
    }
    var takenAdditions: Int {
        lock.lock(); defer { lock.unlock() }
        return takenAdditionCount
    }
    var earlierResponses: [AgentTaskResponse] {
        lock.lock(); defer { lock.unlock() }
        return completedResponses
    }

    /// The app-server resolves each image file directly. Media bytes never
    /// become text or JSON base64 in LAD's bounded design request.
    private static func userInput(text: String, imagePaths: [String]) -> [[String: Any]] {
        var input: [[String: Any]] = []
        if !text.isEmpty { input.append(["type": "text", "text": text, "text_elements": []]) }
        input.append(contentsOf: imagePaths.map { ["type": "localImage", "path": $0] })
        return input
    }

    func run(input: Data, imagePaths: [String] = []) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { [self] in
                do {
                    let data = try execute(input: input, imagePaths: imagePaths)
                    continuation.resume(returning: data)
                } catch {
                    lock.lock(); let revoked = revoked; lock.unlock()
                    continuation.resume(throwing: revoked && error is CancellationError ? AgentNetworkAccessRevoked() : error)
                }
            }
        }
    }

    /// The acknowledgement is authoritative even if turn/completed arrives
    /// while the response is in flight. No new thread or turn is created.
    func steer(text: String, imagePaths: [String] = []) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            guard !cancelled, !finished, !inputClosed, terminal == nil, let threadID, let turnID else {
                lock.unlock()
                continuation.resume(throwing: CodexSteeringError.unavailable)
                return
            }
            do {
                let id = nextRequestID; nextRequestID += 1
                let additionID = UUID().uuidString
                let params: [String: Any] = ["threadId": threadID, "expectedTurnId": turnID,
                    "clientUserMessageId": additionID,
                    "input": Self.userInput(text: text, imagePaths: imagePaths)]
                let data = try Self.frame(["id": id, "method": "turn/steer", "params": params])
                pending[id] = PendingRPC(purpose: .steer, deadline: .now + .seconds(30),
                                          expectedTurnID: turnID, continuation: continuation)
                additionIDs.insert(additionID)
                outbound.append(data)
                lock.unlock()
                pipes.wake()
            } catch {
                lock.unlock()
                continuation.resume(throwing: error)
            }
        }
    }

    func cancel() { stop(revoking: false) }

    /// Codex gives a command its sandbox when it starts, and an interrupted
    /// turn leaves its commands running, so they are ended here.
    func revokeNetworkAccess() { stop(revoking: true) }

    private func stop(revoking: Bool) {
        lock.lock()
        guard !finished, !cancelled, !revoking || (networkAccess && terminal == nil) else { lock.unlock(); return }
        cancelled = true
        revoked = revoking
        canceledAt = .now
        let currentThread = threadID, currentTurn = turnID
        lock.unlock()
        pipes.wake()
        publishAvailability(false)
        if let currentThread, let currentTurn {
            try? enqueue("turn/interrupt", purpose: .interrupt,
                         params: ["threadId": currentThread, "turnId": currentTurn])
        }
        if revoking { DispatchQueue.global(qos: .userInitiated).async { [directory] in AgentTaskProcesses.end(in: directory) } }
        // First allow the protocol interrupt to stop commands/agents. Always
        // terminate a server that does not promptly honor it.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { [self] in
            lock.lock(); let shouldStop = running && !finished && process.isRunning; lock.unlock()
            if shouldStop { process.terminate() }
        }
    }

    /// An active turn's sandbox cannot change. Once the allowed decision has
    /// reached the agent, interrupt the turn and continue the same thread in a
    /// turn whose sandbox has network access. Later turns keep that access.
    func grantNetworkAccess(for operation: String) {
        lock.lock()
        guard !networkAccess, !cancelled, !finished, terminal == nil else { lock.unlock(); return }
        networkAccess = true
        networkOperation = operation
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { [self] in
            lock.lock()
            guard !cancelled, !finished, terminal == nil, !networkRestartPending,
                  let currentThread = threadID, let currentTurn = turnID else { lock.unlock(); return }
            networkRestartPending = true
            lock.unlock()
            publishAvailability(false)
            try? enqueue("turn/interrupt", purpose: .interrupt, params: ["threadId": currentThread, "turnId": currentTurn])
        }
    }

    static func networkContinuation(_ operation: String) -> String {
        "LAD interrupted this turn only to enable network access in its sandbox, because the user allowed this operation: \(operation)\nNetwork access is available for the rest of this task. Continue the current design request from where you stopped without repeating completed work, and rerun any command that was interrupted. Finish with the final response JSON as instructed."
    }

    private func execute(input: Data, imagePaths: [String]) throws -> Data {
        lock.lock()
        if cancelled { lock.unlock(); throw CancellationError() }
        do { try process.run(); running = true; lock.unlock() }
        catch { lock.unlock(); throw CodexError.failed("Could not start the design task: \(error.localizedDescription)") }
        defer { shutdown() }
        pipes.configure()
        try enqueue("initialize", purpose: .initialize, params: [
            "clientInfo": CodexAppServerClient.info(),
            "capabilities": ["experimentalApi": false]
        ])
        let prompt = String(decoding: input, as: UTF8.self)
        while true {
            try expireRequests()
            lock.lock()
            let isCancelled = cancelled
            let canceledAt = canceledAt
            let ending = terminal
            let endedAt = completedAt
            let awaitingSteer = pending.values.contains { $0.purpose == .steer }
            let requestDeadline = pending.values.compactMap(\.deadline).min()
            lock.unlock()
            let now = SuspendingClock.now
            if isCancelled, let canceledAt, now >= canceledAt + .milliseconds(350) { throw CancellationError() }
            if let ending, !awaitingSteer { return try terminalData(ending) }
            if ending != nil, awaitingSteer, let endedAt, now > endedAt + .seconds(5) {
                rejectPendingSteers("The task finished before acknowledging this information.")
                continue
            }
            let isOver = pipes.isOver
            if isOver || pipes.outputClosed {
                if isCancelled { throw CancellationError() }
                if let ending { return try terminalData(ending) }
            }
            if isOver {
                let status = process.isRunning ? "" : " with status \(process.terminationStatus)"
                let detail = String(decoding: pipes.stderrTail, as: UTF8.self)
                throw AgentSignIn.failure("The design task exited\(status).\n\n\(detail.isEmpty ? "The app-server connection closed before the design was complete." : String(detail.suffix(2_400)))")
            }
            // Wait for output, queued input, cancellation or exit; otherwise
            // wake only for the earliest timeout that the checks above apply.
            let deadline = [requestDeadline,
                            isCancelled ? canceledAt?.advanced(by: .milliseconds(350)) : nil,
                            ending != nil && awaitingSteer ? endedAt?.advanced(by: .seconds(5)) : nil,
                            pipes.overDeadline].compactMap { $0 }.min()
            try pipes.step(until: deadline, next: {
                lock.lock(); defer { lock.unlock() }
                return outbound.isEmpty ? nil : outbound.removeFirst()
            }, onOutput: { try consume($0, prompt: prompt, imagePaths: imagePaths) })
            if pipes.inputClosed {
                lock.lock(); inputClosed = true; lock.unlock()
                publishAvailability(false)
            }
        }
    }

    private func terminalData(_ terminal: Terminal) throws -> Data {
        lock.lock(); let isCancelled = cancelled; lock.unlock()
        if isCancelled { throw CancellationError() }
        switch terminal {
        case .completed(let data): return data
        case .failed(let message): throw CodexError.failed(message)
        case .signInRequired(let message): throw CodexError.signInRequired(message)
        case .contextFull(let message): throw AgentConversationUnavailable(reason: .full, detail: message)
        case .interrupted: throw CodexError.failed("The task was interrupted before the design was complete.")
        }
    }

    private func shutdown() {
        lock.lock()
        finished = true
        let remaining = pending.values.compactMap(\.continuation)
        pending.removeAll(); turnID = nil; threadID = nil
        let wasCancelled = cancelled
        lock.unlock()
        publishAvailability(false)
        // A stopped task's plans are canceled with it.
        if !wasCancelled { endPlans(completed: false) }
        for continuation in remaining {
            continuation.resume(throwing: CodexSteeringError.uncertain(wasCancelled ? "The task stopped before acknowledging the additional information." : "The task’s connection closed before acknowledging the additional information."))
        }
        pipes.shutdown { if process.isRunning { process.terminate() } }
        lock.lock(); running = false; let hadNetworkAccess = networkAccess; lock.unlock()
        // Permission ends with the task, also for commands that detached themselves.
        if hadNetworkAccess { AgentTaskProcesses.end(in: directory) }
    }

    private static func frame(_ object: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        data.append(10)
        return data
    }
    private func enqueue(_ method: String, purpose: Purpose, params: [String: Any]) throws {
        lock.lock(); defer { lock.unlock() }
        guard !finished else { return }
        let id = nextRequestID; nextRequestID += 1
        outbound.append(try Self.frame(["id": id, "method": method, "params": params]))
        pending[id] = PendingRPC(purpose: purpose, deadline: purpose == .interrupt ? nil : .now + .seconds(60))
        pipes.wake()
    }
    private func notification(_ method: String) throws {
        let data = try Self.frame(["method": method])
        lock.lock(); outbound.append(data); lock.unlock()
    }
    private func publishAvailability(_ value: Bool) {
        lock.lock()
        let changed = publishedAvailability != value
        publishedAvailability = value
        lock.unlock()
        if changed { onSteeringAvailability(value) }
    }
    private func expireRequests() throws {
        lock.lock()
        let expired = pending.filter { $0.value.deadline.map { $0 < .now } ?? false }
        for (id, _) in expired { pending.removeValue(forKey: id) }
        lock.unlock()
        for (_, request) in expired {
            if request.purpose == .steer {
                request.continuation?.resume(throwing: CodexSteeringError.uncertain("The additional information was not acknowledged."))
            } else if request.purpose != .interrupt {
                throw CodexError.failed("The connection timed out while starting the task. Check the installed app or CLI and its sign-in.")
            }
        }
    }
    private func rejectPendingSteers(_ message: String) {
        lock.lock()
        let steers = pending.filter { $0.value.purpose == .steer }
        for (id, _) in steers { pending.removeValue(forKey: id) }
        lock.unlock()
        for (_, request) in steers { request.continuation?.resume(throwing: CodexSteeringError.uncertain(message)) }
    }

    private func consume(_ chunk: Data, prompt: String, imagePaths: [String]) throws {
        try lines.append(chunk, oversized: oversizedEvent) { try receive($0, prompt: prompt, imagePaths: imagePaths) }
    }
    private func oversizedEvent() {
        onActivity(ProjectActivityEvent(id: "server:oversized:\(UUID().uuidString)", category: "diagnostic",
            title: "Oversized task event", status: "failed", output: "An app-server event exceeded 32 MB and could not be retained. This execution record is incomplete."))
    }

    private func receive(_ line: Data, prompt: String, imagePaths: [String]) throws {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
        if let method = object["method"] as? String {
            let params = object["params"] as? [String: Any] ?? [:]
            if let id = object["id"] { try answerServerRequest(id: id, method: method, params: params) }
            else { handleNotification(method, params: params) }
            return
        }
        guard let id = object["id"] as? Int else { return }
        lock.lock(); let request = pending.removeValue(forKey: id); lock.unlock()
        guard let request else { return }
        if let error = object["error"] as? [String: Any] {
            let message = CodexAppServerClient.errorMessage(error)
            if request.purpose == .steer {
                request.continuation?.resume(throwing: CodexSteeringError.rejected(message))
                return
            }
            if request.purpose == .interrupt { return }
            if resumeThreadID != nil, Self.isThreadUnavailable(error, purpose: request.purpose) {
                throw AgentConversationUnavailable(reason: .missing, detail: message)
            }
            throw Self.needsSignIn(error) ? CodexError.signInRequired(message) : .failed(message)
        }
        let result = object["result"] as? [String: Any] ?? [:]
        switch request.purpose {
        case .initialize:
            try notification("initialized")
            try enqueue("config/read", purpose: .configuration, params: ["cwd": directory.path, "includeLayers": false])
        case .configuration:
            guard let configuration = result["config"] as? [String: Any] else {
                throw CodexError.failed("The task returned an unreadable configuration.")
            }
            // The thread is saved by the app-server so a later request can
            // resume it. LAD's design instructions are developer instructions.
            // A resumed thread keeps those it started with, and takes these
            // when the agent compacts its context.
            var params: [String: Any] = ["cwd": directory.path, "sandbox": "workspace-write", "approvalPolicy": "never",
                                         "config": threadConfiguration(user: configuration)]
            if !instructions.isEmpty { params["developerInstructions"] = instructions }
            // A thread resumed without its model keeps the reasoning effort of
            // its last turn, also when this request asks for the default one.
            if !model.isEmpty { params["model"] = model }
            if let resumeThreadID {
                // The agent already holds its history; LAD needs only the thread.
                params["threadId"] = resumeThreadID
                params["excludeTurns"] = true
                try enqueue("thread/resume", purpose: .threadStart, params: params)
            } else {
                params["ephemeral"] = false
                params["experimentalRawEvents"] = false
                try enqueue("thread/start", purpose: .threadStart, params: params)
            }
        case .threadStart:
            guard let thread = result["thread"] as? [String: Any], let id = thread["id"] as? String, !id.isEmpty,
                  resumeThreadID == nil || id == resumeThreadID else {
                throw CodexError.failed("The task returned an unreadable session identifier.")
            }
            lock.lock(); threadID = id; establishedThreadID = id; lock.unlock()
            let resumed = resumeThreadID != nil
            onActivity(ProjectActivityEvent(id: "server:thread:\(id)", category: "lifecycle",
                title: resumed ? "Session resumed" : "Session started", status: "completed", output: "Thread \(id)"))
            onProgress("Creating your design…")
            if resumed, let instructionsUpdate {
                // A developer message stays in the thread for its later turns,
                // and compaction drops it for the thread's own instructions.
                try enqueue("thread/inject_items", purpose: .instructionsUpdate, params: ["threadId": id, "items": [
                    ["type": "message", "role": "developer", "content": [["type": "input_text", "text": instructionsUpdate]]]]])
            } else {
                try startTurn(threadID: id, input: Self.userInput(text: prompt, imagePaths: imagePaths))
            }
        case .instructionsUpdate:
            guard let resumeThreadID else { return }
            try startTurn(threadID: resumeThreadID, input: Self.userInput(text: prompt, imagePaths: imagePaths))
        case .turnStart:
            guard let turn = result["turn"] as? [String: Any], let id = turn["id"] as? String else {
                throw CodexError.failed("The task returned an unreadable turn identifier.")
            }
            lock.lock(); startedTurn = true; lock.unlock()
            activateTurn(id)
            if turn["status"] as? String != "inProgress" { completeTurn(turn) }
        case .steer:
            guard let accepted = result["turnId"] as? String, accepted == request.expectedTurnID else {
                request.continuation?.resume(throwing: CodexSteeringError.uncertain("The expected active task was not acknowledged."))
                return
            }
            request.continuation?.resume(returning: accepted)
        case .interrupt: break
        }
    }

    /// Whether Codex refused to resume the thread because it does not have it,
    /// which it says only in words, or to update its instructions because this
    /// release cannot. Other errors, such as a file that cannot be read or a
    /// damaged configuration, leave the thread to resume.
    private static func isThreadUnavailable(_ error: [String: Any], purpose: Purpose) -> Bool {
        switch purpose {
        case .threadStart: return (error["message"] as? String)?.contains("no rollout found for thread id") == true
        case .instructionsUpdate: return [-32600, -32601, -32602].contains(error["code"] as? Int)
        default: return false
        }
    }

    /// Codex tells it by a code, except that releases up to 0.150 had none for
    /// a service that answered 401.
    private static func needsSignIn(_ error: [String: Any]) -> Bool {
        if (error["data"] as? [String: Any])?["action"] as? String == "relogin" { return true }
        switch error["codexErrorInfo"] {
        case let code as String where code != "other": return code == "unauthorized"
        case let code as [String: Any]: return code.values.contains { ($0 as? [String: Any])?["httpStatusCode"] as? Int == 401 }
        default: return AgentSignIn.isRequired(by: error["message"] as? String ?? "")
        }
    }

    /// What a design task changes in the user's Codex configuration, for its
    /// own thread only. The user's servers, plugins and connected apps act
    /// outside the task's sandbox, so the thread and the agents it starts get
    /// LAD's tools alone. Live web search would open any page the agent names;
    /// the cached one stays, unless the user turned web search off.
    private func threadConfiguration(user: [String: Any]) -> [String: Any] {
        var servers = (user["mcp_servers"] as? [String: Any] ?? [:]).mapValues { _ in ["enabled": false] as [String: Any] }
        // Codex would merge a server of the user's that has the same name into LAD's.
        while servers[serverName] != nil { serverName += "_design" }
        servers[serverName] = server
        return ["mcp_servers": servers,
                "features": Dictionary(uniqueKeysWithValues: Self.featuresOutsideTheSandbox.map { ($0, false) }),
                "web_search": user["web_search"] as? String == "disabled" ? "disabled" : "cached"]
    }

    private func startTurn(threadID: String, input: [[String: Any]]) throws {
        guard let outputSchema = try JSONSerialization.jsonObject(with: schema) as? [String: Any] else { throw CodexError.resourcesMissing }
        lock.lock(); let network = networkAccess; lock.unlock()
        var params: [String: Any] = ["threadId": threadID, "input": input,
            "cwd": directory.path, "approvalPolicy": "never", "outputSchema": outputSchema,
            "sandboxPolicy": ["type": "workspaceWrite", "writableRoots": [directory.path], "networkAccess": network,
                              "excludeTmpdirEnvVar": true, "excludeSlashTmp": true]]
        if !model.isEmpty { params["model"] = model }
        if let effort, !effort.isEmpty { params["effort"] = effort }
        try enqueue("turn/start", purpose: .turnStart, params: params)
    }

    private func activateTurn(_ id: String) {
        lock.lock()
        let active = !cancelled && !finished && terminal == nil
        if active { turnID = id }
        lock.unlock()
        pipes.tookTask = true
        if canSteer { publishAvailability(true) }
    }
    private func handleNotification(_ method: String, params: [String: Any]) {
        lock.lock(); let rootThread = threadID; lock.unlock()
        let isRoot = params["threadId"] as? String == rootThread
        switch method {
        case "turn/started":
            if isRoot, let turn = params["turn"] as? [String: Any], let id = turn["id"] as? String { activateTurn(id) }
        case "turn/completed":
            guard let turn = params["turn"] as? [String: Any] else { return }
            if isRoot { completeTurn(turn) }
            else { endPlans(of: params["threadId"] as? String ?? "", completed: turn["status"] as? String == "completed") }
        case "item/started", "item/completed":
            guard let item = params["item"] as? [String: Any] else { return }
            handleItem(item, completed: method == "item/completed", root: isRoot, thread: params["threadId"] as? String ?? "")
        case "item/agentMessage/delta":
            guard isRoot, let id = params["itemId"] as? String, let delta = params["delta"] as? String else { return }
            if (messages[id]?.text.utf8.count ?? 0) + delta.utf8.count <= Self.maximumFinalBytes {
                messages[id, default: Message(text: "", phase: nil)].text += delta
            } else {
                onActivity(ProjectActivityEvent(id: "server:message-limit:\(id)", category: "diagnostic", title: "Task message exceeded its size limit", status: "failed"))
            }
            // Unknown-phase deltas might be the final answer. Wait for their
            // completed item before classifying them as commentary.
            if let message = messages[id], message.phase == "commentary" { emitCommentary(id, message: message, completed: false) }
        case "item/commandExecution/outputDelta":
            guard let id = params["itemId"] as? String, let delta = params["delta"] as? String else { return }
            let key = (params["threadId"] as? String ?? "") + ":" + id
            if commandOutputBytes + delta.utf8.count <= Self.maximumEventBytes {
                commandOutputs[key, default: ""] += delta; commandOutputBytes += delta.utf8.count
            } else if incompleteCommands.insert(key).inserted {
                onActivity(ProjectActivityEvent(id: "server:command-limit:\(key)", category: "diagnostic", title: "Command output exceeded its size limit", status: "failed", output: "The public command output exceeded LAD’s 32 MB buffer; this execution record is incomplete."))
            }
            if let item = commandItems[key], Date().timeIntervalSince(lastCommandUpdate[key] ?? .distantPast) >= 0.25 {
                lastCommandUpdate[key] = Date()
                var updated = item; updated["aggregatedOutput"] = commandOutputs[key] ?? ""
                emitActivity(updated, completed: false, thread: params["threadId"] as? String ?? "")
            }
        case "turn/plan/updated":
            let turn = params["turnId"] as? String ?? "plan", steps = params["plan"] as? [[String: Any]] ?? []
            let isDone = !steps.isEmpty && steps.allSatisfy { $0["status"] as? String == "completed" }
            let plan = ProjectActivityEvent(id: "server:plan:\(turn)", category: "plan", title: "Task plan", status: isDone ? "completed" : "running",
                                            output: CodexActivity.json(CodexActivity.sanitize(params)))
            unfinishedPlans.removeAll { $0.event.id == plan.id }
            if !isDone { unfinishedPlans.append((params["threadId"] as? String ?? "", plan)) }
            onActivity(plan)
        case "error":
            onActivity(ProjectActivityEvent(id: "server:error:\(UUID().uuidString)", category: "diagnostic", title: "Task error", status: "failed", output: CodexActivity.json(CodexActivity.sanitize(params))))
        default: break
        }
    }
    private func handleItem(_ item: [String: Any], completed: Bool, root: Bool, thread: String) {
        guard let id = item["id"] as? String, let kind = item["type"] as? String else { return }
        if kind == "userMessage", root, let addition = item["clientId"] as? String { receiveAddition(addition) }
        if kind == "agentMessage", root {
            var message = messages[id] ?? Message(text: "", phase: nil)
            if let phase = item["phase"] as? String { message.phase = phase }
            if let text = item["text"] as? String, !text.isEmpty { message.text = text }
            messages[id] = message
            if completed, message.phase == "final_answer" || (message.phase == nil && message.text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{")) {
                if !earlierResponseIDs.contains(id) { finalResponse = message.text; finalResponseID = id }
                return
            }
            emitCommentary(id, message: message, completed: completed)
            return
        }
        if kind == "commandExecution" {
            let key = thread + ":" + id
            if completed {
                var canonical = item
                if canonical["aggregatedOutput"] == nil || canonical["aggregatedOutput"] is NSNull {
                    canonical["aggregatedOutput"] = commandOutputs[key] ?? ""
                }
                emitActivity(canonical, completed: true, thread: thread)
                commandOutputBytes -= commandOutputs.removeValue(forKey: key)?.utf8.count ?? 0
                commandItems.removeValue(forKey: key); lastCommandUpdate.removeValue(forKey: key)
            } else { commandItems[key] = item; emitActivity(item, completed: false, thread: thread) }
            return
        }
        emitActivity(item, completed: completed, thread: thread)
    }
    /// Codex takes in information accepted after its final message, but before
    /// the turn ends, by continuing the same turn. That message is a completed
    /// response and must outlast whatever the rest of the turn does.
    private func receiveAddition(_ id: String) {
        lock.lock(); let added = additionIDs.contains(id); lock.unlock()
        guard added, !receivedAdditions.contains(id) else { return }
        if let response = finalResponse, let messageID = finalResponseID, !response.isEmpty,
           response.utf8.count <= Self.maximumFinalBytes {
            earlierResponseIDs.insert(messageID)
            finalResponse = nil; finalResponseID = nil
            lock.lock()
            completedResponses.append(AgentTaskResponse(data: Data(response.utf8), additions: receivedAdditions.count))
            lock.unlock()
            onEarlierResponse()
        }
        receivedAdditions.insert(id)
        lock.lock(); takenAdditionCount = receivedAdditions.count; lock.unlock()
    }
    private func emitActivity(_ source: [String: Any], completed: Bool, thread: String) {
        guard let originalKind = source["type"] as? String, let id = source["id"] as? String else { return }
        switch originalKind {
        case "imageView":
            onActivity(ProjectActivityEvent(id: "server:\(thread):\(id)", category: "tool", title: originalKind,
                status: completed ? "completed" : "running", output: CodexActivity.json(CodexActivity.sanitize(source)),
                image: completed ? activityImageData(source["path"] as? String).map(ProjectActivityImage.init) : nil))
            return
        case "collabAgentToolCall", "dynamicToolCall", "sleep", "subAgentActivity":
            onActivity(ProjectActivityEvent(id: "server:\(thread):\(id)", category: "tool", title: source["tool"] as? String ?? originalKind,
                status: CodexActivity.status(of: source, completed: completed), output: CodexActivity.json(CodexActivity.sanitize(source))))
            return
        default:
            if let event = CodexActivity.event(item: source, id: thread + ":" + id, completed: completed,
                                               ownServer: serverName, starts: &activityStarts) { onActivity(event) }
        }
    }
    private func activityImageData(_ path: String?) -> Data? {
        lock.lock(); let isCancelled = cancelled; lock.unlock()
        guard !isCancelled, let path, let activityWorkspace else { return nil }
        // This utility I/O thread captures the original encoded bytes before
        // task cleanup. Descriptor-relative, bounded reads reject links and
        // special files without decoding images or following external paths.
        let data = try? activityWorkspace.read(path, maximumBytes: 32 * 1024 * 1024)
        lock.lock(); let stopped = cancelled; lock.unlock()
        return stopped ? nil : data
    }
    private func emitCommentary(_ id: String, message: Message, completed: Bool) {
        guard message.phase == nil || message.phase == "commentary" else { return }
        // The conversation lays out a whole message for each part that
        // arrives, so a long one shows its next parts less often.
        let bytes = message.text.utf8.count, emitted = emittedCommentary[id]
        if !completed, bytes > 4_000, let emitted, Date().timeIntervalSince(emitted.date) < Double(bytes) / 100_000 { return }
        guard let visible = AgentCommentary.visibleText(message.text, isComplete: completed), emitted?.text != visible else { return }
        emittedCommentary[id] = (visible, Date())
        onMessage(CodexProgressMessage(id: id, text: visible))
    }
    /// Codex sends a plan as its steps change, and nothing when it ends. A turn
    /// that completes ends its plan, whose last step agents often leave open.
    /// All plans end with the task.
    private func endPlans(of thread: String? = nil, completed: Bool) {
        for var plan in unfinishedPlans where thread == nil || plan.thread == thread {
            plan.event.status = completed ? "completed" : "interrupted"
            onActivity(plan.event)
        }
        unfinishedPlans.removeAll { thread == nil || $0.thread == thread }
    }
    private func completeTurn(_ turn: [String: Any]) {
        let status = turn["status"] as? String ?? "failed"
        lock.lock()
        let restart = status == "interrupted" && networkRestartPending && !cancelled && terminal == nil
        let currentThread = threadID
        if restart { networkRestartPending = false; turnID = nil }
        let operation = networkOperation
        lock.unlock()
        if restart, let currentThread {
            finalResponse = nil
            onActivity(ProjectActivityEvent(id: "server:network:\(UUID().uuidString)", category: "lifecycle",
                title: "Network access enabled", status: "completed",
                output: "This operation was allowed: \(operation)"))
            do {
                try startTurn(threadID: currentThread, input: Self.userInput(text: Self.networkContinuation(operation), imagePaths: []))
            } catch {
                lock.lock()
                if terminal == nil { terminal = .failed("The task could not continue with network access."); completedAt = .now }
                lock.unlock()
            }
            return
        }
        for item in turn["items"] as? [[String: Any]] ?? [] where item["type"] as? String == "agentMessage" {
            handleItem(item, completed: true, root: true, thread: "")
        }
        endPlans(of: currentThread, completed: status == "completed")
        let ending: Terminal
        if status == "completed" {
            if let response = finalResponse, !response.isEmpty, response.utf8.count <= Self.maximumFinalBytes {
                ending = .completed(Data(response.utf8))
            } else { ending = .failed("The task completed without a bounded structured CAD response.") }
        } else if status == "interrupted" { ending = .interrupted }
        else {
            let error = turn["error"] as? [String: Any]
            let detail = error.flatMap(CodexAppServerClient.modelUnavailableMessage) ?? error?["message"] as? String
            let message = detail ?? "The task could not complete the design."
            // Codex reports this when its own compaction cannot make room.
            if error?["codexErrorInfo"] as? String == "contextWindowExceeded" { ending = .contextFull(message) }
            else { ending = error.map(Self.needsSignIn) == true ? .signInRequired(message) : .failed(message) }
        }
        lock.lock()
        if terminal == nil { terminal = ending; completedAt = .now; turnID = nil }
        lock.unlock()
        publishAvailability(false)
        onProgress("Checking the CAD design…")
        onActivity(ProjectActivityEvent(id: "server:turn:\(turn["id"] as? String ?? "turn")", category: "lifecycle", title: "Task finished",
            status: status == "completed" ? "completed" : status == "interrupted" ? "canceled" : "failed", output: "Turn \(turn["id"] as? String ?? "") · \(status)"))
    }

    private func answerServerRequest(id: Any, method: String, params: [String: Any]) throws {
        let result: [String: Any]
        switch method {
        case "item/commandExecution/requestApproval", "item/fileChange/requestApproval": result = ["decision": "decline"]
        case "execCommandApproval", "applyPatchApproval": result = ["decision": "denied"]
        case "item/permissions/requestApproval": result = ["permissions": [:], "scope": "turn"]
        case "item/tool/requestUserInput": result = ["answers": [:]]
        case "mcpServer/elicitation/request": result = ["action": "decline"]
        case "item/tool/call": result = ["success": false, "contentItems": [["type": "inputText", "text": "This dynamic tool is not available in LAD. Use the configured LAD MCP tools."]]]
        default:
            let data = try Self.frame(["id": id, "error": ["code": -32601, "message": "LAD does not support this interactive request."]])
            lock.lock(); outbound.append(data); lock.unlock()
            return
        }
        onActivity(ProjectActivityEvent(id: "server:request:\(String(describing: id))", category: "diagnostic", title: "Interactive request declined", status: "failed",
            input: method, output: "The task’s configured approval policy does not allow this interactive request. \(CodexActivity.json(CodexActivity.sanitize(params)))"))
        let data = try Self.frame(["id": id, "result": result])
        lock.lock(); outbound.append(data); lock.unlock()
    }
}
