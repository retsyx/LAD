import Foundation
import Darwin

/// A private, per-turn bridge between the stdio MCP server and LAD's native
/// tools. No listener or global Codex configuration is installed. Requests
/// and responses are files in the task's private control folder; both sides
/// wait for directory change events rather than polling. LAD keeps that folder
/// locked, and the server each request as long as the agent waits for its
/// answer: macOS ends a lock with its process, so either side notices when the
/// other is gone.
@MainActor
final class CADAgentBridge {
    let tools: CADAgentTools
    let workspace: URL
    private let access: CADAgentWorkspace
    private let control: URL
    private let requests: URL
    private let responses: URL
    private let controlDescriptor: Int32
    private let responseDescriptor: Int32
    private let requestEvents: Int32
    private let onActivity: @Sendable (ProjectActivityEvent) -> Void
    private var watcher: DispatchSourceFileSystemObject?
    private var watched = false
    private var loop: Task<Void, Never>?
    private var rescan = false
    private var stopped = false
    private var processed = Set<String>()

    init(workspace: URL, python: String, threads: Int, current: ModelSpec?, currentPreview: PreviewMesh?,
         engine: EngineService, viewport: CADSceneView?, requestViews: [ProjectRequestView] = [],
         hiddenSolids: Set<Int>, solidColors: [Int: PartColor],
         onActivity: @escaping @Sendable (ProjectActivityEvent) -> Void,
         referenceAssets: [CADInputAsset] = [], versions: ProjectVersionContext = .empty,
         partLayout: PartLayout? = nil, partColors: [String: PartColor] = [:],
         materials: CADPartMaterialContext = CADPartMaterialContext(),
         permissionController: AgentPermissionController? = nil, permissionDesign: AgentPermissionDesign? = nil, library: ProjectLibraryConnection? = nil,
         attachedImages: [SourceAttachment] = [],
         stagedColors: [CADPartColorChange] = [], stagedMaterials: CADPartMaterialPatch = CADPartMaterialPatch()) throws {
        self.workspace = try EngineArtifact.canonicalDirectory(workspace)
        access = try CADAgentWorkspace(directory: self.workspace)
        control = self.workspace.appendingPathComponent(".lad-tools", isDirectory: true)
        requests = control.appendingPathComponent("requests", isDirectory: true)
        responses = control.appendingPathComponent("responses", isDirectory: true)
        for folder in [control, requests, responses] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let controlFD = Darwin.open(control.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard controlFD >= 0 else { throw LADError.message("LAD could not start its CAD tool connection.") }
        flock(controlFD, LOCK_EX | LOCK_NB)
        let responseFD = Darwin.open(responses.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard responseFD >= 0 else {
            Darwin.close(controlFD)
            throw LADError.message("LAD could not start its CAD tool connection.")
        }
        let eventFD = Darwin.open(requests.path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard eventFD >= 0 else {
            Darwin.close(controlFD); Darwin.close(responseFD)
            throw LADError.message("LAD could not start its CAD tool connection.")
        }
        controlDescriptor = controlFD
        responseDescriptor = responseFD
        requestEvents = eventFD
        self.onActivity = onActivity
        do {
            tools = try CADAgentTools(directory: self.workspace, python: python, threads: threads, current: current,
                                      currentPreview: currentPreview, engine: engine, viewport: viewport, requestViews: requestViews,
                                      hiddenSolids: hiddenSolids, solidColors: solidColors,
                                      referenceAssets: referenceAssets, versions: versions, partLayout: partLayout, partColors: partColors, materials: materials,
                                      permissionController: permissionController, permissionDesign: permissionDesign, library: library, attachedImages: attachedImages,
                                      stagedColors: stagedColors, stagedMaterials: stagedMaterials)
        } catch {
            Darwin.close(controlFD); Darwin.close(responseFD); Darwin.close(eventFD)
            throw error
        }
    }

    deinit {
        // A started watcher closes its descriptor when its cancellation completes.
        if let watcher { watcher.cancel() } else if !watched { Darwin.close(requestEvents) }
        Darwin.close(controlDescriptor)
        Darwin.close(responseDescriptor)
    }

    static func codexArguments(workspace: URL) throws -> [String] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        // Codex would otherwise mark a workspace that holds a configuration as
        // trusted in the user's own configuration, and start the servers and
        // hooks it names outside the sandbox.
        let untrusted = try Set([workspace.path, workspace.resolvingSymlinksInPath().path]).sorted()
            .map { String(decoding: try encoder.encode($0), as: UTF8.self) + "={trust_level=\"untrusted\"}" }
        return ["--config", "projects={\(untrusted.joined(separator: ","))}",
                "--config", "approval_policy=\"never\"",
                // Network access follows allowed permission decisions per task.
                "--config", "sandbox_workspace_write.network_access=false",
                "--config", "sandbox_workspace_write.writable_roots=[]",
                "--config", "sandbox_workspace_write.exclude_slash_tmp=true",
                "--config", "sandbox_workspace_write.exclude_tmpdir_env_var=true"]
    }

    /// How long, in seconds, an agent waits for a tool call: about 24 days, the
    /// longest a JavaScript timer runs. LAD limits its own work, calls wait for
    /// one another, and the user may answer a permission request at any time.
    nonisolated static let callTimeLimit = 2_147_483

    /// LAD's tools as a server in a Codex thread's configuration.
    static func codexServer(workspace: URL, python: String, server: URL) -> [String: Any] {
        ["command": python, "args": [server.path, "--workspace", workspace.path], "required": true, "enabled": true,
         "default_tools_approval_mode": "auto", "startup_timeout_sec": 30, "tool_timeout_sec": callTimeLimit]
    }

    func start() {
        guard !watched, !stopped else { return }
        let descriptor = requestEvents
        let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write], queue: .main)
        watcher.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.scan() } }
        watcher.setCancelHandler { Darwin.close(descriptor) }
        watcher.resume()
        self.watcher = watcher
        watched = true
        scan()
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        watcher?.cancel(); watcher = nil
        loop?.cancel(); loop = nil
        tools.cancel()
        // The open directory descriptor keeps this write in the original
        // private bridge even if a task renames its workspace directories.
        if let data = "closed".data(using: .utf8) {
            try? Self.write(data, named: "closed", in: controlDescriptor)
        }
    }

    /// Handle new requests in name order, one at a time. Events arriving while
    /// a scan runs trigger one more scan when it finishes.
    private func scan() {
        guard !stopped else { return }
        guard loop == nil else { rescan = true; return }
        loop = Task { [weak self] in
            repeat {
                guard let self, !self.stopped, !Task.isCancelled else { return }
                self.rescan = false
                do {
                    // Refuse replaced directories instead of following a
                    // workspace symlink into an unrelated user directory.
                    guard try EngineArtifact.canonicalDirectory(self.requests) == self.requests,
                          try EngineArtifact.canonicalDirectory(self.responses) == self.responses else {
                        throw LADError.message("The CAD tool workspace changed unexpectedly.")
                    }
                    let pending = try FileManager.default.contentsOfDirectory(at: self.requests,
                        includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
                        .filter { $0.pathExtension == "json" && !self.processed.contains($0.lastPathComponent) }
                        .sorted { $0.lastPathComponent < $1.lastPathComponent }
                    for file in pending {
                        guard !self.stopped, !Task.isCancelled else { return }
                        self.processed.insert(file.lastPathComponent)
                        await self.handle(file)
                    }
                } catch {
                    self.onActivity(ProjectActivityEvent(id: "bridge:failure", category: "diagnostic",
                        title: "CAD tool connection failed", status: "failed", output: error.localizedDescription))
                    self.loop = nil
                    self.stop()
                    return
                }
            } while self?.rescan == true
            self?.loop = nil
        }
    }

    /// Whether the server that made a request still waits for its answer.
    nonisolated private static func isAwaited(_ request: FileHandle) -> Bool {
        flock(request.fileDescriptor, LOCK_SH | LOCK_NB) != 0
    }

    private func handle(_ file: URL) async {
        let requestID = file.deletingPathExtension().lastPathComponent
        guard UUID(uuidString: requestID) != nil else { return }
        let descriptor = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        let request = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        // The agent may have given up a call that waited for others.
        guard Self.isAwaited(request) else { return }
        var name = "CAD tool"
        var arguments: [String: Any] = [:]
        do {
            let data = try EngineArtifact.read(file, in: requests, maximumBytes: 1_000_000)
            guard let request = try CheckedJSON.read(data, named: "CAD tool request") as? [String: Any],
                  request["id"] as? String == requestID,
                  let toolName = request["name"] as? String,
                  toolName.utf8.count <= 256,
                  let input = request["arguments"] as? [String: Any] else {
                throw LADError.message("The CAD tool request is invalid.")
            }
            name = toolName; arguments = input
        } catch {
            try? writeResponse(["isError": true, "content": [["type": "text", "text": error.localizedDescription]]], id: requestID)
            onActivity(ProjectActivityEvent(id: "tool:\(requestID)", category: "tool", title: name, status: "failed",
                                            output: error.localizedDescription))
            return
        }
        let call = CADAgentToolCall(tools: tools, workspace: access, onActivity: onActivity)
        let running = Task {
            do {
                let result = try await call.perform(id: "tool:\(requestID)", name: name, arguments: arguments,
                                                    checkAvailable: { try Task.checkCancellation() })
                guard !stopped else { return }
                try writeResponse(result.envelope, id: requestID)
            } catch {
                guard Self.isAwaited(request) else { return }
                let message = error is CancellationError ? "The CAD tool call was canceled." : error.localizedDescription
                try? writeResponse(["isError": true, "content": [["type": "text", "text": message]]], id: requestID)
            }
        }
        // A call the agent has given up must not be carried out, nor ask the user.
        let watch = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .funlock, queue: .main)
        let cancelUnlessAwaited: @Sendable () -> Void = { if !Self.isAwaited(request) { running.cancel() } }
        watch.setRegistrationHandler(handler: cancelUnlessAwaited)
        watch.setEventHandler(handler: cancelUnlessAwaited)
        watch.setCancelHandler { try? request.close() }
        watch.activate()
        await withTaskCancellationHandler { await running.value } onCancel: { running.cancel() }
        watch.cancel()
    }

    private func writeResponse(_ object: [String: Any], id: String) throws {
        let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        try Self.write(bytes, named: id + ".json", in: responseDescriptor)
    }

    private static func write(_ data: Data, named name: String, in directory: Int32) throws {
        let temporary = ".response-\(UUID().uuidString)"
        let descriptor = Darwin.openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw LADError.message("The CAD tool response could not be written.") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
            guard Darwin.renameat(directory, temporary, directory, name) == 0 else {
                throw LADError.message("The CAD tool response could not be delivered.")
            }
        } catch {
            try? handle.close()
            Darwin.unlinkat(directory, temporary, 0)
            throw error
        }
    }

    static func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .prettyPrinted, .fragmentsAllowed, .withoutEscapingSlashes]) else {
            return String(describing: value)
        }
        return String(decoding: data, as: UTF8.self)
    }
}
