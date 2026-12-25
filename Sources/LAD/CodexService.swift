import Foundation

struct CodexProgressMessage: Sendable, Equatable {
    let id: String
    let text: String
}

enum CodexProjectResult: Sendable, Equatable {
    case ready(ModelSpec)
    case response(String)
}

/// Why LAD cannot take what an agent delivers.
struct AgentDeliveryRefusal: LocalizedError {
    /// What the agent has to correct.
    let instructions: String
    /// What the user reads instead, where the instructions mean something only to the agent.
    var message: String? = nil

    /// Read by the agent whose tool call was refused.
    var errorDescription: String? { instructions }
}

enum CodexError: LocalizedError {
    case executableMissing(String)
    case resourcesMissing
    case failed(String)
    /// The agent's own words for why it cannot work until the user signs in.
    case signInRequired(String)
    case invalidModel(AgentDeliveryRefusal)

    var errorDescription: String? {
        switch self {
        case .executableMissing(let path):
            return "Codex could not be found\(path.isEmpty ? "" : " at \(path)"). \(CodexExecutable.setupMessage)"
        case .resourcesMissing:
            return "LAD’s design instructions are missing from the app bundle. Rebuild LAD with its Resources directory included."
        case .failed(let detail), .signInRequired(let detail):
            return detail
        case .invalidModel(let refusal):
            return refusal.message ?? Self.unreadable(refusal)
        }
    }

    /// A refused delivery as the agent reads about it in its next request.
    static func unreadable(_ refusal: AgentDeliveryRefusal) -> String {
        "Received an unreadable CAD design. \(refusal.instructions)"
    }
}

/// A response the agent completed before the one that ends its request: it went
/// on to information the user added while it was responding.
struct AgentAnswer: Sendable {
    var message: String
    /// How many of the request's additions the agent had taken in by then.
    var additions: Int
    var colorChanges: [CADPartColorChange]
    var materials: CADPartMaterialPatch
    var demonstrations: [ProjectDemonstration]
    var images: [SourceAttachment]
    var libraryDocuments: [UUID]
}

/// How a request ended after the design it delivers, when the agent went on to
/// information added after that design and delivered no other.
struct AgentFollowUp: Sendable {
    enum Outcome: Sendable { case answered, failed(any Error), stopped }
    /// How many of the request's additions the design takes into account.
    var additions: Int
    var outcome: Outcome
}

/// Runs design requests with the user's authenticated Codex or Claude Code
/// installation; LAD does not handle API keys or tokens. Both agents share the
/// task workspace, LAD tool bridge, file context and response validation.
@MainActor
final class CodexService {
    // Leave headroom below the CLI's observed 1,048,576-character boundary.
    // UTF-8 bytes are a conservative upper bound for its character count.
    nonisolated static let maximumRequestBytes = 1_000_000
    private var activeJob: AgentTaskJob?
    private var activeWorkspace: URL?
    /// The open design's continuing agent conversation, if one has started.
    private var conversation: AgentConversation? {
        didSet { oldValue?.isOpen = false; conversation?.isOpen = true }
    }
    /// This Mac's record of designs' conversations; without it a conversation
    /// lasts only while its design is open.
    private let sessions: AgentSessionCache?
    /// What the user added to the running request, once its task took it in.
    /// A request that runs again in a new session carries it.
    private struct AddedInformation: Sendable {
        var prompt: String
        var attachments: [SourceAttachment]
        var requestView: ProjectRequestView?
        var requestViewModel: ModelSpec?
        var requestViewVersion: ProjectVersionContext.Version?
        /// As the task was sent it.
        var text: String
        var images: [String]
    }
    private var addedInformation: [AddedInformation] = []
    /// Additions still on their way to the task, and the waits for them.
    private var unsettledAdditions = 0
    private var additionWaits: [CheckedContinuation<Void, Never>] = []
    private enum TaskOutcome { case completed, failed, stopped }

    init() { sessions = AgentSessionCache.shared }

    init(sessions: AgentSessionCache?) { self.sessions = sessions }

    var canSteer: Bool { activeJob?.canSteer ?? false }
    var currentTurnID: String? { activeJob?.currentTurnID }
    private var activeBridge: CADAgentBridge?
    /// The network access of the request that runs, or of the last one.
    private weak var networkAccess: AgentNetworkAccess?
    /// What a successful response saves besides its text.
    private struct Delivery {
        var model: ModelSpec?
        /// The build that made the model.
        var artifactID = ""
        var mesh: PreviewMesh?
        var printMesh: PreviewMesh?
        var colorChanges: [CADPartColorChange] = []
        var materials = CADPartMaterialPatch()
        var demonstrations: [ProjectDemonstration] = []
        var images: [SourceAttachment] = []
        var libraryDocuments: [UUID] = []
    }
    private var delivery = Delivery()
    var partColorChanges: [CADPartColorChange] { delivery.colorChanges }
    var partMaterialPatch: CADPartMaterialPatch { delivery.materials }
    /// The demonstrations a successful response saves, staged like part colors.
    var demonstrations: [ProjectDemonstration] { delivery.demonstrations }
    /// The images a successful response saves, staged like demonstrations.
    var responseImages: [SourceAttachment] { delivery.images }
    /// The library documents the agent added, which a successful response shows.
    var responseLibraryDocuments: [UUID] { delivery.libraryDocuments }
    /// A design the agent completed before it went on to added information. It
    /// is the request's result unless a later response delivers another.
    private struct CompletedDesign {
        var model: ModelSpec
        var delivery: Delivery
        /// How many of the request's additions it takes into account.
        var additions: Int
        /// What was staged on the current design by then.
        var currentColors: [CADPartColorChange]
        var currentMaterials: [CADPartMaterialChange]
    }
    private var completedDesign: CompletedDesign?
    private var stopsAfterDelivery = false
    /// What followed the design the last request delivered.
    private(set) var followUp: AgentFollowUp?
    /// The images and documents this request's responses have shown so far, and
    /// its answers' demonstrations. Each belongs to the first one after it.
    private var shown = Set<UUID>()
    private var shownDemonstrations: [ProjectDemonstration] = []
    /// Takes in what the active job completed so far.
    private var takeEarlierResponses: (@MainActor () -> Void)?

    /// Hands the final request's validated geometry to its caller once. The
    /// service keeps no geometry after that handoff; callers take it as soon
    /// as `generate` returns, so it cannot outlive a canceled request.
    func validatedPreview(for model: ModelSpec) -> PreviewMesh? {
        validatedPreviews(for: model).design
    }

    /// The same single-use handoff, with any matching 3D printing version
    /// the agent built during the request.
    func validatedPreviews(for model: ModelSpec) -> (design: PreviewMesh?, print: PreviewMesh?) {
        defer { delivery.model = nil; delivery.mesh = nil; delivery.printMesh = nil }
        guard let built = delivery.model, built.script == model.script, built.units == model.units,
              built.sourceSTEP == model.sourceSTEP, built.inputAssets == model.inputAssets else { return (nil, nil) }
        return (delivery.mesh, delivery.printMesh)
    }

    func generate(
        vendor: AgentVendor = .codex,
        project: AgentConversationKey? = nil,
        prompt: String,
        /// The prompt is LAD's own, with text the user did not write.
        repairing: Bool = false,
        /// The user sent files without words, which are there to be imported.
        importing: Bool = false,
        current: ModelSpec?,
        history: [ChatMessage],
        attachments: [SourceAttachment] = [],
        partLayout: PartLayout? = nil,
        partColors: [String: PartColor] = [:],
        materials: CADPartMaterialContext = CADPartMaterialContext(),
        executable: String,
        model: String,
        reasoningEffort: CodexReasoningEffort = .defaultConfiguration,
        onProgress: @escaping @Sendable (String) -> Void,
        onMessage: @escaping @Sendable (CodexProgressMessage) -> Void = { _ in },
        onActivity: @escaping @Sendable (ProjectActivityEvent) -> Void = { _ in },
        python: String? = nil, threads: Int = 0, engine: EngineService? = nil,
        currentPreview: PreviewMesh? = nil, viewport: CADSceneView? = nil,
        hiddenSolids: Set<Int> = [], solidColors: [Int: PartColor] = [:],
        onSteeringAvailability: @escaping @Sendable (Bool) -> Void = { _ in },
        requestView: ProjectRequestView? = nil, requestViewModel: ModelSpec? = nil,
        revisionModels: [UUID: ModelSpec] = [:], versions: ProjectVersionContext = .empty,
        permissionController: AgentPermissionController? = nil, permissionDesign: AgentPermissionDesign? = nil,
        /// What the user allowed for the request, if that lasts longer than this call.
        networkAccess given: AgentNetworkAccess? = nil,
        onPermissionPending: @escaping @MainActor (Bool) -> Void = { _ in },
        library: ProjectLibraryConnection? = nil,
        attachedImages: [SourceAttachment] = [],
        stagedColors: [CADPartColorChange] = [], stagedMaterials: CADPartMaterialPatch = CADPartMaterialPatch(),
        onAnswer: @escaping @MainActor (AgentAnswer) -> Void = { _ in }
    ) async throws -> CodexProjectResult {
        guard activeJob == nil else { throw CodexError.failed("A design request is already running.") }
        delivery = Delivery(); completedDesign = nil; stopsAfterDelivery = false; followUp = nil
        shown = []; shownDemonstrations = []; addedInformation = []
        let network = given ?? AgentNetworkAccess()
        networkAccess = network
        defer { if given == nil { network.end() } }
        let requestedExecutable = executable.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let executableURL = vendor.resolveExecutable(requestedExecutable) else {
            if vendor == .codex { throw CodexError.executableMissing(requestedExecutable) }
            throw CodexError.failed("Claude Code could not be found\(requestedExecutable.isEmpty ? "" : " at \(requestedExecutable)"). \(ClaudeExecutable.setupMessage)")
        }
        guard let instructionsURL = Bundle.module.url(forResource: "model-instructions", withExtension: "md", subdirectory: "Resources"),
              let schemaURL = Bundle.module.url(forResource: "model-schema", withExtension: "json", subdirectory: "Resources") else {
            throw CodexError.resourcesMissing
        }
        let instructions = try String(contentsOf: instructionsURL, encoding: .utf8)
        let runtime = try await CADRuntimeManager.resolvePython(python)
        try Task.checkCancellation()
        let taskRuntime = URL(fileURLWithPath: (runtime as NSString).expandingTildeInPath).standardizedFileURL.path
        let server = ResourcePaths.root.appendingPathComponent("Engine/agent_server.py")
        guard FileManager.default.fileExists(atPath: server.path) else { throw CodexError.resourcesMissing }
        let guidance = try AgentGuidance(instructions: instructions, server: server)
        let selectedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let effort = reasoningEffort == .defaultConfiguration ? nil : reasoningEffort.rawValue
        let schema = try Data(contentsOf: schemaURL)

        // A design keeps one conversation with one agent. Another agent cannot
        // resume it, and a conversation the agent cannot resume is replaced.
        if let current = conversation, current.vendor != vendor { discard(current) }
        let continuing = try conversation ?? project.flatMap { sessions?.conversation(for: $0, vendor: vendor) }
            ?? newConversation(vendor)
        conversation = continuing
        if let project { sessions?.use(continuing, for: project) }

        let userTexts = history.filter { $0.role == "user" }.map(\.content) + (repairing ? [] : [prompt])

        // How the latest attempt's agent ended.
        var agentOutcome: TaskOutcome?

        func runTurn(in conversation: AgentConversation, adding added: [AddedInformation] = []) async throws -> CodexProjectResult {
            await conversation.beginRequest()
            defer { conversation.endRequest() }
            await additionsSettle()
            try Task.checkCancellation()
            let directory = conversation.workspace
            let resumeID = conversation.sessionID
            agentOutcome = nil
            if resumeID != nil, conversation.unreceivedAfter == nil, let last = history.last?.id {
                // Until the session takes this request in, its knowledge ends before it.
                conversation.unreceivedAfter = last
                if let project = conversation.project { sessions?.store(conversation, for: project) }
            }
            let bridge: CADAgentBridge
            do {
                try conversation.prepareForRequest()
                bridge = try CADAgentBridge(workspace: directory, python: taskRuntime,
                    threads: threads > 0 ? threads : ProcessInfo.processInfo.activeProcessorCount,
                    current: current, currentPreview: currentPreview, engine: engine ?? EngineService(),
                    viewport: viewport, requestViews: history.compactMap(\.requestView) + (requestView.map { [$0] } ?? []),
                    hiddenSolids: hiddenSolids, solidColors: solidColors, onActivity: onActivity,
                    referenceAssets: requestViewModel?.inputAssets ?? [], versions: versions,
                    partLayout: partLayout, partColors: partColors, materials: materials,
                    permissionController: permissionController, permissionDesign: permissionDesign,
                    library: library, attachedImages: attachedImages, stagedColors: stagedColors, stagedMaterials: stagedMaterials)
            } catch {
                // Never leave a design with a workspace that cannot host its tasks.
                if self.conversation === conversation { discard(conversation) }
                throw error
            }
            activeBridge = bridge
            defer { bridge.stop(); if activeBridge === bridge { activeBridge = nil } }
            for item in added {
                try bridge.tools.registerReferenceAssets(item.requestViewModel?.inputAssets ?? [])
                if let view = item.requestView { bridge.tools.registerRequestView(view, on: item.requestViewVersion) }
            }
            let currentPrompt = vendor == .claude && resumeID != nil ? await ClaudeExecutable.currentPromptArguments(for: executableURL) : []
            func arguments(resuming sessionID: String?) throws -> [String] {
                switch vendor {
                case .codex:
                    return ["app-server", "--listen", "stdio://"]
                        + (try CADAgentBridge.codexArguments(workspace: directory))
                case .claude:
                    return try ClaudeCodeJob.arguments(model: selectedModel, effort: effort, schema: schema,
                                                       workspace: directory, python: taskRuntime, server: server,
                                                       instructions: instructions, resumeSessionID: sessionID) + currentPrompt
                }
            }
            let firstArguments = try arguments(resuming: resumeID)

            let unreceivedAfter = conversation.unreceivedAfter
            let guidanceUpdate = vendor == .claude && resumeID != nil && conversation.guidance != guidance.digest ? guidance.requestUpdate : nil
            let libraryContents = try library.map { connection in
                let current = try connection.library()
                return ProjectLibrarySummary(documents: current.documentCount, folders: current.folderCount)
            }
            let preparation = Task.detached(priority: .userInitiated) {
                // The request's image limits; the images were checked when attached.
                try SourceImport.validateAttachments(attachments.filter(\.isImage))
                let contextLayout = partLayout.map { layout in
                    var copy = layout
                    copy.nodes = PartColorState.nodesWithCurrentColors(layout.nodes, stored: partColors)
                    return copy
                }
                let inputs = CodexGeometryInputs()
                let files = try CodexFileContext.prepare(current: current, history: history, attachments: attachments, directory: directory,
                    partLayout: contextLayout, requestView: requestView, requestViewModel: requestViewModel,
                    revisionModels: revisionModels, inputs: inputs)
                // Staged after LAD's context, in its own folders.
                let additions = try added.map {
                    try Self.makeSteeringRequest(prompt: $0.prompt, attachments: $0.attachments, directory: directory,
                                                 requestView: $0.requestView, requestViewModel: $0.requestViewModel, inputs: inputs)
                }
                return (text: try Self.makeRequest(prompt: prompt, current: current, history: history, files: files,
                                                   workspace: directory, python: taskRuntime, versions: versions,
                                                   resuming: resumeID != nil, guidanceUpdate: guidanceUpdate, unreceivedAfter: unreceivedAfter,
                                                   additions: additions.map(\.text), library: libraryContents),
                        images: files.currentImagePaths + additions.flatMap(\.images))
            }
            let request = try await withTaskCancellationHandler { try await preparation.value } onCancel: { preparation.cancel() }

            let temporary = directory.appendingPathComponent("tmp", isDirectory: true)
            let cache = directory.appendingPathComponent(".cache", isDirectory: true)
            let taskEnvironment = ["LAD_PYTHON": taskRuntime, "LAD_WORKSPACE": directory.path, "TMPDIR": temporary.path,
                                   "XDG_CACHE_HOME": cache.path, "PIP_CACHE_DIR": cache.appendingPathComponent("pip").path,
                                   "MPLCONFIGDIR": cache.appendingPathComponent("matplotlib").path, "PYTHONDONTWRITEBYTECODE": "1"]

            func answer(_ message: String, additions: Int, _ content: Delivery) {
                onAnswer(AgentAnswer(message: message, additions: additions, colorChanges: content.colorChanges,
                                     materials: content.materials, demonstrations: content.demonstrations,
                                     images: content.images, libraryDocuments: content.libraryDocuments))
            }

            func showImagesAndDocuments() {
                delivery.images = bridge.tools.responseImages().filter { shown.insert($0.id).inserted }
                delivery.libraryDocuments = bridge.tools.responseLibraryDocuments().filter { shown.insert($0).inserted }
            }

            /// What LAD makes of the agent's final response: a design or an
            /// answer, or `CodexError.invalidModel` with what the agent must correct.
            func accept(_ data: Data) throws -> CodexProjectResult {
                do {
                    let response = try JSONDecoder().decode(CodexProjectResponse.self, from: data)
                    guard ["ready", "message", "unsupported"].contains(response.status) else {
                        throw AgentDeliveryRefusal(instructions: "The response has an unknown design status.")
                    }
                    if response.status != "ready" {
                        guard response.model == nil else {
                            throw AgentDeliveryRefusal(instructions: "A conversational response must not contain a replacement design.",
                                                       message: "The agent returned an answer and a design at once.")
                        }
                        let message = response.message.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !message.isEmpty, message.utf8.count <= 1_000_000 else {
                            throw AgentDeliveryRefusal(instructions: "A conversational response must include a message of at most 1 MB.",
                                                       message: message.isEmpty ? "The agent’s answer was empty." : "The agent’s answer was too long.")
                        }
                        delivery = Delivery()
                        if response.status == "message" {
                            if var design = completedDesign {
                                let id = design.delivery.artifactID
                                (design.delivery.colorChanges, design.delivery.materials) =
                                    bridge.tools.stagedWork(onCompleted: id, since: design.currentColors, design.currentMaterials)
                                design.delivery.demonstrations = bridge.tools.demonstrations(on: id)
                                completedDesign = design
                            } else {
                                delivery.colorChanges = bridge.tools.partColorChanges()
                                delivery.materials = bridge.tools.partMaterialPatch()
                            }
                            delivery.demonstrations = bridge.tools.demonstrations().filter { !shownDemonstrations.contains($0) }
                            shownDemonstrations += delivery.demonstrations
                            showImagesAndDocuments()
                        }
                        return .response(message)
                    }
                    guard let design = response.model else { throw AgentDeliveryRefusal(instructions: "No completed design was provided.") }
                    try ProjectRoom(revisions: versions.versions.count).requireVersion()
                    let reorganizePartIDs = design.reorganizePartIDs?.isEmpty == true ? nil : design.reorganizePartIDs
                    if let ids = reorganizePartIDs {
                        guard ids.count <= 8_192, ids.allSatisfy(PartNaming.isID) else {
                            throw AgentDeliveryRefusal(instructions: "The requested parts layout changes are invalid.")
                        }
                    }
                    // The response names the build it delivers; LAD saves that
                    // build's exact program and inputs, which the agent need not repeat.
                    let candidate = try bridge.tools.deliveredCandidate(artifactID: design.artifactID, title: design.title,
                                                                        summary: design.summary, reorganizePartIDs: reorganizePartIDs)
                    let specification = candidate.model
                    // The design as it was must not pass for an import of source
                    // files. An agent that means to change only its title or
                    // summary delivers the current design, not a build like it.
                    if attachments.contains(where: { !$0.isImage }), let current, candidate.colorChanges.isEmpty,
                       candidate.materials == CADPartMaterialPatch(), Self.keepsGeometryAndParts(of: current, in: specification) {
                        let describesAnew = design.artifactID == "current"
                            && (specification.title != current.title || specification.summary != current.summary)
                        let shows = !bridge.tools.demonstrations(on: design.artifactID).isEmpty
                            || bridge.tools.responseImages().contains { !shown.contains($0.id) }
                            || bridge.tools.responseLibraryDocuments().contains { !shown.contains($0) }
                        if importing || !describesAnew && !shows {
                            throw AgentDeliveryRefusal(
                                instructions: "Source files were attached to this request, but your response delivers the current design unchanged. Build what the request asks for from these files and deliver that build. If they call for no change of the design, or cannot be translated faithfully, say so in a message or unsupported response instead."
                                    + (importing ? "" : " If the request changes only the title or summary, deliver the artifact current with them."),
                                message: "The agent returned the existing design without what the attached files describe. Try describing the features you want translated, or request an approximation explicitly.")
                        }
                    }
                    delivery = Delivery(model: specification, artifactID: design.artifactID, mesh: candidate.preview,
                                        printMesh: bridge.tools.validatedPrintPreview(for: specification),
                                        colorChanges: candidate.colorChanges, materials: candidate.materials,
                                        demonstrations: bridge.tools.demonstrations(on: design.artifactID))
                    showImagesAndDocuments()
                    // It replaces a design completed earlier, whose summary stays in the conversation.
                    if let replaced = completedDesign {
                        completedDesign = nil
                        answer(replaced.model.summary, additions: replaced.additions,
                               Delivery(images: replaced.delivery.images, libraryDocuments: replaced.delivery.libraryDocuments))
                    }
                    return .ready(specification)
                } catch let error as CodexError {
                    throw error
                } catch is CancellationError {
                    throw CancellationError()
                } catch let refusal as AgentDeliveryRefusal {
                    throw CodexError.invalidModel(refusal)
                } catch {
                    throw CodexError.invalidModel(AgentDeliveryRefusal(instructions: error.localizedDescription))
                }
            }

            bridge.tools.onPermissionPending = onPermissionPending
            bridge.tools.networkAccess = network
            defer { network.onAllowed = nil; network.onRevoked = nil }
            try Task.checkCancellation()
            bridge.start()
            var input = (text: request.text, images: request.images)
            // The next process gets the request itself, not what continues it.
            var opens = true
            // Information the agent had not taken in when its process was ended.
            var waiting: [AddedInformation] = []
            // A response LAD cannot accept gets one correction in the same
            // session, with this turn's tools, so its builds stay valid.
            var rejection: AgentDeliveryRefusal?
            // The next attempt goes on in the session the last one left.
            var goesOn = false
            // Why LAD could not accept an earlier response, until a later one
            // delivers a design.
            var earlierFailure: (any Error)?
            while true {
                if network.wasTakenBack {
                    network.wasTakenBack = false
                    onActivity(ProjectActivityEvent(id: "server:network:\(UUID().uuidString)", category: "lifecycle",
                        title: "Network access turned off", status: "completed",
                        output: "This request’s permission was taken back. Its commands were stopped, and the agent continues without network access."))
                    input.text = ([input.text, Self.revocationNotice].filter { !$0.isEmpty } + waiting.map(\.text)).joined(separator: "\n\n")
                    input.images += waiting.flatMap(\.images)
                    waiting = []
                }
                let correcting = rejection != nil
                let sessionID = goesOn ? conversation.sessionID : resumeID
                let onEarlierResponse: @Sendable () -> Void = { [weak self] in
                    Task { @MainActor in self?.takeEarlierResponses?() }
                }
                let job: AgentTaskJob
                switch vendor {
                case .codex:
                    job = CodexAppServerJob(executable: executableURL, arguments: firstArguments, directory: directory,
                        model: selectedModel, effort: effort, schema: schema,
                        server: CADAgentBridge.codexServer(workspace: directory, python: taskRuntime, server: server),
                        instructions: instructions, resumeThreadID: sessionID,
                        instructionsUpdate: conversation.guidance == guidance.digest ? nil : guidance.sessionUpdate,
                        networkAccess: network.isOn,
                        onProgress: onProgress, onMessage: onMessage,
                        onActivity: onActivity, onSteeringAvailability: onSteeringAvailability,
                        onEarlierResponse: onEarlierResponse, environment: taskEnvironment)
                case .claude:
                    job = ClaudeCodeJob(executable: executableURL, arguments: goesOn ? try arguments(resuming: sessionID) : firstArguments,
                        directory: directory, resuming: sessionID != nil,
                        webPages: AgentWebPages(found: conversation.webPages, namedIn: userTexts + addedInformation.map(\.prompt)),
                        networkAccess: network.isOn, onProgress: onProgress, onMessage: onMessage, onActivity: onActivity,
                        onSteeringAvailability: onSteeringAvailability, onEarlierResponse: onEarlierResponse,
                        environment: taskEnvironment)
                }
                // Network access in the task sandbox follows allowed permission decisions.
                network.onAllowed = { [weak job] operation in job?.grantNetworkAccess(for: operation) }
                network.onRevoked = { [weak job, weak bridge] in
                    // The agent starts over and asks again; nothing waits for this answer.
                    bridge?.tools.cancelPermissionRequest()
                    job?.revokeNetworkAccess()
                }
                let text = opens && network.isOn ? Self.networkNotice(network.operations) + "\n\n" + input.text : input.text
                activeJob = job
                activeWorkspace = directory
                defer { if activeJob === job { activeJob = nil; activeWorkspace = nil } }
                try Task.checkCancellation()
                let earlierAdditions = addedInformation.count
                var taken = 0
                takeEarlierResponses = { [self] in
                    for response in job.earlierResponses.dropFirst(taken) {
                        taken += 1
                        let additions = earlierAdditions + response.additions
                        do {
                            switch try accept(response.data) {
                            case .response(let message): answer(message, additions: additions, delivery)
                            case .ready(let model):
                                earlierFailure = nil
                                completedDesign = CompletedDesign(model: model, delivery: delivery, additions: additions,
                                    currentColors: bridge.tools.partColorChanges(),
                                    currentMaterials: bridge.tools.partMaterialPatch().changes)
                            }
                        } catch { earlierFailure = error }
                    }
                }
                let data: Data
                do {
                    defer { if activeJob === job { takeEarlierResponses?(); takeEarlierResponses = nil } }
                    data = try await withTaskCancellationHandler {
                        try await job.run(input: Data(text.utf8), imagePaths: input.images)
                    } onCancel: { job.cancel() }
                    record(job, guidance: guidance, in: conversation, outcome: .completed)
                    agentOutcome = .completed
                } catch is AgentNetworkAccessRevoked {
                    record(job, guidance: guidance, in: conversation, outcome: .stopped)
                    try Task.checkCancellation()
                    guard !stopsAfterDelivery else { throw CancellationError() }
                    if job.receivedRequest { input = ("", []); opens = false }
                    waiting = Array(addedInformation.dropFirst(earlierAdditions + job.takenAdditions))
                    goesOn = true
                    continue
                } catch let unavailable as AgentConversationUnavailable {
                    if self.conversation === conversation { discard(conversation) }
                    // A correction that cannot resume the session leaves the
                    // rejected response as the outcome; the request is not run again.
                    if let rejection { throw CodexError.invalidModel(rejection) }
                    throw unavailable
                } catch {
                    // Stopped and failed tasks leave the agent's session intact, so
                    // the design's next request continues it.
                    let outcome: TaskOutcome = error is CodexError ? .failed : .stopped
                    record(job, guidance: guidance, in: conversation, outcome: outcome)
                    agentOutcome = outcome
                    guard case CodexError.signInRequired(let detail) = error else { throw error }
                    throw CodexError.signInRequired("Configuration and sign-in are required. Complete setup in your installed app or CLI, then try again.\n\n\(String(detail.suffix(1_600)))")
                }
                try Task.checkCancellation()
                do {
                    let result = try accept(data)
                    if case .response(let message) = result, completedDesign != nil || earlierFailure != nil {
                        answer(message, additions: addedInformation.count, delivery)
                        if let failure = earlierFailure { earlierFailure = nil; throw failure }
                        return deliverCompletedDesign(.answered) ?? result
                    }
                    return result
                } catch CodexError.invalidModel(let refusal) where !correcting && !stopsAfterDelivery {
                    onActivity(ProjectActivityEvent(id: "server:response:\(UUID().uuidString)", category: "lifecycle",
                        title: "Response not accepted", status: "failed",
                        output: String((refusal.message ?? refusal.instructions).suffix(2_400)) + "\n\nThe agent was asked to correct its response."))
                    input = (Self.correctionRequest(refusal.instructions), [])
                    opens = false
                    rejection = refusal
                    goesOn = true
                    earlierFailure = nil // An answer can be all that corrects both.
                }
            }
        }

        /// A design the agent completed stands, whatever becomes of the
        /// information added after it.
        func runTask(in conversation: AgentConversation, adding added: [AddedInformation] = []) async throws -> CodexProjectResult {
            do {
                return try await runTurn(in: conversation, adding: added)
            } catch {
                try Task.checkCancellation()
                let outcome: AgentFollowUp.Outcome = stopsAfterDelivery ? .stopped : .failed(error)
                guard let result = deliverCompletedDesign(outcome) else { throw error }
                return result
            }
        }

        do {
            return try await runTask(in: continuing)
        } catch let unavailable as AgentConversationUnavailable where continuing.sessionID != nil {
            // A resumed session that is gone, full or refused cannot take this
            // request; a new one can. A new session would fail the same way.
            await additionsSettle()
            try Task.checkCancellation()
            let title = switch unavailable.reason {
            case .missing: "Earlier session not resumed"
            case .full: "Session context full"
            case .rejected: "Session history rejected"
            }
            onActivity(ProjectActivityEvent(id: "server:conversation:\(UUID().uuidString)", category: "lifecycle",
                title: title, status: "failed",
                output: String(unavailable.detail.suffix(2_400)) + "\n\nThe request continues in a new session."))
            let fresh = try newConversation(vendor)
            conversation = fresh
            if let project { sessions?.use(fresh, for: project) }
            return try await runTask(in: fresh, adding: addedInformation)
        } catch let failure where agentOutcome == .failed && continuing.failedRequests >= 2 {
            // The session keeps failing its requests, or cannot be resumed. A new
            // session that completes this one replaces it; otherwise it continues.
            await additionsSettle()
            try Task.checkCancellation()
            onActivity(ProjectActivityEvent(id: "server:conversation:\(UUID().uuidString)", category: "lifecycle",
                title: "Session failed again", status: "failed",
                output: String(failure.localizedDescription.suffix(2_400)) + "\n\nThe request runs once more in a new session."))
            let fresh = try newConversation(vendor)
            let carried = addedInformation
            do {
                let result = try await runTask(in: fresh, adding: carried)
                adopt(fresh, replacing: continuing, project: project)
                return result
            } catch {
                if agentOutcome == .completed { adopt(fresh, replacing: continuing, project: project) }
                else {
                    // A new session failing as well shows that the cause is not the session.
                    if agentOutcome == .failed { continuing.failedRequests = 0 }
                    // It took in additions the design's session never received.
                    if addedInformation.count > carried.count, continuing.unreceivedAfter == nil {
                        continuing.unreceivedAfter = history.last?.id
                    }
                    if let project = continuing.project { sessions?.store(continuing, for: project) }
                }
                throw error
            }
        }
    }

    /// Continues a task that lost its network access.
    nonisolated static let revocationNotice = """
    LAD interrupted this turn because the user took back the permission this design had. Network access is off again, also for operations that were allowed earlier, and every command this task had running was stopped. Continue the current design request from where you stopped without repeating completed work. Before anything that needs the network, call lad_request_permission again and proceed only if it returns allowed true. Finish with the final response JSON as instructed.
    """

    /// Tells a session what the user allowed in the request before the session got it.
    nonisolated static func networkNotice(_ operations: [String]) -> String {
        "NETWORK ACCESS: on for the rest of this request. The user allowed:\n" + operations.map { "- \($0)" }.joined(separator: "\n")
            + "\nCall lad_request_permission for anything else that needs it."
    }

    nonisolated private static func keepsGeometryAndParts(of current: ModelSpec, in delivered: ModelSpec) -> Bool {
        delivered.script == current.script && delivered.units == current.units && delivered.sourceSTEP == current.sourceSTEP
            && (delivered.inputAssets ?? []) == (current.inputAssets ?? []) && delivered.reorganizePartIDs == nil
    }

    private func deliverCompletedDesign(_ outcome: AgentFollowUp.Outcome) -> CodexProjectResult? {
        guard let design = completedDesign else { return nil }
        completedDesign = nil
        delivery = design.delivery
        followUp = AgentFollowUp(additions: design.additions, outcome: outcome)
        return .ready(design.model)
    }

    /// Stops the work on information added after a design the agent completed,
    /// so that the request ends with that design. False when there is none, or
    /// when its task is already stopping.
    func stopAfterCompletedDesign() -> Bool {
        takeEarlierResponses?() // One that has just arrived counts as well.
        guard completedDesign != nil, !stopsAfterDelivery, let activeJob else { return false }
        stopsAfterDelivery = true
        networkAccess?.end()
        activeJob.cancel()
        return true
    }

    /// Notes how the task left the agent's thread or session. The design's
    /// conversation keeps it for the next request, and on this Mac for the
    /// design's next opening, also when closing the design stopped the task.
    private func record(_ job: AgentTaskJob, guidance: AgentGuidance, in conversation: AgentConversation, outcome: TaskOutcome) {
        // The agent does not keep a session that took no request.
        if job.receivedRequest, let id = job.conversationID { conversation.sessionID = id }
        if !job.foundWebPages.isEmpty { conversation.webPages = job.foundWebPages }
        if job.receivedRequest {
            conversation.unreceivedAfter = nil
            conversation.guidance = guidance.digest
            // The session works: it completed a response in this task.
            if !job.earlierResponses.isEmpty { conversation.failedRequests = 0 }
        }
        switch outcome {
        case .completed: conversation.failedRequests = 0
        // Also when the agent could not resume it for the request.
        case .failed where conversation.sessionID != nil: conversation.failedRequests += 1
        case .failed, .stopped: break
        }
        if let project = conversation.project { sessions?.store(conversation, for: project) }
    }

    /// Makes a new session that completed a request the design's session kept
    /// failing the design's conversation, unless that conversation ended.
    private func adopt(_ fresh: AgentConversation, replacing failing: AgentConversation, project: AgentConversationKey?) {
        guard conversation === failing else { return }
        discard(failing)
        conversation = fresh
        if let project { sessions?.store(fresh, for: project) }
    }

    /// Returns once every addition sent to a task that ended has its answer.
    private func additionsSettle() async {
        guard unsettledAdditions > 0 else { return }
        await withCheckedContinuation { additionWaits.append($0) }
    }

    private func newConversation(_ vendor: AgentVendor) throws -> AgentConversation {
        try AgentConversation(vendor: vendor, in: sessions?.directory ?? FileManager.default.temporaryDirectory)
    }

    /// Ends a conversation that will not continue. Its workspace is removed
    /// once no task still uses it.
    private func discard(_ conversation: AgentConversation) {
        conversation.keepsWorkspace = false
        conversation.project = nil
        sessions?.forget(conversation)
        if self.conversation === conversation { self.conversation = nil }
    }

    /// Ends the design's agent conversation when the design closes or is
    /// replaced. A cached conversation keeps its workspace for the design's
    /// next opening; any other workspace is removed once no task still uses it.
    func endConversation() {
        cancel()
        conversation = nil
    }

    /// The size of a design's library, for a request.
    struct ProjectLibrarySummary: Sendable {
        var documents: Int
        var folders: Int
    }

    /// LAD's design instructions, including the rules for every request and for
    /// a continued conversation, travel as the agent's system or developer
    /// instructions, not in this request, so a resumed session does not collect
    /// a copy of them with every turn. A session that began with other ones is
    /// updated once (`AgentGuidance`). The saved conversation is a staged file
    /// the agent reads as needed. A resumed conversation already holds the
    /// earlier requests and the agent's own work, so only what LAD recorded
    /// since the agent's last turn is part of the request itself.
    nonisolated private static func makeRequest(prompt: String, current: ModelSpec?, history: [ChatMessage], files: CodexFileContext,
                                                workspace: URL, python: String, versions: ProjectVersionContext,
                                                resuming: Bool = false, guidanceUpdate: String? = nil, unreceivedAfter: UUID? = nil,
                                                additions: [String] = [], library: ProjectLibrarySummary? = nil) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var request = ""
        if resuming { request += "CONTINUING THIS DESIGN'S CONVERSATION\n\n" }
        if let guidanceUpdate { request += guidanceUpdate + "\n\n" }
        request += "DESIGN CONTEXT\n"
        request += "TASK WORKSPACE: \(workspace.path)\nLAD PYTHON RUNTIME: \(python)\n\n"
        let count = versions.versions.count
        request += "VERSION HISTORY: " + (count == 1 ? "1 saved version." : "\(count) saved versions.")
        if let id = versions.selectedRevisionID { request += " The selected design version ID is \(id.uuidString)." }
        if count >= ProjectStore.maximumRevisions {
            request += " The design holds no more, so respond with a message, which can still apply staged part colors and materials. If the request needs a changed design, tell the user that Save New continues from the current version in a new design."
        }
        request += "\n\n"
        if let library {
            let documents = library.documents == 1 ? "1 document" : "\(library.documents) documents"
            let folders = library.folders == 1 ? "1 folder" : "\(library.folders) folders"
            request += "DESIGN LIBRARY: " + (library.documents + library.folders == 0 ? "empty." : "\(documents) and \(folders).") + "\n\n"
        }
        if let current, let modelPath = files.currentModelPath {
            request += "CURRENT MODEL FILE:\n" + String(decoding: try encoder.encode(modelPath), as: UTF8.self) + "\n\n"
            if current.sourceSTEP != nil {
                request += "NATIVE STEP GEOMETRY AVAILABLE: \(current.sourceName ?? "source.step"), as `imported_model`.\n\n"
            }
        }
        if let path = files.inputAssetsPath {
            request += "GEOMETRY INPUT MANIFEST FILE:\n" + String(decoding: try encoder.encode(path), as: UTF8.self) + "\n\n"
        }
        if !files.sources.isEmpty {
            request += "ATTACHED SOURCE FILE REFERENCES (JSON):\n"
            request += String(decoding: try encoder.encode(files.sources), as: UTF8.self) + "\n\n"
        }
        if let path = files.imageManifestPath {
            request += "IMAGE REFERENCE MANIFEST FILE:\n" + String(decoding: try encoder.encode(path), as: UTF8.self) + "\n\n"
            if !files.images.isEmpty {
                request += "CURRENT IMAGE FILE REFERENCES (JSON):\n"
                request += String(decoding: try encoder.encode(files.images), as: UTF8.self) + "\n\n"
            }
        }
        if let layoutPath = files.partLayoutPath {
            request += "CURRENT PARTS LAYOUT FILE:\n" + String(decoding: try encoder.encode(layoutPath), as: UTF8.self) + "\n\n"
        }
        if let view = files.requestView, let path = files.requestViewPath {
            request += try requestViewRequest(view, path: path, originMatchesCurrent: files.requestViewOriginMatchesCurrent, encoder: encoder)
        }
        if let path = files.requestViewManifestPath {
            request += "SAVED REQUEST VIEW MANIFEST FILE:\n" + String(decoding: try encoder.encode(path), as: UTF8.self) + "\n\n"
        }
        if let path = files.demonstrationManifestPath {
            request += "SAVED DEMONSTRATION MANIFEST FILE:\n" + String(decoding: try encoder.encode(path), as: UTF8.self) + "\n\n"
        }
        if let path = files.conversationPath {
            request += "CONVERSATION FILE:\n" + String(decoding: try encoder.encode(path), as: UTF8.self) + "\n\n"
        }
        if resuming {
            // What the agent has not seen: LAD's outcome of the last request
            // the session took in (its validated result, a failure, cancellation
            // or repair notice), and any later request that never reached it.
            let received = unreceivedAfter.flatMap { id in history.firstIndex { $0.id == id } }.map { $0 + 1 } ?? history.endIndex
            let lastReceived = history[..<received].lastIndex { $0.role == "user" }
            let since = CodexFileContext.savedConversation(Array(history[(lastReceived.map { $0 + 1 } ?? history.endIndex)...])).suffix(16)
            if !since.isEmpty { request += "SINCE YOUR LAST TURN:\n" }
            for message in since {
                let phase = message.role == "assistant" ? message.phase.map { " [\($0)]" } ?? "" : ""
                request += "\(message.role.uppercased())\(phase): \(String((message.agentContent ?? message.content).prefix(6_000)))\n\n"
            }
        }
        request += "USER REQUEST:\n\(prompt)"
        for addition in additions { request += "\n\n" + addition }
        guard request.utf8.count <= maximumRequestBytes else {
            throw CodexError.failed("The design request is too long to send. Shorten the message or reference a local source file instead of pasting its contents. No request was sent; the current design is preserved.")
        }
        return request
    }

    /// Asks the agent to correct a final response LAD could not accept. The
    /// turn's tools keep running, so its builds and staged changes remain.
    nonisolated static func correctionRequest(_ reason: String) -> String {
        "LAD could not accept your final response: \(reason)\nThis turn's builds, artifact IDs and staged changes are still available. Send a corrected final response."
    }

    /// What becomes of the work staged on a design LAD rejected, for the
    /// request to repair it. Empty when nothing was staged.
    nonisolated static func stagedWork(colors: [CADPartColorChange], materials: CADPartMaterialPatch, images: [SourceAttachment],
                                       demonstrations: [ProjectDemonstration]) -> String {
        func item(_ name: String, _ values: [String]) -> String? {
            guard !values.isEmpty else { return nil }
            let encoder = JSONEncoder(); encoder.outputFormatting = .withoutEscapingSlashes
            // Bounded, so that no number of parts makes the request too long to send.
            let listed = (try? encoder.encode(Array(values.prefix(100)))).map { String(decoding: $0, as: UTF8.self) } ?? ""
            return "- \(name): \(listed)" + (values.count > 100 ? " and \(values.count - 100) more" : "")
        }
        let parts = [item("part colors", colors.map(\.partID)), item("part materials", materials.changes.map(\.partID))].compactMap { $0 }
        let response = [item("materials you defined", materials.definitions.map(\.name)),
                        item("attached images", images.map(CADAgentTools.imageTitle(of:)))].compactMap { $0 }
        let dropped = [item("demonstrations", demonstrations.map(\.title))].compactMap { $0 }
        return [("LAD kept what you staged on the rejected design for these part IDs. It applies to the parts with the same IDs in every design you build now, until you stage something else for them:", parts),
                ("LAD also kept, for your response:", response),
                ("LAD did not keep these, because they were made for the rejected geometry. Your response includes them only if you stage them again:", dropped)]
            .filter { !$0.1.isEmpty }.map { "\n\n" + ([$0.0] + $0.1).joined(separator: "\n") }.joined()
    }

    /// Adds references and user text to the same active turn. A successful
    /// acknowledgement remains valid if that turn completes immediately after it.
    func steer(prompt: String, attachments: [SourceAttachment] = [], requestView: ProjectRequestView? = nil,
               requestViewModel: ModelSpec? = nil, requestViewVersion: ProjectVersionContext.Version? = nil) async throws -> String {
        guard let job = activeJob, job.canSteer, let directory = activeWorkspace else {
            throw CodexSteeringError.unavailable
        }
        unsettledAdditions += 1
        defer {
            unsettledAdditions -= 1
            if unsettledAdditions == 0 {
                let waits = additionWaits
                additionWaits = []
                for wait in waits { wait.resume() }
            }
        }
        try activeBridge?.tools.registerReferenceAssets(requestViewModel?.inputAssets ?? [])
        if let requestView { activeBridge?.tools.registerRequestView(requestView, on: requestViewVersion) }
        let request = try await Task.detached(priority: .userInitiated) {
            try Self.makeSteeringRequest(prompt: prompt, attachments: attachments, directory: directory,
                                         requestView: requestView, requestViewModel: requestViewModel)
        }.value
        guard activeJob === job else { throw CodexSteeringError.unavailable }
        job.addWebPages(namedIn: prompt)
        let turn = try await job.steer(text: request.text, imagePaths: request.images)
        addedInformation.append(AddedInformation(prompt: prompt, attachments: attachments, requestView: requestView,
                                                 requestViewModel: requestViewModel, requestViewVersion: requestViewVersion,
                                                 text: request.text, images: request.images))
        return turn
    }

    nonisolated private static func makeSteeringRequest(prompt: String, attachments: [SourceAttachment], directory: URL,
                                                       requestView: ProjectRequestView?, requestViewModel: ModelSpec?,
                                                       inputs: CodexGeometryInputs = CodexGeometryInputs()) throws -> (text: String, images: [String]) {
        var request = "ADDITIONAL USER INFORMATION FOR THE CURRENT DESIGN TASK:\n" + prompt
        // Each accepted/rejected steering attempt has immutable local context;
        // an edit or later send must never replace an earlier snapshot's files.
        let folder = "context/additional-\(UUID().uuidString)"
        let imageAttachments = attachments.filter(\.isImage)
        guard attachments.count - imageAttachments.count <= SourceImport.maximumFiles else {
            throw CodexError.failed("Attach fewer source files to the follow-up.")
        }
        try SourceImport.validateAttachments(imageAttachments)
        var imagePaths: [String] = []
        if !attachments.isEmpty {
            let workspace = try CADAgentWorkspace(directory: directory)
            var references: [CodexSourceReference] = []
            var imageReferences: [CodexSourceReference] = []
            var bytes = 0
            for (index, attachment) in attachments.enumerated() {
                let data = attachment.data
                if !attachment.isImage {
                    bytes += data.count
                    guard data.count <= SourceImport.maximumFileBytes, bytes <= SourceImport.maximumTotalBytes else {
                        throw CodexError.failed("Source attachments exceed the follow-up size limit.")
                    }
                }
                let ext = attachment.isImage ? attachment.fileExtension :
                    SourceImport.supportedExtensions.contains(attachment.fileExtension) ? attachment.fileExtension : "txt"
                let path = try workspace.write(data, path: folder + String(format: "/source-%03d.%@", index + 1, ext))
                let reference = CodexSourceReference(name: attachment.name, path: attachment.path, readPath: path.path,
                                                     sha256: attachment.sha256, byteCount: data.count, attachmentID: attachment.id)
                if attachment.isImage {
                    imageReferences.append(reference)
                    imagePaths.append(path.path)
                } else { references.append(reference) }
            }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            if !references.isEmpty {
                request += "\n\nATTACHED SOURCE FILE REFERENCES (JSON):\n" + String(decoding: try encoder.encode(references), as: UTF8.self)
            }
            if !imageReferences.isEmpty {
                request += "\n\nATTACHED IMAGE FILE REFERENCES (JSON):\n" + String(decoding: try encoder.encode(imageReferences), as: UTF8.self)
            }
        }
        if let requestView {
            let path = try CodexFileContext.stageRequestView(requestView, originModel: requestViewModel, directory: directory,
                                                             folder: folder, inputs: inputs)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            request += "\n\n" + (try requestViewRequest(requestView, path: path, originMatchesCurrent: false, encoder: encoder))
        }
        guard request.utf8.count <= maximumRequestBytes else {
            throw CodexError.failed("The follow-up is too long to send. Shorten the message or reference a local source file instead of pasting its contents.")
        }
        return (request, imagePaths)
    }

    nonisolated private static func requestViewRequest(_ view: ProjectRequestView, path: String,
                                                       originMatchesCurrent: Bool, encoder: JSONEncoder) throws -> String {
        var request = "REQUEST VIEW FILE:\n" + String(decoding: try encoder.encode(path), as: UTF8.self) + "\n"
        var shown = view.hasSelection ? "\(view.parts.count) whole parts and \(view.features.count) native features selected" : "nothing selected"
        if view.printVersion == true { shown += ", in the 3D printing version view" }
        if view.printLayout == true { shown += ", in the 3D printing layout view" }
        if view.viewport?.section != nil { shown += ", with a section view" }
        if let demonstration = view.demonstration {
            let which = demonstration.demonstrationID.map { "demonstration \($0)" } ?? "the default demonstration"
            shown += ", while step \(demonstration.step) of \(which) saved with response \(demonstration.responseMessageID.uuidString) was shown (step \(demonstration.step + 1) as the user counts)"
        }
        request += "Captured when the user made this request: request view \(view.id.uuidString) of version \(view.revisionID.uuidString), \(shown).\n"
        if view.hasSelection {
            request += originMatchesCurrent ? "Its selection was made on the current design.\n"
                : "Its selection was not made on the current design: it comes from another or unavailable revision, or supplements a design in progress.\n"
        }
        return request + "\n"
    }

    func cancel() {
        delivery = Delivery()
        completedDesign = nil
        takeEarlierResponses = nil
        networkAccess?.end()
        activeBridge?.stop()
        activeBridge = nil
        activeJob?.cancel()
        activeJob = nil
        activeWorkspace = nil
    }

    nonisolated static func findExecutable() -> String? {
        CodexExecutable.find()
    }

    /// Keep discovery independent of this Mac's installed applications so its
    /// priorities can be checked with local fixtures.
    nonisolated static func findExecutable(applicationBundles: [URL], searchDirectories: [URL],
                                          extensionDirectories: [URL]) -> String? {
        CodexExecutable.find(applicationBundles: applicationBundles, searchDirectories: searchDirectories,
                             extensionDirectories: extensionDirectories)
    }

    nonisolated static func resolveExecutable(_ requested: String) -> URL? {
        CodexExecutable.resolve(requested)
    }
}

private struct CodexProjectResponse: Decodable {
    /// A ready response's design: the build it delivers and how to describe it.
    struct Delivery: Decodable {
        let artifactID: String
        let title: String
        let summary: String
        let reorganizePartIDs: [String]?
    }

    let status: String
    let message: String
    let model: Delivery?

    private enum CodingKeys: String, CodingKey { case status, message, model }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        status = try values.decode(String.self, forKey: .status)
        message = try values.decode(String.self, forKey: .message)
        model = try values.decode(Delivery?.self, forKey: .model)
    }
}
