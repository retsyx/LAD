import Darwin
import Foundation

/// One private Claude Code process per LAD generation, using the CLI's
/// stream-json protocol. It starts the design's session, or resumes it so the
/// agent keeps its earlier context. Input stays open so user messages that the
/// CLI acknowledges join the same task instead of starting another one.
final class ClaudeCodeJob: AgentTaskJob, @unchecked Sendable {
    /// A non-interactive stream-json connection without globally configured
    /// MCP servers. No prompt is sent by these arguments.
    static let streamArguments = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                                  "--strict-mcp-config"]
    /// A control connection that leaves no saved session behind.
    static let controlArguments = streamArguments + ["--no-session-persistence"]

    /// File edits are accepted only inside the task workspace, and Bash runs in
    /// the CLI's OS sandbox with writes limited to that workspace. LAD
    /// pre-allows no host: each network connection of a command and each web
    /// page asks LAD. It allows connections only after an allowed permission
    /// decision in this task, and until then only the pages in `AgentWebPages`.
    /// The CLI itself lets through hosts and pages that the user's Claude Code
    /// settings allow, and the documentation sites it lists. LAD declines
    /// anything else that would prompt.
    /// Without `--permission-prompt-tool` the CLI refuses fetches instead of
    /// asking. With it, the CLI also offers questions and plan mode, which LAD
    /// cannot answer: a task that entered plan mode could not write files again.
    /// Design tasks save their session so the design's next request can resume
    /// it; the CLI finds it again from the same task workspace. LAD's design
    /// instructions extend the system prompt on every launch, so they survive
    /// the agent's own context compaction.
    static func arguments(model: String, effort: String?, schema: Data, workspace: URL, python: String,
                          server: URL, instructions: String = "", resumeSessionID: String? = nil) throws -> [String] {
        func json(_ value: Any) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]),
                   as: UTF8.self)
        }
        // The time limit also keeps Claude Code from giving up a call that is
        // silent for half an hour, which it does without telling the server.
        let mcp: [String: Any] = ["mcpServers": ["lad": ["type": "stdio", "command": python,
                                                         "args": [server.path, "--workspace", workspace.path],
                                                         "timeout": CADAgentBridge.callTimeLimit * 1_000]]]
        let settings: [String: Any] = [
            "sandbox": ["enabled": true, "autoAllowBashIfSandboxed": true, "allowUnsandboxedCommands": false,
                        "network": ["allowedDomains": [String]()]],
            "permissions": ["allow": ["Read", "Glob", "Grep", "WebSearch", "mcp__lad"],
                            "deny": ["AskUserQuestion", "EnterPlanMode", "ExitPlanMode"]]
        ]
        var arguments = streamArguments + ["--replay-user-messages", "--permission-prompt-tool", "stdio", "--mcp-config", try json(mcp),
                                            "--permission-mode", "acceptEdits", "--settings", try json(settings),
                                            "--json-schema", try json(try JSONSerialization.jsonObject(with: schema))]
        // `default` is Claude Code's recommended model, not its configured one.
        if !model.isEmpty { arguments += ["--model", model] }
        if let effort, !effort.isEmpty { arguments += ["--effort", effort] }
        if !instructions.isEmpty { arguments += ["--append-system-prompt", instructions] }
        if let resumeSessionID { arguments += ["--resume", resumeSessionID] }
        return arguments
    }

    static func environment(executable: URL, overrides: [String: String]) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        // A task must not inherit the identity of an enclosing Claude Code session.
        for key in ["CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_SSE_PORT"] { environment.removeValue(forKey: key) }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        environment["PATH"] = [executable.deletingLastPathComponent().path, environment["PATH"] ?? "/usr/bin:/bin",
                               "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin"].joined(separator: ":")
        environment["NO_COLOR"] = "1"
        // LAD never updates the user's installation, and memory written from an
        // ephemeral task workspace would outlive the task.
        environment["DISABLE_AUTOUPDATER"] = "1"
        environment["CLAUDE_CODE_DISABLE_AUTO_MEMORY"] = "1"
        environment["MCP_TIMEOUT"] = "30000"
        // For a Claude Code that does not know the server's own time limit.
        environment["MCP_TOOL_TIMEOUT"] = "\(CADAgentBridge.callTimeLimit * 1_000)"
        environment.merge(overrides) { _, new in new }
        return environment
    }

    private enum Terminal { case completed(Data), failed(String), signInRequired(String), unavailable(AgentConversationUnavailable.Reason, String) }
    private struct PendingSteer {
        var deadline: SuspendingClock.Instant
        var continuation: CheckedContinuation<String, Error>
    }
    private struct ToolUse {
        var category: String
        var title: String
        var input: String?
        var started: Date
        /// What a web search looked for.
        var query: String?
        /// The tool reads a page in `AgentWebPages`.
        var readsKnownPage = false
    }

    private let directory: URL
    private let process = Process()
    private lazy var pipes = AgentProcessPipes(process, readBufferSize: 65_536)
    private let lock = NSLock()
    private var cancelled = false
    /// It was stopped to take back its network access.
    private var revoked = false
    private var canceledAt: SuspendingClock.Instant?
    private var running = false
    private var finished = false
    /// The CLI no longer reads what LAD writes.
    private var inputClosed = false
    private var sessionID: String?
    /// The started or resumed session; unlike `sessionID`, kept after shutdown.
    private var establishedSessionID: String?
    private let resuming: Bool
    private var result: Terminal?
    private var resultAt: SuspendingClock.Instant?
    private var completedResponses: [AgentTaskResponse] = []
    private var outbound: [Data] = []
    /// Written messages awaiting the CLI's acknowledgement.
    private var pendingSteers: [String: PendingSteer] = [:]
    /// Acknowledged messages the CLI has not finished processing.
    private var unfinishedSteers = Set<String>()
    /// Acknowledged messages a turn has taken in.
    private var receivedSteers = Set<String>()
    /// How many of them the latest result takes into account.
    private var resultAdditions = 0
    /// Older CLIs without lifecycle events acknowledge by replaying injected input.
    private var replayedSteers = Set<String>()
    private var lifecycleSupported = false
    private var networkGranted: Bool
    private var webPages: AgentWebPages
    private var publishedAvailability = false
    private var nextControlID = 1
    private let onProgress: @Sendable (String) -> Void
    private let onMessage: @Sendable (CodexProgressMessage) -> Void
    private let onActivity: @Sendable (ProjectActivityEvent) -> Void
    private let onSteeringAvailability: @Sendable (Bool) -> Void
    private let onEarlierResponse: @Sendable () -> Void
    // Stream state below is touched only by the utility I/O thread.
    private var lines = AgentLineBuffer(maximumBytes: ClaudeCodeJob.maximumEventBytes)
    private var heldCommentary: CodexProgressMessage?
    private var toolUses: [String: ToolUse] = [:]
    /// Agents and commands that go on after the call that started them.
    private var backgroundUses: [String: (tool: ToolUse, task: String, output: String?)] = [:]
    private var structuredFallback: Data?
    /// Why Claude Code reported that the session cannot take another turn.
    private var unusableSession: AgentConversationUnavailable.Reason?
    /// Whether the code of the failure Claude Code reported last means that it
    /// needs a sign-in; nil without a failure or a code.
    private var needsSignIn: Bool?
    private var resultCount = 0
    private static let maximumEventBytes = 32_000_000
    private static let maximumFinalBytes = 4_000_000

    init(executable: URL, arguments: [String], directory: URL, resuming: Bool = false,
         webPages: AgentWebPages = AgentWebPages(), networkAccess: Bool = false,
         onProgress: @escaping @Sendable (String) -> Void,
         onMessage: @escaping @Sendable (CodexProgressMessage) -> Void,
         onActivity: @escaping @Sendable (ProjectActivityEvent) -> Void,
         onSteeringAvailability: @escaping @Sendable (Bool) -> Void,
         onEarlierResponse: @escaping @Sendable () -> Void = {},
         environment overrides: [String: String]) {
        self.directory = directory
        self.resuming = resuming
        self.webPages = webPages
        networkGranted = networkAccess
        self.onProgress = onProgress
        self.onMessage = onMessage
        self.onActivity = onActivity
        self.onSteeringAvailability = onSteeringAvailability
        self.onEarlierResponse = onEarlierResponse
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = Self.environment(executable: executable, overrides: overrides)
        _ = pipes
    }

    var canSteer: Bool {
        lock.lock(); defer { lock.unlock() }
        return !cancelled && !finished && !inputClosed && result == nil && sessionID != nil
    }

    var currentTurnID: String? {
        lock.lock(); defer { lock.unlock() }
        return !cancelled && !finished && result == nil ? sessionID : nil
    }

    var conversationID: String? {
        lock.lock(); defer { lock.unlock() }
        return establishedSessionID
    }

    /// Claude Code starts its session for the request it read.
    var receivedRequest: Bool { conversationID != nil }

    var takenAdditions: Int {
        lock.lock(); defer { lock.unlock() }
        return receivedSteers.union(replayedSteers).count
    }

    var earlierResponses: [AgentTaskResponse] {
        lock.lock(); defer { lock.unlock() }
        return completedResponses
    }

    var foundWebPages: [String] {
        lock.lock(); defer { lock.unlock() }
        return webPages.found
    }

    func addWebPages(namedIn text: String) {
        lock.lock(); webPages.addNamed(in: text); lock.unlock()
    }

    /// Image references are part of the text: Claude views the staged files
    /// with its file reader, so no image bytes enter the request.
    func run(input: Data, imagePaths: [String] = []) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { [self] in
                do { continuation.resume(returning: try execute(input: input)) }
                catch {
                    // Releases without startup_failure_reason report a session
                    // they cannot find only in text, before starting one.
                    lock.lock(); let unresumed = resuming && establishedSessionID == nil && !cancelled, revoked = revoked; lock.unlock()
                    if revoked, error is CancellationError { continuation.resume(throwing: AgentNetworkAccessRevoked()); return }
                    let missing = unresumed && error is CodexError
                        && error.localizedDescription.contains("No conversation found with session ID")
                    continuation.resume(throwing: missing
                        ? AgentConversationUnavailable(reason: .missing, detail: error.localizedDescription) : error)
                }
            }
        }
    }

    /// The CLI's queue acknowledgement is authoritative: an acknowledged message
    /// is processed within this task even if its current turn completes first.
    func steer(text: String, imagePaths: [String] = []) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            guard !cancelled, !finished, !inputClosed, result == nil, sessionID != nil else {
                lock.unlock()
                continuation.resume(throwing: CodexSteeringError.unavailable)
                return
            }
            do {
                let id = UUID().uuidString.lowercased()
                let data = try Self.frame(Self.userMessage(text: text, id: id))
                pendingSteers[id] = PendingSteer(deadline: .now + .seconds(30), continuation: continuation)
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

    /// Claude Code asks once about each host of a command and remembers what it
    /// was allowed for as long as it runs, so it has to end. The connections of
    /// its commands go through it.
    func revokeNetworkAccess() { stop(revoking: true) }

    private func stop(revoking: Bool) {
        lock.lock()
        guard !finished, !cancelled, !revoking || (networkGranted && result == nil) else { lock.unlock(); return }
        cancelled = true
        revoked = revoking
        canceledAt = .now
        let id = "lad-interrupt-\(nextControlID)"; nextControlID += 1
        if let data = try? Self.frame(["type": "control_request", "request_id": id, "request": ["subtype": "interrupt"]]) {
            outbound.append(data)
        }
        lock.unlock()
        pipes.wake()
        publishAvailability(false)
        if revoking { DispatchQueue.global(qos: .userInitiated).async { [directory] in AgentTaskProcesses.end(in: directory) } }
        // First allow the protocol interrupt to stop tools and subagents.
        // Always terminate a CLI that does not promptly honor it.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { [self] in
            lock.lock(); let shouldStop = running && !finished && process.isRunning; lock.unlock()
            if shouldStop { process.terminate() }
        }
    }

    /// Takes effect for the CLI's next network permission request; connections
    /// already allowed are unaffected.
    func grantNetworkAccess(for operation: String) {
        lock.lock()
        guard !networkGranted, !cancelled, !finished, result == nil else { lock.unlock(); return }
        networkGranted = true
        lock.unlock()
        onActivity(ProjectActivityEvent(id: "server:network:\(UUID().uuidString)", category: "lifecycle", title: "Network access enabled",
            status: "completed", output: "This operation was allowed: \(operation)"))
    }

    static func userMessage(text: String, id: String) -> [String: Any] {
        ["type": "user", "uuid": id, "session_id": "", "parent_tool_use_id": NSNull(),
         "message": ["role": "user", "content": [["type": "text", "text": text]]]]
    }

    private func execute(input: Data) throws -> Data {
        lock.lock()
        if cancelled { lock.unlock(); throw CancellationError() }
        do { try process.run(); running = true; lock.unlock() }
        catch { lock.unlock(); throw CodexError.failed("Could not start the design task: \(error.localizedDescription)") }
        defer { shutdown() }
        pipes.configure()
        let initial = try Self.frame(Self.userMessage(text: String(decoding: input, as: UTF8.self), id: UUID().uuidString.lowercased()))
        lock.lock(); outbound.insert(initial, at: 0); lock.unlock()
        while true {
            expireSteers()
            lock.lock()
            let isCancelled = cancelled
            let canceledAt = canceledAt
            let ending = result
            let endedAt = resultAt
            let unfinished = !unfinishedSteers.isEmpty
            let awaitingAcknowledgement = !pendingSteers.isEmpty
            let steerDeadline = pendingSteers.values.map(\.deadline).min()
            let lifecycle = lifecycleSupported
            lock.unlock()
            let now = SuspendingClock.now
            if isCancelled, let canceledAt, now >= canceledAt + .milliseconds(350) { throw CancellationError() }
            if let ending, !unfinished {
                let elapsed = endedAt?.duration(to: now) ?? .zero
                if awaitingAcknowledgement {
                    // Input written as the turn ended may still be queued for
                    // this task; never treat a lost acknowledgement as rejection.
                    if elapsed > .seconds(5) { rejectPendingSteers("The task finished before acknowledging this information.") }
                } else if lifecycle || elapsed >= .milliseconds(500) {
                    return try terminalData(ending)
                }
            }
            let isOver = pipes.isOver
            if isOver || pipes.outputClosed {
                if isCancelled { throw CancellationError() }
                if let ending, !awaitsAnotherTurn() { return try terminalData(ending) }
            }
            if isOver {
                let status = process.isRunning ? "" : " with status \(process.terminationStatus)"
                let detail = String(decoding: pipes.stderrTail, as: UTF8.self)
                throw AgentSignIn.failure("The design task exited\(status).\n\n\(detail.isEmpty ? "The Claude Code connection closed before the design was complete." : String(detail.suffix(2_400)))")
            }
            // Wait for output, queued input, cancellation or exit; otherwise
            // wake only for the earliest timeout that the checks above apply.
            let settling = ending != nil && !unfinished
            let deadline = [steerDeadline,
                            isCancelled ? canceledAt?.advanced(by: .milliseconds(350)) : nil,
                            settling && awaitingAcknowledgement ? endedAt?.advanced(by: .seconds(5)) : nil,
                            settling && !awaitingAcknowledgement && !lifecycle ? endedAt?.advanced(by: .milliseconds(500)) : nil,
                            pipes.overDeadline].compactMap { $0 }.min()
            try pipes.step(until: deadline, next: {
                lock.lock(); defer { lock.unlock() }
                return outbound.isEmpty ? nil : outbound.removeFirst()
            }, onOutput: { try consume($0) })
            if pipes.inputClosed {
                lock.lock(); inputClosed = true; lock.unlock()
                publishAvailability(false)
            }
        }
    }

    /// Whether the connection closed on a completed response before the turn for
    /// information acknowledged after it. The response then is an earlier one:
    /// the task did not finish.
    private func awaitsAnotherTurn() -> Bool {
        lock.lock(); let waiting = !unfinishedSteers.isSubset(of: receivedSteers); lock.unlock()
        return waiting && continueTask()
    }

    /// Claude Code takes up a message only between tool calls. One acknowledged
    /// while it writes its final response starts another turn after that
    /// response, which is complete and must outlast whatever that turn does.
    @discardableResult
    private func continueTask() -> Bool {
        lock.lock()
        guard case .completed(let data)? = result else { lock.unlock(); return false }
        completedResponses.append(AgentTaskResponse(data: data, additions: resultAdditions))
        result = nil; resultAt = nil
        lock.unlock()
        onEarlierResponse()
        return true
    }

    private func terminalData(_ terminal: Terminal) throws -> Data {
        lock.lock(); let isCancelled = cancelled; lock.unlock()
        if isCancelled { throw CancellationError() }
        switch terminal {
        case .completed(let data): return data
        case .failed(let message): throw CodexError.failed(message)
        case .signInRequired(let message): throw CodexError.signInRequired(message)
        case .unavailable(let reason, let message): throw AgentConversationUnavailable(reason: reason, detail: message)
        }
    }

    private func shutdown() {
        lock.lock()
        finished = true
        let remaining = pendingSteers.values.map(\.continuation)
        pendingSteers.removeAll(); unfinishedSteers.removeAll(); sessionID = nil
        let wasCancelled = cancelled
        lock.unlock()
        publishAvailability(false)
        for continuation in remaining {
            continuation.resume(throwing: CodexSteeringError.uncertain(wasCancelled
                ? "The task stopped before acknowledging the additional information."
                : "The task’s connection closed before acknowledging the additional information."))
        }
        pipes.shutdown { if process.isRunning { process.terminate() } }
        lock.lock(); running = false; let hadNetworkAccess = networkGranted; lock.unlock()
        // Permission ends with the task, also for commands that detached themselves.
        if hadNetworkAccess { AgentTaskProcesses.end(in: directory) }
    }

    private static func frame(_ object: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        data.append(10)
        return data
    }

    private func publishAvailability(_ value: Bool) {
        lock.lock()
        let changed = publishedAvailability != value
        publishedAvailability = value
        lock.unlock()
        if changed { onSteeringAvailability(value) }
    }

    private func expireSteers() {
        lock.lock()
        let expired = pendingSteers.filter { $0.value.deadline < .now }
        for id in expired.keys { pendingSteers.removeValue(forKey: id) }
        lock.unlock()
        for steer in expired.values {
            steer.continuation.resume(throwing: CodexSteeringError.uncertain("The additional information was not acknowledged."))
        }
    }

    private func rejectPendingSteers(_ message: String) {
        lock.lock()
        let steers = pendingSteers
        pendingSteers.removeAll()
        lock.unlock()
        for steer in steers.values { steer.continuation.resume(throwing: CodexSteeringError.uncertain(message)) }
    }

    private func acknowledgeSteer(_ id: String, replayed: Bool) {
        lock.lock()
        let pending = pendingSteers.removeValue(forKey: id)
        if pending != nil { unfinishedSteers.insert(id) }
        if replayed, !lifecycleSupported, unfinishedSteers.contains(id) { replayedSteers.insert(id) }
        let session = sessionID ?? id
        lock.unlock()
        pending?.continuation.resume(returning: session)
    }

    private func consume(_ chunk: Data) throws {
        try lines.append(chunk, oversized: {
            onActivity(ProjectActivityEvent(id: "server:oversized:\(UUID().uuidString)", category: "diagnostic",
                title: "Oversized task event", status: "failed",
                output: "A Claude Code event exceeded 32 MB and could not be retained. This execution record is incomplete."))
        }, receive: receive)
    }

    private func receive(_ line: Data) throws {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let type = object["type"] as? String else { return }
        switch type {
        case "system": handleSystem(object)
        case "assistant": handleAssistant(object)
        case "user": handleUser(object)
        case "result": handleResult(object)
        case "command_lifecycle": handleLifecycle(object)
        case "control_request": try answerControlRequest(object)
        default: break
        }
    }

    private func handleSystem(_ object: [String: Any]) {
        if object["subtype"] as? String == "task_notification" { return endBackgroundUse(object) }
        guard object["subtype"] as? String == "init" else { return }
        let session = (object["session_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "claude"
        let servers = object["mcp_servers"] as? [[String: Any]] ?? []
        let status = servers.first { $0["name"] as? String == "lad" }?["status"] as? String
        lock.lock()
        let first = sessionID == nil
        sessionID = session
        if session != "claude" { establishedSessionID = session }
        if first, status != "connected", status != "pending", result == nil {
            result = .failed("LAD’s CAD tools could not start for this Claude Code task (\(status ?? "not connected")). Check the installed Claude Code and its MCP configuration, then try again.")
            resultAt = .now
        }
        let failed = result != nil
        lock.unlock()
        pipes.tookTask = true
        guard first else {
            // Every turn starts with this event.
            if continueTask(), canSteer { onProgress("Creating your design…"); publishAvailability(true) }
            return
        }
        onActivity(ProjectActivityEvent(id: "server:session:\(session)", category: "lifecycle",
            title: resuming ? "Session resumed" : "Session started",
            status: "completed", output: "Session \(session)\((object["model"] as? String).map { " · \($0)" } ?? "")"))
        guard !failed else { return }
        onProgress("Creating your design…")
        if canSteer { publishAvailability(true) }
    }

    private func handleAssistant(_ object: [String: Any]) {
        let isRoot = object["parent_tool_use_id"] as? String == nil
        // Claude Code reports a full context only after its own compaction did
        // not help. A rejected history fails the same way whenever it is sent.
        if isRoot {
            switch object["api_error"] as? String {
            case "prompt_too_long", "autocompact_thrashing": unusableSession = .full
            case "tool_history_mismatch": unusableSession = .rejected
            default: break
            }
            // A refusal without a reason of the service's own can be a firewall's.
            needsSignIn = (object["error"] as? String).map {
                $0 == "authentication_failed" && object["api_error"] as? String != "request_forbidden"
            }
        }
        guard let message = object["message"] as? [String: Any],
              let content = message["content"] as? [[String: Any]] else { return }
        let eventID = object["uuid"] as? String ?? UUID().uuidString
        for (index, block) in content.enumerated() {
            switch block["type"] as? String {
            case "text":
                guard isRoot, let text = block["text"] as? String else { continue }
                flushCommentary()
                // Hold prose until it is known not to restate the final answer
                // immediately before the structured response is delivered.
                heldCommentary = AgentCommentary.visibleText(text).map { CodexProgressMessage(id: "\(eventID):\(index)", text: $0) }
            case "tool_use":
                guard let id = block["id"] as? String, let name = block["name"] as? String else { continue }
                if name == "StructuredOutput" {
                    guard isRoot else { continue }
                    heldCommentary = nil
                    if let values = block["input"] as? [String: Any] {
                        structuredFallback = try? JSONSerialization.data(withJSONObject: values)
                    }
                    continue
                }
                if isRoot { flushCommentary() }
                // The LAD bridge records native tool calls with exact results.
                guard !name.hasPrefix("mcp__lad__") else { continue }
                let description = Self.describeTool(name: name, input: block["input"] ?? [:])
                var tool = ToolUse(category: description.category, title: description.title, input: description.input, started: Date())
                if name == "WebSearch" { tool.query = (block["input"] as? [String: Any])?["query"] as? String }
                toolUses["claude:\(id)"] = tool
                onActivity(ProjectActivityEvent(id: "claude:\(id)", date: tool.started, category: tool.category,
                                                title: tool.title, status: "running", input: tool.input))
            default:
                continue // Thinking is private reasoning and never becomes activity.
            }
        }
    }

    private func flushCommentary() {
        guard let message = heldCommentary else { return }
        heldCommentary = nil
        onMessage(message)
    }

    private func handleUser(_ object: [String: Any]) {
        if object["isReplay"] as? Bool == true {
            if let id = object["uuid"] as? String { acknowledgeSteer(id, replayed: true) }
            return
        }
        guard let message = object["message"] as? [String: Any],
              let content = message["content"] as? [[String: Any]] else { return }
        for block in content where block["type"] as? String == "tool_result" {
            guard let id = block["tool_use_id"] as? String, let tool = toolUses.removeValue(forKey: "claude:\(id)") else { continue }
            let output = Self.resultText(block["content"]), failed = block["is_error"] as? Bool == true
            if !failed { noteWebPages(tool, result: object["tool_use_result"], text: output) }
            let task = failed ? nil : Self.backgroundTask(startedBy: object["tool_use_result"])
            if let task { backgroundUses["claude:\(id)"] = (tool, task, output) }
            onActivity(ProjectActivityEvent(id: "claude:\(id)", date: tool.started, category: tool.category, title: tool.title,
                status: failed ? "failed" : task == nil ? "completed" : "running", input: tool.input,
                output: output, durationSeconds: task == nil ? Date().timeIntervalSince(tool.started) : nil))
        }
    }

    /// The agent or command that goes on in the background after the call that
    /// started it returned.
    private static func backgroundTask(startedBy result: Any?) -> String? {
        guard let result = result as? [String: Any] else { return nil }
        switch result["status"] as? String {
        case "async_launched": return result["agentId"] as? String
        case "remote_launched": return result["taskId"] as? String
        default: return result["backgroundTaskId"] as? String
        }
    }

    /// Claude Code tells how an agent or a command in the background ended.
    private func endBackgroundUse(_ object: [String: Any]) {
        guard let id = (object["tool_use_id"] as? String).map({ "claude:" + $0 })
                ?? backgroundUses.first(where: { $0.value.task == object["task_id"] as? String })?.key,
              let use = backgroundUses.removeValue(forKey: id) else { return }
        let status = switch object["status"] as? String { case "completed": "completed"; case "stopped": "interrupted"; default: "failed" }
        onActivity(ProjectActivityEvent(id: id, date: use.tool.started, category: use.tool.category, title: use.tool.title, status: status,
            input: use.tool.input, output: [use.output, object["summary"] as? String].compactMap { $0 }.joined(separator: "\n\n"),
            durationSeconds: Date().timeIntervalSince(use.tool.started)))
    }

    private func noteWebPages(_ tool: ToolUse, result: Any?, text: String?) {
        let addresses = if let query = tool.query { AgentWebPages.searchResults(result, text: text, query: query) }
            else if tool.readsKnownPage { [AgentWebPages.redirect(result)].compactMap { $0 } } else { [String]() }
        guard !addresses.isEmpty else { return }
        lock.lock(); webPages.addFound(addresses); lock.unlock()
    }

    private func handleLifecycle(_ object: [String: Any]) {
        guard let id = object["command_uuid"] as? String ?? object["uuid"] as? String,
              let state = object["state"] as? String else { return }
        lock.lock(); lifecycleSupported = true; lock.unlock()
        if state == "queued" || state == "started" {
            acknowledgeSteer(id, replayed: false)
        }
        lock.lock(); defer { lock.unlock() }
        if state == "started" || state == "completed", unfinishedSteers.contains(id) { receivedSteers.insert(id) }
        if state != "queued", state != "started" { unfinishedSteers.remove(id) }
    }

    private func handleResult(_ object: [String: Any]) {
        // A resumed session first notes each background command that ended with
        // its earlier process, before it takes up the request. No turn ran.
        if (object["origin"] as? [String: Any])?["kind"] as? String == "task-notification", object["num_turns"] as? Int == 0 { return }
        heldCommentary = nil
        resultCount += 1
        let subtype = object["subtype"] as? String ?? "error"
        let isError = object["is_error"] as? Bool ?? (subtype != "success")
        let ending: Terminal
        if subtype == "success", !isError {
            if let data = finalResponse(object), data.count <= Self.maximumFinalBytes { ending = .completed(data) }
            else { ending = .failed("The task completed without a bounded structured CAD response.") }
        } else {
            let message = Self.failureMessage(object, subtype: subtype)
            if object["startup_failure_reason"] as? String == "resume_target_not_found" { ending = .unavailable(.missing, message) }
            else if let reason = unusableSession { ending = .unavailable(reason, message) }
            // The typed report of a full context can be absent; its text is then exactly this.
            else if (object["result"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) == "Prompt is too long" {
                ending = .unavailable(.full, message)
            } else if object["api_error_status"] as? Int == 401 || needsSignIn ?? AgentSignIn.isRequired(by: message) {
                ending = .signInRequired(message)
            } else { ending = .failed(message) }
        }
        structuredFallback = nil
        continueTask() // Unless the turn's start already did.
        lock.lock()
        result = ending
        resultAt = .now
        if !lifecycleSupported {
            receivedSteers.formUnion(replayedSteers)
            unfinishedSteers.subtract(replayedSteers); replayedSteers.removeAll()
        }
        resultAdditions = receivedSteers.count
        let wasCancelled = cancelled
        lock.unlock()
        publishAvailability(false)
        onProgress("Checking the CAD design…")
        let status: String
        if case .completed = ending { status = "completed" } else { status = wasCancelled ? "canceled" : "failed" }
        onActivity(ProjectActivityEvent(id: "server:result:\(resultCount)", category: "lifecycle", title: "Task finished",
            status: status, output: "Result \(subtype) · \(object["num_turns"] as? Int ?? 0) turns"))
    }

    private func finalResponse(_ object: [String: Any]) -> Data? {
        if let structured = object["structured_output"] as? [String: Any] {
            return try? JSONSerialization.data(withJSONObject: structured)
        }
        if let structuredFallback { return structuredFallback }
        return (object["result"] as? String).flatMap(Self.jsonObjectData)
    }

    static func jsonObjectData(in text: String) -> Data? {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix("```"), let firstLine = body.firstIndex(of: "\n"), body.hasSuffix("```") {
            body = String(body[body.index(after: firstLine)..<body.index(body.endIndex, offsetBy: -3)])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard body.hasPrefix("{"), let data = body.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { return nil }
        return data
    }

    static func failureMessage(_ object: [String: Any], subtype: String) -> String {
        if let errors = object["errors"] as? [String], !errors.isEmpty { return String(errors.joined(separator: "\n").prefix(4_000)) }
        if let text = object["result"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return String(text.prefix(4_000))
        }
        switch subtype {
        case "error_max_turns": return "The task reached its turn limit before the design was complete."
        case "error_max_structured_output_retries": return "The task could not produce a valid structured CAD response."
        default: return "The task could not complete the design."
        }
    }

    static func describeTool(name: String, input: Any) -> (category: String, title: String, input: String?) {
        let values = input as? [String: Any] ?? [:]
        switch name {
        case "Bash":
            let command = values["command"] as? String ?? "Command"
            return ("command", String(command.prefix(180)), command)
        case "Write", "Edit", "MultiEdit", "NotebookEdit":
            let path = values["file_path"] as? String ?? values["notebook_path"] as? String ?? ""
            let title = path.isEmpty ? "Workspace file changes" : "\(name) · \((path as NSString).lastPathComponent)"
            return ("file_change", title, CodexActivity.json(CodexActivity.sanitize(values)))
        case "WebSearch":
            return ("web_search", "Web search", values["query"] as? String ?? CodexActivity.json(CodexActivity.sanitize(values)))
        case "WebFetch":
            return ("web_search", "Web page", values["url"] as? String ?? CodexActivity.json(CodexActivity.sanitize(values)))
        case "TodoWrite":
            return ("plan", "Task plan", CodexActivity.json(CodexActivity.sanitize(values)))
        default:
            let parts = name.components(separatedBy: "__")
            let title = name.hasPrefix("mcp__") && parts.count >= 3 ? "\(parts[1]) · \(parts[2...].joined(separator: "__"))" : name
            return ("tool", title, values.isEmpty ? nil : CodexActivity.json(CodexActivity.sanitize(values)))
        }
    }

    /// Tool results keep their complete text; derived media never enters the record.
    static func resultText(_ content: Any?) -> String? {
        if let text = content as? String { return text }
        guard let blocks = content as? [[String: Any]] else {
            return CodexActivity.value(content).map { CodexActivity.json(CodexActivity.sanitize($0)) }
        }
        return blocks.map { block -> String in
            switch block["type"] as? String {
            case "text": return block["text"] as? String ?? ""
            case "image", "document": return "Derived media attachment (not stored)"
            default: return CodexActivity.json(CodexActivity.sanitize(block))
            }
        }.joined(separator: "\n")
    }

    private func answerControlRequest(_ object: [String: Any]) throws {
        guard let id = object["request_id"] as? String else { return }
        let request = object["request"] as? [String: Any] ?? [:]
        let subtype = request["subtype"] as? String ?? ""
        let response: [String: Any]
        let tool = request["tool_name"] as? String ?? subtype
        let input = request["input"] as? [String: Any] ?? [:]
        if subtype == "can_use_tool", tool == "WebFetch" {
            let url = input["url"] as? String ?? ""
            let use = "claude:\(request["tool_use_id"] as? String ?? "")"
            lock.lock(); let known = webPages.address(for: url), granted = networkGranted; lock.unlock()
            var allowed = input
            if let known {
                // The address LAD knows is the one to read, however the agent wrote it.
                allowed["url"] = known
                toolUses[use]?.readsKnownPage = true
            }
            if known != nil || granted {
                response = ["subtype": "success", "request_id": id, "response": ["behavior": "allow", "updatedInput": allowed]]
            } else {
                response = ["subtype": "success", "request_id": id, "response": [
                    "behavior": "deny",
                    "message": "LAD opens only web pages that a web search found or the user named. Find this page with WebSearch, then read it at the address in the search results."]]
            }
            // The tool call in the activity record tells how it ended.
            if toolUses[use] == nil {
                onActivity(ProjectActivityEvent(id: "server:request:\(id)", category: "web_search", title: "Web page",
                    status: known != nil || granted ? "completed" : "failed", input: url))
            }
        } else if subtype == "can_use_tool", tool == "SandboxNetworkAccess" {
            lock.lock(); let granted = networkGranted; lock.unlock()
            let target = input["host"] as? String ?? tool
            if granted {
                response = ["subtype": "success", "request_id": id, "response": ["behavior": "allow", "updatedInput": input]]
                onActivity(ProjectActivityEvent(id: "server:request:\(id)", category: "tool", title: "Network access",
                    status: "completed", input: target, output: "Allowed by an earlier allowed permission decision in this task."))
            } else {
                response = ["subtype": "success", "request_id": id, "response": [
                    "behavior": "deny",
                    "message": "This task has no network access. Call lad_request_permission for an operation that needs the network; network access is enabled only after it returns allowed true."]]
                onActivity(ProjectActivityEvent(id: "server:request:\(id)", category: "diagnostic", title: "Network access denied",
                    status: "failed", input: target, output: "No permission decision in this task has allowed network access."))
            }
        } else if subtype == "can_use_tool" {
            // The CLI's own reason can tell the agent what to change, for example
            // in a command that it cannot check before running it.
            let reason = (request["decision_reason"] as? String ?? "").trimmingCharacters(in: CharacterSet(charactersIn: ". \n"))
            response = ["subtype": "success", "request_id": id, "response": [
                "behavior": "deny",
                "message": "LAD does not allow this operation in design tasks\(reason.isEmpty ? "" : ": \(reason)"). Work inside the task workspace with the available tools."]]
            // A tool call already in the activity record fails there with this message.
            if toolUses["claude:\(request["tool_use_id"] as? String ?? "")"] == nil {
                onActivity(ProjectActivityEvent(id: "server:request:\(id)", category: "diagnostic", title: "Interactive request declined",
                    status: "failed", input: tool,
                    output: "The task’s permission settings do not allow this request. \(CodexActivity.json(CodexActivity.sanitize(request)))"))
            }
        } else {
            response = ["subtype": "error", "request_id": id, "error": "LAD does not support this interactive request."]
        }
        let data = try Self.frame(["type": "control_response", "response": response])
        lock.lock(); outbound.append(data); lock.unlock()
    }
}
