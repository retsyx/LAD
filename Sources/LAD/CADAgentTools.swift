import AppKit
import CryptoKit
import CoreFoundation
import Darwin
import Foundation

/// LAD-owned operations available to the agent for one writable task workspace.
/// Builds remain speculative until the final program is committed by AppState.
@MainActor
final class CADAgentTools {
    private struct Artifact {
        var id: String
        var model: ModelSpec
        var preview: PreviewMesh?
        var programURL: URL
        var metadataURL: URL
        /// The saved version it was built from, as it was then.
        var version: ProjectVersionContext.Version? = nil
        var parts: [PartNode] = []
        var partLayout: PartLayout? = nil
        var partColors: [String: PartColor] = [:]
        var colorChanges: [CADPartColorChange] = []
        /// Assigned materials by stable physical part ID; absent parts are unassigned.
        var partMaterials: [String: PartMaterial] = [:]
        var materialChanges: [CADPartMaterialChange] = []
        /// Built with `lad.print` true: the program's 3D printing version.
        var print = false
        /// Whether the model's title and summary say what the design is. Those
        /// LAD gives a build itself never reach the design.
        var hasTitle = false
        var hasSummary = false
        /// Printing orientations found for this artifact's own native geometry.
        var printOrientations: [Int: PrintOrientation] = [:]
        /// The demonstrations staged with lad_demonstrate, in the order first staged.
        var demonstrations: [StagedDemonstration] = []
    }
    /// A resolved demonstration with each step's solved pose, nil where the
    /// pose is not scripted.
    private struct StagedDemonstration {
        var demonstration: ProjectDemonstration
        var poses: [AssemblyPose?]
        var encodedBytes: Int
    }
    private let workspace: CADAgentWorkspace
    private let python: String
    private let threads: Int
    private let engine: EngineService
    private let permissionController: AgentPermissionController
    private let permissionDesign: AgentPermissionDesign
    private let current: ModelSpec?
    private let versions: ProjectVersionContext
    private weak var viewport: CADSceneView?
    /// What the user saw and selected with each request, by request view ID.
    private var requestViews: [UUID: ProjectRequestView]
    private var latestRequestViewID: UUID?
    /// Captures the bound window's view now, for an external task's lad_screenshot.
    private let liveView: (@MainActor () -> SeenView?)?
    /// The versions shown in views made after the task began, by view ID.
    private var seenVersions: [UUID: ProjectVersionContext.Version] = [:]
    private weak var permissionWindow: NSWindow?
    private var permissionWindowWasBound: Bool
    private let hasPermissionViewport: Bool
    private var hasExplicitPermissionWindow: Bool
    private let hiddenSolids: Set<Int>
    private let partLayout: PartLayout?
    private let initialPartColors: [String: PartColor]
    private let initialPartMaterials: [String: PartMaterial]
    /// Materials the design defined before this task.
    private let projectMaterials: [PartMaterial]
    private let materialLibrary: [PartMaterial]
    /// Materials defined for the design during this task; committed only on success.
    private var definedMaterials: [PartMaterial] = []
    /// The images lad_attach_image attached to the response, in the order
    /// first attached, each known by its title.
    private var attachedImages: [(title: String, image: SourceAttachment)] = []
    static let maximumImageTitleLength = 120
    /// The live library of the task's design; its edits apply at once.
    private let library: ProjectLibraryConnection?
    /// The library documents lad_library_add added or replaced, in the order
    /// first added.
    private var addedLibraryDocuments: [UUID] = []
    /// Candidate previews kept per task besides the current design's.
    static let retainedCandidatePreviews = 4
    private var artifacts: [String: Artifact] = [:]
    /// Creation order decides which matching construction is newest.
    private var artifactOrder: [String] = []
    /// Build recency decides which candidates keep their previews.
    private var previewOrder: [String] = []
    private var inputs: [String: CADInputAsset] = [:]
    private var versionInputSizes: [String: Int] = [:]
    /// What stops each running `fileWork`.
    private var fileWorkStops: [UUID: () -> Void] = [:]
    private var runtime: CADRuntime?
    private var permissionRequest: (id: UUID, task: Task<AgentPermissionDecision, Error>)?
    /// A built-in design task starts without network access in its sandbox; an
    /// allowed decision enables it for the rest of its request. External clients
    /// own their own network and leave this unset.
    var networkAccess: AgentNetworkAccess?
    /// Reports whether this task is waiting for a permission decision. A
    /// built-in design task lets the Mac sleep meanwhile; external clients
    /// leave this unset.
    var onPermissionPending: (@MainActor (_ pending: Bool) -> Void)?
    /// Draws a demonstration's contact sheet, away from the main actor.
    var composeSheet: @Sendable (_ frames: [(png: Data, label: String)], _ tileWidth: Int, _ tileHeight: Int) throws -> Data
        = { try CADAgentContactSheet.compose($0, tileWidth: $1, tileHeight: $2) }
    private var cancelled = false
    /// Background verification failures not yet reported to the agent.
    private var verificationFailures: [[String: Any]] = []
    private lazy var meshSession = CADMeshSession(workspace: workspace)
    private var reconstructionPrograms = Set<String>()
    private var reconstructionArtifacts = Set<String>()

    init(directory: URL, python: String, threads: Int, current: ModelSpec?, currentPreview: PreviewMesh?,
         engine: EngineService, viewport: CADSceneView? = nil, requestViews: [ProjectRequestView] = [],
         liveView: (@MainActor () -> SeenView?)? = nil,
         hiddenSolids: Set<Int> = [], solidColors: [Int: PartColor] = [:],
         referenceAssets: [CADInputAsset] = [], versions: ProjectVersionContext = .empty,
         partLayout: PartLayout? = nil, partColors: [String: PartColor] = [:],
         materials: CADPartMaterialContext = CADPartMaterialContext(),
         permissionController: AgentPermissionController? = nil, permissionDesign: AgentPermissionDesign? = nil, permissionWindow: NSWindow? = nil,
         library: ProjectLibraryConnection? = nil, attachedImages: [SourceAttachment] = [],
         stagedColors: [CADPartColorChange] = [], stagedMaterials: CADPartMaterialPatch = CADPartMaterialPatch()) throws {
        workspace = try CADAgentWorkspace(directory: directory)
        self.library = library
        // A repair continues the response, with the images it attached so far
        // and the colors and materials staged on the design it repairs.
        self.attachedImages = attachedImages.map { (Self.imageTitle(of: $0), $0) }
        definedMaterials = stagedMaterials.definitions
        self.python = python
        self.threads = threads
        self.current = current
        self.versions = versions
        self.engine = engine
        self.permissionController = permissionController ?? .shared
        self.permissionDesign = permissionDesign ?? AgentPermissionDesign()
        self.viewport = viewport
        self.requestViews = Dictionary(requestViews.map { ($0.id, $0) }) { _, latest in latest }
        latestRequestViewID = requestViews.last?.id
        self.liveView = liveView
        self.permissionWindow = permissionWindow ?? viewport?.window
        permissionWindowWasBound = self.permissionWindow != nil
        hasPermissionViewport = viewport != nil
        hasExplicitPermissionWindow = permissionWindow != nil
        self.hiddenSolids = hiddenSolids
        self.partLayout = partLayout
        let currentParts = partLayout?.nodes ?? Self.parts(in: currentPreview)
        if !currentParts.isEmpty {
            let count = currentPreview?.solids ?? (currentParts.flatMap(\.flattened).flatMap(\.solidIndices).max().map { $0 + 1 } ?? 0)
            try ProjectStore.validatePartHierarchy(currentParts, solidCount: count)
        }
        let physicalIDs = Self.physicalIDs(in: currentParts)
        guard partColors.count <= 4096, partColors.allSatisfy({ physicalIDs.contains($0.key) && $0.value.isValid }),
              solidColors.allSatisfy({ $0.key >= 0 && $0.key < (currentPreview?.solids ?? Int.max) && $0.value.isValid }) else {
            throw LADError.message("The current design has invalid part colors.")
        }
        var currentColors = Self.completePartColors(in: currentParts, colors: partColors)
        for node in currentParts.flatMap(\.flattened) where partColors[node.id] == nil && !node.solidIndices.isEmpty {
            let legacy = node.solidIndices.compactMap { solidColors[$0] }
            if legacy.count == node.solidIndices.count, let color = legacy.first, legacy.allSatisfy({ $0 == color }) {
                currentColors[node.id] = color
            }
        }
        self.initialPartColors = currentColors
        try PartMaterialState.validateDesignMaterials(materials.design)
        guard materials.library.count <= PartMaterialLibrary.maximumCustomCount + PartMaterial.standard.count,
              materials.library.allSatisfy(\.isValid),
              materials.assignments.count <= PartMaterialState.maximumAssignments,
              materials.assignments.allSatisfy({ physicalIDs.contains($0.key) && $0.value.isValid }) else {
            throw LADError.message("The current design has invalid part materials.")
        }
        initialPartMaterials = materials.assignments
        projectMaterials = materials.design
        materialLibrary = materials.library.sorted(by: PartMaterial.alphabetical)
        runtime = currentPreview?.runtime
        for asset in current?.inputAssets ?? [] {
            guard inputs[asset.id] == nil else { throw LADError.message("Imported geometry has duplicate asset identities.") }
            inputs[asset.id] = asset
        }
        // A queued selection may refer to an earlier revision's original
        // external inputs. Keep these available for exact origin replay without
        // changing the current design or substituting its imported_model.
        try registerReferenceAssets(referenceAssets)
        if let current {
            // CodexFileContext owns creation of context/. Native candidate
            // references live under artifacts/ for both MCP transports.
            let programURL = try workspace.write(Data(current.script.utf8), path: "artifacts/current/program.py")
            artifacts["current"] = Artifact(id: "current", model: current, preview: currentPreview,
                programURL: programURL,
                metadataURL: workspace.root.appendingPathComponent("artifacts/current/metadata.json"),
                parts: currentParts, partLayout: partLayout, partColors: Self.applying(stagedColors, to: currentColors),
                colorChanges: stagedColors, partMaterials: Self.applying(stagedMaterials.changes, to: initialPartMaterials),
                materialChanges: stagedMaterials.changes, hasTitle: true, hasSummary: true)
            if currentPreview != nil, let artifact = artifacts["current"] {
                _ = try workspace.write(JSONSerialization.data(withJSONObject: summary(artifact, complete: true), options: [.sortedKeys]),
                                        path: "artifacts/current/metadata.json")
            }
        }
    }

    func registerReferenceAssets(_ assets: [CADInputAsset]) throws {
        guard assets.count <= 256 else { throw LADError.message("The selection has too many reference inputs.") }
        var merged = inputs
        for asset in assets {
            if let existing = merged[asset.id] {
                guard existing.format == asset.format, existing.data == asset.data else {
                    throw LADError.message("Selection reference inputs have conflicting geometry identities.")
                }
            } else { merged[asset.id] = asset }
        }
        guard merged.count <= 8_192 else { throw LADError.message("The selection has too many reference inputs.") }
        var bytes = 0
        for asset in merged.values {
            guard asset.data.count <= ProjectStore.maximumFileBytes - bytes else {
                throw LADError.message("The selection's reference inputs exceed the design's 1,024 MB storage limit.")
            }
            bytes += asset.data.count
        }
        inputs = merged
    }

    func resolveAssets(ids: [String]) throws -> [CADInputAsset] {
        try resolveAssets(ids: ids, available: inputs)
    }

    private func resolveAssets(ids: [String], available: [String: CADInputAsset]) throws -> [CADInputAsset] {
        guard ids.count <= 256, Set(ids).count == ids.count else {
            throw LADError.message("Choose at most 256 distinct imported geometry inputs.")
        }
        let assets = try ids.map { id in
            guard let asset = available[id] else { throw LADError.message("Imported geometry input ‘\(id)’ is unavailable in this build's input context.") }
            return asset
        }
        var total = 0
        for asset in assets {
            guard asset.data.count <= ProjectStore.maximumFileBytes - total else {
                throw LADError.message("Imported geometry inputs exceed the design's 1,024 MB storage limit.")
            }
            total += asset.data.count
        }
        return assets
    }

    /// A matching candidate built during this task. Its exact checks and STEP
    /// verification may still be running; accept it through `EngineService.verified`.
    func validatedPreview(for model: ModelSpec) -> PreviewMesh? {
        validatedPreview(for: model, print: false)
    }

    /// A matching 3D printing version built during this task, if any.
    func validatedPrintPreview(for model: ModelSpec) -> PreviewMesh? {
        validatedPreview(for: model, print: true)
    }

    private func validatedPreview(for model: ModelSpec, print: Bool) -> PreviewMesh? {
        for id in Array(artifactOrder.reversed()) + ["current"] {
            guard let artifact = artifacts[id], artifact.print == print, constructionMatches(artifact.model, model),
                  let preview = artifact.preview,
                  preview.brepPath.map({ FileManager.default.fileExists(atPath: $0) }) == true else { continue }
            return preview
        }
        return nil
    }

    /// A program that reads `lad.print` must also build a 3D printing version
    /// with the design's parts. Reuses this task's matching printing build.
    func validatedPrintVersion(for model: ModelSpec, design: PreviewMesh) async throws -> PreviewMesh? {
        guard design.printVersion == true else { return nil }
        let printing: PreviewMesh
        if let cached = validatedPrintPreview(for: model) { printing = try await engine.verified(cached, python: python, threads: threads) }
        else { printing = try await engine.buildPreview(model, print: true, python: python, threads: threads, checking: true) }
        try checkCancellation()
        try PrintLayout.validateParts(of: printing, matching: design)
        return printing
    }

    /// Rebuilds a committable candidate whose display cache was evicted, then
    /// applies the same checks as `validatedCandidate`. A title and summary
    /// given here replace those of the build.
    func committableCandidate(artifactID: String, title: String? = nil, summary: String? = nil) async throws -> ProjectAgentCandidate {
        try checkCancellation()
        var description: (title: String, summary: String)?
        if let artifact = artifacts[artifactID], artifact.version == nil, !artifact.print {
            description = try self.description(of: artifact, title: title, summary: summary)
            if artifact.preview?.brepPath.map({ FileManager.default.fileExists(atPath: $0) }) != true {
                _ = try await build(artifact.model, id: artifactID)
            }
        }
        let candidate = try validatedCandidate(artifactID: artifactID) { model in
            if let description { (model.title, model.summary) = description }
        }
        do {
            let preview = try await engine.verified(candidate.preview, python: python, threads: threads)
            try checkCancellation()
            let printPreview = try await validatedPrintVersion(for: candidate.model, design: preview)
            return ProjectAgentCandidate(model: candidate.model, preview: preview, printPreview: printPreview,
                                         colorChanges: candidate.colorChanges, materials: candidate.materials)
        }
        catch let failure as EngineBuildFailure { throw LADError.message(EngineFailureDiagnostic.repairText(for: failure)) }
    }

    /// What the user reads about a build that is committed. An internal agent's
    /// response always says it; an external agent has to where nothing else does.
    private func description(of artifact: Artifact, title: String?, summary: String?) throws -> (title: String, summary: String) {
        let given = ["title": title, "summary": summary].compactMapValues { $0 }
        let title = title ?? (artifact.hasTitle ? artifact.model.title : current?.title)
        let summary = summary ?? (artifact.hasSummary ? artifact.model.summary : nil)
        guard let title, let summary else {
            let missing = [title == nil ? "title" : nil, summary == nil ? "summary" : nil].compactMap { $0 }
            throw LADError.message("The user reads the design's title and summary, and this build has no \(missing.joined(separator: " or ")). Repeat the commit with \(missing.joined(separator: " and ")).")
        }
        return (try boundedText("title", given, fallback: title, maximum: 160), try boundedText("summary", given, fallback: summary, maximum: 6_000))
    }

    /// External agents commit a named candidate, never arbitrary source paired
    /// with another candidate's geometry. This boundary applies the same final
    /// replay and reconstruction checks as an internal agent's response.
    private func validatedCandidate(artifactID: String, describing describe: (inout ModelSpec) -> Void) throws
        -> (model: ModelSpec, preview: PreviewMesh, colorChanges: [CADPartColorChange], materials: CADPartMaterialPatch) {
        let candidate = try candidate(artifactID: artifactID, describing: describe)
        guard let preview = candidate.preview else {
            throw LADError.message("Build and validate this CAD candidate before committing it.")
        }
        return (candidate.model, preview, candidate.colorChanges, candidate.materials)
    }

    /// The design an internal agent's response delivers: the named build's
    /// exact program and inputs, with the response's title, summary and part
    /// reorganization. The preview is nil when the build's display cache was
    /// evicted; the caller then builds the same program again.
    func deliveredCandidate(artifactID: String, title: String, summary: String, reorganizePartIDs: [String]?) throws
        -> (model: ModelSpec, preview: PreviewMesh?, colorChanges: [CADPartColorChange], materials: CADPartMaterialPatch) {
        try candidate(artifactID: artifactID) { model in
            model.title = title
            model.summary = summary
            model.reorganizePartIDs = reorganizePartIDs
        }
    }

    private func candidate(artifactID: String, describing describe: (inout ModelSpec) -> Void = { _ in }) throws
        -> (model: ModelSpec, preview: PreviewMesh?, colorChanges: [CADPartColorChange], materials: CADPartMaterialPatch) {
        try checkCancellation()
        guard let artifact = artifacts[artifactID] else {
            throw AgentDeliveryRefusal(instructions: "This task has no build ‘\(artifactID)’. Build and validate the CAD candidate before committing it.",
                                       message: "The agent returned a design that it did not build.")
        }
        guard artifact.version == nil else {
            throw AgentDeliveryRefusal(instructions: "Historical builds use read-only saved input bindings. Register any required original reference files and build the final complete CAD program without versionID before committing it.",
                                       message: "The agent returned a saved version instead of a new design.")
        }
        guard !artifact.print else {
            throw AgentDeliveryRefusal(instructions: "Commit the program's ordinary build, not its 3D printing version. LAD derives the printing version from the same program.",
                                       message: "The agent returned the 3D printing version instead of the design.")
        }
        var model = artifact.model
        describe(&model)
        // Validate the description first: the disclosure below replaces a
        // summary too long to share space with it.
        try ProjectStore.validateModel(model)
        model = resolvingReconstructionInputs(in: model)
        model = try resolvingFinalDelivery(in: model)
        try ProjectStore.validateModel(model)
        guard constructionMatches(artifact.model, model) else {
            // A reconstruction replays without the inputs lad_build gave it.
            throw AgentDeliveryRefusal(instructions: reconstructionPrograms.contains(artifact.model.script)
                ? "Deliver this reconstruction by the artifactID its lad_mesh tool returned, not a lad_build of its program."
                : "The final CAD program no longer matches its validated geometry. Build it again before committing.",
                message: "The agent returned a design that does not match the geometry that was checked.")
        }
        let preview = artifact.preview.flatMap { preview in
            preview.brepPath.map { FileManager.default.fileExists(atPath: $0) } == true ? preview : nil
        }
        // Construction matching permits geometry reuse, but speculative color
        // patches belong to one exact artifact. A later matching candidate must
        // never replace the colors reviewed on the explicitly committed one.
        return (model, preview, artifact.colorChanges,
                CADPartMaterialPatch(changes: artifact.materialChanges, definitions: definedMaterials))
    }

    func finalDeliveryDisclosure(for model: ModelSpec) throws -> String? {
        try checkCancellation()
        return try meshSession.validateFinalDelivery(program: model.script)
    }

    func resolvingFinalDelivery(in model: ModelSpec) throws -> ModelSpec {
        guard let disclosure = try finalDeliveryDisclosure(for: model) else { return model }
        var result = model
        let combined = disclosure + "\n\n" + model.summary
        result.summary = combined.count <= 6_000 ? combined : disclosure
        return result
    }

    /// These exact reviewed programs are self-contained. An inherited external
    /// input from the prior design must not change their replay identity.
    func resolvingReconstructionInputs(in model: ModelSpec) -> ModelSpec {
        guard model.units == "mm", reconstructionPrograms.contains(model.script) else { return model }
        var result = model
        result.sourceSTEP = nil; result.sourceName = nil; result.inputAssets = nil
        return result
    }

    /// Only the delivered artifact's speculative color patch crosses the
    /// successful task boundary: current's for an answer. Other candidates
    /// remain isolated.
    func partColorChanges(on artifactID: String = "current") -> [CADPartColorChange] {
        guard !cancelled else { return [] }
        return artifacts[artifactID]?.colorChanges ?? []
    }

    /// Material assignments follow the same artifact isolation as colors.
    /// Materials defined for the design accompany any successful response.
    func partMaterialPatch(on artifactID: String = "current") -> CADPartMaterialPatch {
        guard !cancelled else { return CADPartMaterialPatch() }
        return CADPartMaterialPatch(changes: artifacts[artifactID]?.materialChanges ?? [], definitions: definedMaterials)
    }

    /// The demonstrations a successful response saves, in the order first
    /// staged on the artifact it delivers: current for an answer. Their version
    /// is set at commit.
    func demonstrations(on artifactID: String = "current") -> [ProjectDemonstration] {
        guard !cancelled, let artifact = artifacts[artifactID], !artifact.print else { return [] }
        return artifact.demonstrations.map(\.demonstration)
    }

    /// What a design the agent completed earlier in this task saves, once an
    /// answer to information added after it also succeeds: all that is staged
    /// on it, and what the agent staged on the current design since then. The
    /// answer speaks of that design, which LAD saves instead of the current one.
    func stagedWork(onCompleted artifactID: String, since colors: [CADPartColorChange], _ materials: [CADPartMaterialChange])
        -> (colors: [CADPartColorChange], materials: CADPartMaterialPatch) {
        let parts = Self.physicalIDs(in: artifacts[artifactID]?.parts ?? [])
        let laterColors = partColorChanges().filter { parts.contains($0.partID) && !colors.contains($0) }
        let laterMaterials = partMaterialPatch().changes.filter { parts.contains($0.partID) && !materials.contains($0) }
        var patch = partMaterialPatch(on: artifactID)
        patch.changes = patch.changes.filter { change in !laterMaterials.contains { $0.partID == change.partID } } + laterMaterials
        return (partColorChanges(on: artifactID).filter { change in !laterColors.contains { $0.partID == change.partID } } + laterColors, patch)
    }

    /// The images a successful response saves, in the order first attached.
    func responseImages() -> [SourceAttachment] {
        cancelled ? [] : attachedImages.map(\.image)
    }

    /// The documents this task added to the library that are still there,
    /// for a successful response to show.
    func responseLibraryDocuments() -> [UUID] {
        guard !cancelled, let current = try? library?.library() else { return [] }
        return addedLibraryDocuments.filter { current.item($0)?.isFolder == false }
    }

    func cancel() {
        cancelled = true
        fileWorkStops.values.forEach { $0() }
        cancelPermissionRequest()
        engine.cancel()
    }

    /// Nothing waits for the user's answer any more.
    func cancelPermissionRequest() { permissionRequest?.task.cancel() }

    func bindPermissionWindow(_ window: NSWindow) throws {
        try checkCancellation()
        guard !hasExplicitPermissionWindow || permissionWindow === window else {
            throw LADError.message("This task's permission request belongs to a different design window.")
        }
        if let owningViewportWindow = viewport?.window, owningViewportWindow !== window {
            throw LADError.message("Use this task's owning design window for permission requests.")
        }
        permissionWindow = window
        permissionWindowWasBound = true
        hasExplicitPermissionWindow = true
    }

    func handle(name: String, arguments: [String: Any]) async throws -> CADAgentToolResult {
        let result: CADAgentToolResult
        do { result = try await perform(name: name, arguments: arguments) }
        catch let failure as EngineBuildFailure { throw failure.forAgent }
        guard !verificationFailures.isEmpty else { return result }
        // A candidate that failed its background verification is reported with
        // the next result, so the agent can repair it before building on it.
        var metadata = result.metadata
        metadata["verificationFailures"] = verificationFailures
        verificationFailures = []
        return try CADAgentToolResult(metadata: metadata, image: result.image, isError: result.isError)
    }

    private func perform(name: String, arguments: [String: Any]) async throws -> CADAgentToolResult {
        try checkCancellation()
        guard let tool = try AgentToolCatalog.native()[name] else { throw LADError.message("Unknown LAD tool ‘\(name)’.") }
        switch name {
        case "lad_runtime":
            try allowed(arguments, [])
            // The agent calls this before constructing geometry; load the CAD
            // runtime for its first build meanwhile.
            engine.prepareBuildWorker(python: python)
            if runtime == nil { runtime = try await engine.runtimeInfo(python: python, threads: threads) }
            let meshHelp = try workspace.write(Data(contentsOf: ResourcePaths.root.appendingPathComponent("Engine/mesh-api.md")), path: "context/mesh-api.md")
            return try result(["pythonExecutable": python, "runtime": try json(runtime!), "threads": threads,
                               "workspace": workspace.root.path,
                               "meshAPIHelpPath": meshHelp.path,
                               "programInterface": "Full installed CadQuery and OCP Python APIs; assign result. cq, math, np and imported_assets are preloaded. imported_model is available when the current design has an original STEP input.",
                               "capabilities": ["sketches", "lofts", "sweeps", "splines", "surfaces", "shells", "offsets", "booleans", "assemblies", "direct OCP", "exact measurements", "PNG rendering", "STEP export"],
                               "externalTools": "External tools are user-managed. Before each new optional download or dependency installation, call lad_request_permission with the proposed operation and reason, even after a previous always-allow/always-deny result; the user can change this design's choice at any time. Proceed only when the current result has allowed true. That tool returns a decision only; you execute any approved operation in an isolated environment inside this task workspace, using LAD's Python as the base for a helper environment if needed. Never change LAD's shared runtime, global settings, original sources or files outside the task workspace. Final authored geometry must replay using only LAD's bundled CAD dependencies and registered reference inputs. lad_import is only for pre-existing external/reference inputs and faithful format conversions of user-provided inputs; never export/import or reimport geometry generated as part of this design by LAD or external tools.",
                               "apiHelp": "The selected runtime is ready to use. Inspect Python help(cq.Workplane.loft), help(cq.Solid), or installed OCP classes with workspace commands; no CAD environment bootstrap is needed.",
                               "inputAssets": inputs.values.sorted { $0.id < $1.id }.map { ["assetID": $0.id, "name": $0.name, "format": $0.format] }])
        case "lad_request_permission":
            try allowed(arguments, ["operation", "reason"])
            let operation = try AgentToolText.line(required("operation", arguments), named: "operation", maximum: 200)
            let reason = try AgentToolText.lines(required("reason", arguments), named: "reason", maximum: 2_000)
            guard permissionRequest == nil else { throw LADError.message("A permission request is already pending for this task.") }
            let controller = permissionController
            let owner: NSWindow?
            if hasExplicitPermissionWindow {
                guard let window = permissionWindow else { throw CancellationError() }
                owner = window
            } else if hasPermissionViewport {
                if !permissionWindowWasBound, let window = viewport?.window {
                    permissionWindow = window
                    permissionWindowWasBound = true
                }
                guard let window = permissionWindow, viewport?.window === window else { throw CancellationError() }
                owner = window
            } else { owner = nil }
            let id = UUID()
            let access = networkAccess?.access(for: operation, by: controller)
            let consequence = access != nil ? "Allowing also enables network access for the rest of this design task." : nil
            let design = permissionDesign
            let request = Task {
                try await controller.request(operation: operation, reason: reason, consequence: consequence, design: design,
                                             access: access, window: owner)
            }
            permissionRequest = (id, request)
            let pendingChanged = onPermissionPending
            pendingChanged?(true)
            defer {
                if permissionRequest?.id == id { permissionRequest = nil }
                pendingChanged?(false)
            }
            let decision = try await withTaskCancellationHandler {
                try await request.value
            } onCancel: {
                request.cancel()
            }
            try checkCancellation()
            var values: [String: Any] = ["allowed": decision.allowed, "source": decision.source.rawValue,
                               "rememberedPolicy": decision.rememberedPolicy.map { $0.rawValue as Any } ?? NSNull(),
                               "scope": "task_workspace", "workspace": workspace.root.path,
                               "executionPerformed": false,
                               "nextStep": decision.allowed
                                   ? "Permission granted for this proposed operation inside this task workspace. Execute it yourself; LAD has not run anything. Use an isolated local environment for optional installs, keep final CAD replay dependent only on LAD's bundled dependencies, and query permission again for each new operation."
                                   : "Permission denied. Do not perform the proposed operation or rephrase/retry it without new user direction. Continue with existing or bundled capabilities, or explain the limitation."]
            if decision.allowed, access != nil { values["networkAccess"] = "enabled for the rest of this task" }
            return try result(values)
        case "lad_versions":
            try allowed(arguments, ["offset", "limit"])
            let offset = try integer("offset", arguments, fallback: 0, range: 0...1_000_000)
            let limit = try integer("limit", arguments, fallback: 50, range: 1...100)
            let page = Array(versions.versions.dropFirst(offset).prefix(limit))
            return try result(["offset": offset, "total": versions.versions.count,
                               "items": page.map(CADAgentVersionFiles.metadata),
                               "hasMore": offset + page.count < versions.versions.count])
        case "lad_version":
            try allowed(arguments, ["reference"])
            let reference = try string("reference", arguments, required: true)!.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !reference.isEmpty else { throw LADError.message("Choose a saved version by its versionID, vN label or exact custom name.") }
            let matches = versions.matches(reference: reference)
            guard !matches.isEmpty else { throw LADError.message("The saved version ‘\(reference)’ is unavailable. Use lad_versions to list this task's saved versions.") }
            guard matches.count == 1 else {
                return try result(["status": "ambiguous", "reference": reference,
                                   "candidates": matches.map(CADAgentVersionFiles.metadata),
                                   "nextStep": "Choose a candidate's stable versionID; no version was opened or rebuilt."])
            }
            return try await stageVersion(matches[0])
        case _ where tool.host.reconstruction:
            var meshColors: [Int: PartColor] = [:], meshNames: STEPItem?
            if tool.host.exportPath != nil, let contextID = arguments["contextID"] as? String,
               let revisionID = arguments["revisionID"] as? String,
               let program = try meshSession.program(contextID: contextID, revisionID: revisionID),
               let artifact = artifactOrder.reversed().compactMap({ artifacts[$0] }).first(where: { $0.model.script == program }) {
                meshColors = renderColors(for: artifact)
                meshNames = stepNames(for: artifact)
            }
            let output = try await meshSession.handle(name: name, arguments: arguments, engine: engine, python: python, threads: threads, solidColors: meshColors, names: meshNames)
            try checkCancellation()
            var values = output.values
            if let program = output.program {
                // The artifact outlasts the revision's preview.
                var artifact = artifactOrder.reversed().compactMap { artifacts[$0] }.first { $0.model.script == program && reconstructionArtifacts.contains($0.id) }
                if artifact == nil, let preview = output.preview {
                    let model = ModelSpec(title: "Mesh reconstruction", summary: "A reconstruction of a mesh.", units: "mm", script: program)
                    let built = try await build(model, preparedPreview: preview)
                    reconstructionPrograms.insert(program)
                    reconstructionArtifacts.insert(built.id)
                    artifact = built
                }
                if let artifact {
                    values["artifactID"] = artifact.id
                    values["programPath"] = artifact.programURL.path
                }
            }
            return try CADAgentToolResult(metadata: values, isError: values["status"] as? String == "error")
        case "lad_build":
            try allowed(arguments, ["programPath", "title", "summary", "assetIDs", "versionID", "print"])
            let printing = try bool("print", arguments) ?? false
            let version = try string("versionID", arguments).map { try versions.version(id: $0) }
            let origin = version?.model ?? current
            let path = try string("programPath", arguments, required: true)!
            let bytes = try workspace.read(path, maximumBytes: 200_000)
            guard let script = String(data: bytes, encoding: .utf8), !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw LADError.message("The CAD program must be nonempty UTF-8 Python text.")
            }
            let ids = try strings("assetIDs", arguments) ?? (origin?.inputAssets ?? []).map(\.id)
            let selected: [CADInputAsset]
            if let version {
                let assets = version.model.inputAssets ?? []
                selected = try resolveAssets(ids: ids, available: Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) }))
            } else { selected = try resolveAssets(ids: ids) }
            let model = ModelSpec(title: try boundedText("title", arguments, fallback: origin?.title ?? "Untitled design", maximum: 160),
                                  summary: try boundedText("summary", arguments, fallback: origin?.summary ?? "A new design.", maximum: 6_000),
                                  units: "mm", script: script, sourceSTEP: origin?.sourceSTEP,
                                  sourceName: origin?.sourceName, inputAssets: selected.isEmpty ? nil : selected)
            let artifact = try await build(model, version: version, print: printing,
                                           hasTitle: origin != nil || arguments["title"] != nil, hasSummary: origin != nil || arguments["summary"] != nil)
            return try result(verificationStatus(summary(artifact), artifact))
        case "lad_import":
            try allowed(arguments, ["path", "name", "producerPaths"])
            let path = try string("path", arguments, required: true)!
            let producerPaths = try (strings("producerPaths", arguments) ?? []).map { try workspace.url($0).path }
            let url = try workspace.url(path)
            let format = url.pathExtension.lowercased() == "stp" ? "step" : url.pathExtension.lowercased()
            guard CADInputAsset.supportedFormats.contains(format) else {
                throw LADError.message("Import STEP, BREP, STL or OBJ geometry from the task workspace.")
            }
            let name = try inputName(arguments) ?? CADInputAsset.name(ofFile: url)
            let workspace = self.workspace
            let (data, hash) = try await fileWork {
                let data = try workspace.read(path, maximumBytes: ProjectStore.maximumSTEPBytes)
                try Task.checkCancellation()
                return (data, SHA256.hexDigest(data))
            }
            let id = "asset-" + hash
            let asset = CADInputAsset(id: id, name: name, format: format, data: data)
            let model = ModelSpec(title: "Imported geometry", summary: "Validated \(format.uppercased()) input geometry.", units: "mm",
                                  script: "result = imported_assets[\(String(data: try JSONEncoder().encode(id), encoding: .utf8)!)]\n",
                                  inputAssets: [asset])
            // The version the task commits will bring the input into the design.
            let isNew = inputs[id] == nil
            if isNew { try library?.reserveFiles([hash: data.count], []) }
            let artifact: Artifact
            // The only validation an input receives: designs' saved inputs are trusted.
            do { artifact = try await build(model, validateInputs: true) }
            catch {
                if isNew { try? library?.reserveFiles([:], [hash]) }
                throw error
            }
            inputs[id] = asset
            var info = verificationStatus(summary(artifact), artifact)
            info["assetID"] = id
            info["name"] = asset.name
            info["format"] = format
            info["byteCount"] = data.count
            info["fidelity"] = ["stl", "obj"].contains(format)
                ? "Closed mesh converted to faceted BREP solids. Facets are retained; this is not a smooth-surface reconstruction. STEP export preserves the faceted solid."
                : "Native exact boundary representation retained."
            info["programBinding"] = "imported_assets[assetID]"
            info["producerPaths"] = producerPaths
            info["provenance"] = producerPaths.isEmpty
                ? "No producer files were specified. Optional producerPaths can retain source-conversion code and dependency descriptions for a pre-existing reference input in the task audit."
                : "Producer file references supplied for the saved task audit."
            return try result(info)
        case "lad_get_part_colors":
            try allowed(arguments, ["artifactID", "offset", "limit"])
            let artifact = try colorArtifact(arguments)
            let offset = try integer("offset", arguments, fallback: 0, range: 0...1_000_000)
            let limit = try integer("limit", arguments, fallback: 100, range: 1...500)
            return try result(colorPage(artifact, offset: offset, limit: limit))
        case "lad_set_part_colors":
            try allowed(arguments, ["artifactID", "changes"])
            var artifact = try colorArtifact(arguments)
            let changes = try colorChanges(arguments)
            let normalized = try PartColorState.normalized(changes: changes, in: artifact.parts)
            let updated = try PartColorState.applyingPhysical(changes: normalized, to: artifact.partColors, in: artifact.parts)
            var staged = Dictionary(uniqueKeysWithValues: artifact.colorChanges.map { ($0.partID, $0) })
            for change in normalized { staged[change.partID] = change }
            artifact.partColors = Self.completePartColors(in: artifact.parts, colors: updated)
            artifact.colorChanges = staged.values.sorted { $0.partID < $1.partID }
            artifacts[artifact.id] = artifact
            var info = try colorPage(artifact, offset: 0, limit: 100)
            info["staged"] = true
            info["changedPartCount"] = normalized.count
            info["nextStep"] = "Colors are staged for this artifact only. Use lad_render to review them when needed. A successful final response applies only the patch staged on the artifact whose artifactID it delivers, or on current when it delivers none."
            return try result(info)
        case "lad_get_part_materials":
            try allowed(arguments, ["artifactID", "offset", "limit"])
            let artifact = try materialArtifact(arguments)
            let offset = try integer("offset", arguments, fallback: 0, range: 0...1_000_000)
            let limit = try integer("limit", arguments, fallback: 100, range: 1...500)
            return try result(materialPage(artifact, offset: offset, limit: limit))
        case "lad_set_part_materials":
            try allowed(arguments, ["artifactID", "materials", "changes"])
            let definitions = try materialDefinitions(arguments)
            guard !definitions.isEmpty || arguments["changes"] != nil else {
                throw LADError.message("Provide materials to define, part material changes, or both.")
            }
            var info: [String: Any]
            if arguments["changes"] != nil {
                var artifact = try materialArtifact(arguments)
                let changes = try materialChanges(arguments, known: designMaterials(for: artifact) + definitions)
                let normalized = try PartMaterialState.normalized(changes: changes, in: artifact.parts)
                artifact.partMaterials = try PartMaterialState.applyingPhysical(changes: normalized, to: artifact.partMaterials,
                                                                               in: artifact.parts)
                var staged = Dictionary(uniqueKeysWithValues: artifact.materialChanges.map { ($0.partID, $0) })
                for change in normalized { staged[change.partID] = change }
                artifact.materialChanges = staged.values.sorted { $0.partID < $1.partID }
                artifacts[artifact.id] = artifact
                definedMaterials += definitions
                info = try materialPage(artifact, offset: 0, limit: 100)
                info["changedPartCount"] = normalized.count
            } else {
                definedMaterials += definitions
                info = materialCatalog(for: artifacts[(try string("artifactID", arguments)) ?? "current"])
            }
            info["definedMaterialCount"] = definitions.count
            info["nextStep"] = "Material definitions and assignments are staged for this task. A successful final response saves the defined materials with this design only, and applies only the assignments staged on the artifact whose artifactID it delivers, or on current when it delivers none."
            return try result(info)
        case "lad_inspect":
            try allowed(arguments, Set(["artifactID", "kind", "solidIndices", "offset", "limit"]).union(CADAgentInspectFilter.argumentNames))
            let kind = try string("kind", arguments) ?? "summary"
            guard ["summary", "parts", "vertices", "edges", "faces"].contains(kind) else {
                throw LADError.message("Inspect summary, parts, vertices, edges or faces.")
            }
            let artifact = try await artifact(arguments)
            guard let preview = artifact.preview else { throw LADError.message("The design preview is unavailable.") }
            let filter = try CADAgentInspectFilter(arguments, kind: kind, parts: artifact.parts)
            if kind == "summary" { return try result(summary(artifact)) }
            guard let topology = preview.topology else { throw LADError.message("The design has no native topology metadata.") }
            let solids = try indices(arguments, preview: preview)
            let offset = try integer("offset", arguments, fallback: 0, range: 0...1_000_000)
            let limit = try integer("limit", arguments, fallback: 100, range: 1...500)
            let placements = preview.assemblyPose?.solidTransforms ?? [:]
            // Distances from the near point, by feature ID or "solid:N" for parts.
            var distances = [String: Double]()
            func keep(_ key: String, _ match: (matches: Bool, distance: Double?)) -> Bool {
                if let distance = match.distance { distances[key] = distance }
                return match.matches
            }
            func nearestFirst<T>(_ items: [T], key: (T) -> String) -> [T] {
                guard filter.near != nil else { return items }
                return items.sorted { distances[key($0)] ?? .infinity < distances[key($1)] ?? .infinity }
            }
            var pageTopology = CADTopology(vertices: [], edges: [], faces: [], parts: [])
            let total: Int
            switch kind {
            case "parts":
                let selected = nearestFirst(topology.parts.filter {
                    (solids?.contains($0.solidIndex) ?? true) && keep("solid:\($0.solidIndex)", filter.matches($0, placements: placements))
                }) { "solid:\($0.solidIndex)" }
                total = selected.count; pageTopology.parts = Array(selected.dropFirst(offset).prefix(limit))
            case "vertices":
                let selected = nearestFirst(topology.vertices.filter {
                    (solids?.contains($0.id.solidIndex) ?? true) && keep($0.id.id, filter.matches($0, placements: placements))
                }) { $0.id.id }
                total = selected.count; pageTopology.vertices = Array(selected.dropFirst(offset).prefix(limit))
            case "edges":
                let selected = nearestFirst(topology.edges.filter {
                    (solids?.contains($0.id.solidIndex) ?? true) && keep($0.id.id, filter.matches($0, placements: placements))
                }) { $0.id.id }
                total = selected.count; pageTopology.edges = Array(selected.dropFirst(offset).prefix(limit))
            default:
                let triangles: [[SIMD3<Double>]]? = filter.near == nil ? nil
                    : CADAgentInspectFilter.faceTriangles(preview, faceCount: topology.faces.count)
                var matching = [CADFace]()
                for (index, face) in topology.faces.enumerated() where solids?.contains(face.id.solidIndex) ?? true {
                    if keep(face.id.id, filter.matches(face, triangles: triangles?[index], placements: placements)) { matching.append(face) }
                }
                let selected = nearestFirst(matching) { $0.id.id }
                total = selected.count; pageTopology.faces = Array(selected.dropFirst(offset).prefix(limit))
            }
            let features = pageTopology.vertices.map(\.id) + pageTopology.edges.map(\.id) + pageTopology.faces.map(\.id)
            let partIndices = Set(pageTopology.parts.map(\.solidIndex))
            let moved = !(preview.assemblyPose?.solidTransforms.isEmpty ?? true)
            if moved, !features.isEmpty || !partIndices.isEmpty {
                let partOrder = pageTopology.parts.map(\.solidIndex)
                pageTopology = try await engine.assemblyProperties(preview, features: features, solids: partIndices,
                                                                  python: python, threads: threads)
                try checkCancellation()
                // Exact posed parts come back by solid index; keep the page's order.
                let rank = Dictionary(partOrder.enumerated().map { ($1, $0) }) { first, _ in first }
                pageTopology.parts.sort { rank[$0.solidIndex] ?? .max < rank[$1.solidIndex] ?? .max }
            }
            func distance(_ key: String) -> [String: Any] { distances[key].map { ["distance": $0] } ?? [:] }
            let items: [[String: Any]]
            switch kind {
            case "parts":
                let nodes = artifact.parts.flatMap(\.flattened)
                items = try pageTopology.parts.map { part in
                    var item = try json(part)
                    if let owner = nodes.first(where: { $0.solidIndices.contains(part.solidIndex) }) {
                        item["partID"] = owner.id; item["name"] = owner.name
                        item.merge(try colorInfo(owner, in: artifact)) { _, color in color }
                        let material = artifact.partMaterials[owner.id]
                        item["material"] = try material.map { try json($0) } ?? NSNull()
                        item["mass"] = PartMaterial.mass(volume: part.volume, density: material?.density ?? 0)
                    }
                    return item.merging(distance("solid:\(part.solidIndex)")) { $1 }
                }
            case "vertices": items = try pageTopology.vertices.map { try json($0).merging(distance($0.id.id)) { $1 } }
            case "edges": items = try pageTopology.edges.map {
                var item = try json($0)
                for key in ["polyline", "middle"] { item.removeValue(forKey: key) }
                return item.merging(distance($0.id.id)) { $1 }
            }
            default: items = try pageTopology.faces.map { try json($0).merging(distance($0.id.id)) { $1 } }
            }
            var report: [String: Any] = ["artifactID": artifact.id, "kind": kind, "offset": offset,
                                         "total": total, "items": items, "hasMore": offset + items.count < total,
                                         "coordinateSpace": moved ? "currentAssemblyPose" : "builtGeometry"]
            if filter.near != nil { report["order"] = "nearest first" }
            return try result(report)
        case "lad_measure":
            try allowed(arguments, ["artifactID", "features", "solidIndices"])
            let artifact = try await artifact(arguments)
            let preview = artifact.preview!
            var features = [CADFeatureID]()
            if let raw = arguments["features"], !(raw is NSNull) {
                // Only a list may reach JSONSerialization: it raises an
                // exception Swift cannot catch for null or a single value.
                guard let entries = raw as? [Any],
                      let decoded = try? JSONDecoder().decode([CADFeatureID].self, from: JSONSerialization.data(withJSONObject: entries)) else {
                    throw LADError.message("List the features to measure as {kind, solidIndex, localIndex} from lad_inspect.")
                }
                features = decoded
            }
            guard features.count <= 256 else { throw LADError.message("Measure at most 256 features at once.") }
            if let topology = preview.topology, let missing = features.first(where: { !topology.contains($0) }) {
                throw LADError.message("‘\(missing.id)’ is not a feature of this artifact.")
            }
            let measured = try await engine.measure(preview, features: features, solids: try indices(arguments, preview: preview, allowEmpty: true) ?? [],
                                                    python: python, threads: threads)
            let report = CADMeasurements.addingMass(to: measured, topology: preview.topology,
                densities: PartMaterialState.solidDensities(in: artifact.parts, materials: artifact.partMaterials))
            var info = try json(report)
            if let owners = report.closestFeatures { info["closestFeatures"] = featureInfo(owners, in: artifact) }
            if report.features.count < features.count {
                info["note"] = "A feature listed more than once is measured once. A distance needs two different features."
            }
            return try result(info)
        case "lad_validate":
            try allowed(arguments, ["artifactID"])
            let artifact = try await artifact(arguments)
            do { _ = try await engine.verified(artifact.preview!, python: python, threads: threads) }
            catch let failure as EngineBuildFailure {
                verificationFailures.removeAll { $0["artifactID"] as? String == artifact.id }
                throw LADError.message(EngineFailureDiagnostic.repairText(for: failure))
            }
            var info = summary(artifact)
            info["valid"] = true
            info["checks"] = ["Exact OpenCascade geometry and topology validity", "closed oriented final solids", "positive finite part volumes and surface area", "STEP roundtrip preserves closed solids and per-part geometry", "finite dimensions", "native topology ownership", "preview integrity"]
            return try result(info)
        case "lad_render", "lad_pick":
            try allowed(arguments, Set(["artifactID", "requestView", "omit", "view", "projection", "display", "width", "height",
                                        "solidIndices", "yawDegrees", "elevationDegrees", "rollDegrees", "cameraPosition",
                                        "cameraTarget", "zoom", "jointPositions", "drivingJoint", "printLayout", "asBuilt",
                                        "sectionPlane", "highlight", "demonstration"]).union(name == "lad_pick" ? ["points"] : []))
            let points = name == "lad_pick" ? try imagePoints(arguments) : []
            let view = try requestView(arguments)
            guard view == nil || arguments["artifactID"] != nil else {
                throw LADError.message("Pass artifactID with requestView: the request view supplies the view, the artifact the geometry.")
            }
            guard view == nil || arguments["demonstration"] == nil else {
                throw LADError.message("Render either a request view or a staged demonstration step, not both.")
            }
            if name == "lad_pick" {
                return try await pick(points, arguments.filter { $0.key != "points" }, through: view,
                                      omitting: try omittedAspects(arguments))
            }
            return try await render(arguments, through: view, omitting: try omittedAspects(arguments))
        case "lad_demonstrate":
            try allowed(arguments, ["artifactID", "id", "title", "steps"])
            guard let steps = arguments["steps"] as? [Any], steps.count <= ProjectDemonstration.maximumSteps else {
                throw LADError.message("Pass steps as a list of at most \(ProjectDemonstration.maximumSteps) demonstration steps; an empty list removes the staged demonstration with this id.")
            }
            let demonstrationID = try demonstrationID(arguments)
            let requestedID = try string("artifactID", arguments) ?? "current"
            if steps.isEmpty {
                guard let staged = artifacts[requestedID]?.demonstrations else {
                    throw LADError.message("The requested CAD artifact is unavailable in this task.")
                }
                let kept = staged.filter { $0.demonstration.id != demonstrationID }
                artifacts[requestedID]?.demonstrations = kept
                var info: [String: Any] = ["artifactID": requestedID, "staged": false, "removed": kept.count < staged.count,
                                           "demonstrations": Self.stagedList(kept)]
                if let demonstrationID { info["id"] = demonstrationID }
                return try result(info)
            }
            guard let title = arguments["title"] as? String else {
                throw LADError.message("A demonstration needs a one-line title of at most \(ProjectDemonstration.maximumTitleLength) characters.")
            }
            let artifact = try await artifact(arguments)
            guard !artifact.print else {
                throw LADError.message("Demonstrate the design's ordinary build; its 3D printing version is not shown in demonstrations.")
            }
            return try await stageDemonstration(id: demonstrationID, title: title, steps: steps, artifact: artifact)
        case "lad_attach_image":
            try allowed(arguments, ["path", "title"])
            return try await attachImage(title: try imageTitle(arguments), path: try string("path", arguments))
        case "lad_library":
            try allowed(arguments, ["path"])
            return try await libraryContents(at: try string("path", arguments))
        case "lad_library_add":
            try allowed(arguments, ["path", "libraryPath", "replace"])
            return try await addLibraryDocument(from: try string("path", arguments, required: true)!,
                                                to: try string("libraryPath", arguments, required: true)!,
                                                replacing: try bool("replace", arguments) ?? false)
        case "lad_library_create_folder":
            try allowed(arguments, ["libraryPath"])
            let path = try string("libraryPath", arguments, required: true)!
            return try editLibrary { library in
                let existed = try library.item(atPath: path)
                _ = try library.folder(atPath: ProjectLibrary.pathComponents(path), creatingFor: .agent)
                return ["path": path, "created": existed == nil]
            }
        case "lad_library_move":
            try allowed(arguments, ["from", "to"])
            let from = try string("from", arguments, required: true)!, to = try string("to", arguments, required: true)!
            return try editLibrary { library in
                guard let item = try library.item(atPath: from) else { throw LADError.message("The library has no item at “\(from)”.") }
                let components = try ProjectLibrary.pathComponents(to)
                let folder = try library.folder(atPath: Array(components.dropLast()), creatingFor: .agent)
                try library.move(item.id, to: folder, named: components.last!)
                return ["from": from, "path": library.path(of: item.id) ?? to]
            }
        case "lad_library_remove":
            try allowed(arguments, ["libraryPath"])
            let path = try string("libraryPath", arguments, required: true)!
            return try editLibrary { library in
                guard let item = try library.item(atPath: path) else { throw LADError.message("The library has no item at “\(path)”.") }
                let removed = library.subtree(of: item.id)
                let documents = library.items.filter { removed.contains($0.id) && !$0.isFolder }.count
                library.remove([item.id])
                return ["removed": path, "documentsRemoved": documents, "foldersRemoved": removed.count - documents]
            }
        case "lad_check_motion":
            try allowed(arguments, ["artifactID", "joint", "from", "to", "steps", "pairs", "jointPositions"])
            let jointID = try string("joint", arguments, required: true)!
            let from = try finite("from", arguments), to = try finite("to", arguments)
            let steps = try integer("steps", arguments, fallback: 73, range: 2...361)
            guard let rawPairs = arguments["pairs"] as? [Any], (1...8).contains(rawPairs.count) else {
                throw LADError.message("Check between 1 and 8 pairs of physical part IDs.")
            }
            let pairIDs = try rawPairs.map { raw -> [String] in
                guard let pair = raw as? [Any], pair.count == 2,
                      let ids = pair as? [String], ids.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 1024 }), ids[0] != ids[1] else {
                    throw LADError.message("Each clearance pair requires two different physical part IDs.")
                }
                return ids
            }
            let overrides = try renderJointPositions(arguments) ?? [:]
            let artifact = try await artifact(arguments)
            let preview = artifact.preview!
            guard let motion = preview.assemblyMotion else { throw LADError.message("The design has no assembly joints to move.") }
            guard let joint = motion.joints.first(where: { $0.id == jointID }), joint.isMovable else {
                throw LADError.message("Sweep an existing movable joint of this design.")
            }
            try motion.requireIndependent(jointID)
            for id in overrides.keys.sorted() { try motion.requireIndependent(id) }
            let owners = Dictionary(artifact.parts.flatMap(\.flattened).filter { !$0.isGroup && !$0.solidIndices.isEmpty }
                .map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let pairs = try pairIDs.map { ids -> [[Int]] in
                try ids.map { id in
                    guard let owner = owners[id] else { throw LADError.message("‘\(id)’ is not a physical part of this design.") }
                    return owner.solidIndices.sorted()
                }
            }
            guard pairs.allSatisfy({ Set($0[0]).isDisjoint(with: $0[1]) }) else {
                throw LADError.message("Each clearance pair requires two different physical parts.")
            }
            let involved = Set(pairs.flatMap { $0.flatMap { $0 } })
            let parts = artifact.parts
            let shown = preview.assemblyPose?.positions ?? [:], requested = AssemblyMotion.sweep(from: from, to: to, steps: steps)
            let solving = Task.detached(priority: .userInitiated) { () throws -> [AssemblyPose?] in
                // Each pose is reached from the last reachable one.
                var current = try motion.move(parts: parts, from: shown, to: overrides.filter { $0.key != jointID }).positions
                var poses = [AssemblyPose?]()
                for position in requested {
                    try Task.checkCancellation()
                    do {
                        let pose = try motion.move(parts: parts, from: current, to: [jointID: position], driving: jointID)
                        current = pose.positions; poses.append(pose)
                    } catch is CancellationError { throw CancellationError() }
                    catch { poses.append(nil) }
                }
                return poses
            }
            let poses = try await withTaskCancellationHandler(operation: { try await solving.value }, onCancel: { solving.cancel() })
            try checkCancellation()
            let reachable = poses.compactMap { $0 }
            guard !reachable.isEmpty else {
                throw LADError.message("\(joint.name) cannot reach any position in this range within the design's joint constraints and motion limits.")
            }
            let measured = try await engine.clearance(preview, pairs: pairs,
                poses: reachable.map { $0.solidTransforms.filter { involved.contains($0.key) } }, python: python, threads: threads)
            try checkCancellation()
            // Where rounding put the range just past a limit, the joint was at the limit.
            let positions = zip(requested, poses).map { $1?.positions[jointID] ?? $0 }
            // Report only joints that actually move during the sweep.
            let moving = motion.joints.map(\.id).filter { id in
                let values = reachable.compactMap { $0.positions[id] }
                return values.contains { abs($0 - values[0]) > 1e-9 }
            }
            var samples = [[String: Any]](), unreachable = [Double]()
            var cursor = 0
            for (index, pose) in poses.enumerated() {
                guard let pose else { unreachable.append(positions[index]); continue }
                let clearance = measured[cursor]; cursor += 1
                samples.append(["position": positions[index],
                                "jointPositions": Dictionary(uniqueKeysWithValues: moving.map { ($0, pose.positions[$0] ?? 0) }),
                                "distances": clearance.map(\.distance),
                                "overlapVolumes": clearance.map { item -> Any in
                                    guard item.distance <= 1e-6 else { return 0.0 }
                                    return item.overlapVolume.map { $0 as Any } ?? NSNull()
                                }])
            }
            let reachedPositions = poses.indices.filter { poses[$0] != nil }.map { positions[$0] }
            let summaries = pairIDs.indices.map { pair -> [String: Any] in
                let values = measured.map { $0[pair] }
                let minimum = values.indices.min { values[$0].distance < values[$1].distance }!
                let interfering = values.indices.filter { values[$0].distance <= 1e-6 && (values[$0].overlapVolume ?? 1) > 1e-6 }
                let touching = values.indices.filter { values[$0].distance <= 1e-6 && (values[$0].overlapVolume ?? 1) <= 1e-6 }
                var summary: [String: Any] = [
                    "parts": pairIDs[pair], "minimumDistance": values[minimum].distance,
                    "minimumAt": reachedPositions[minimum], "closestPoints": values[minimum].closestPoints,
                    "interferencePositions": interfering.map { reachedPositions[$0] },
                    "contactPositions": touching.map { reachedPositions[$0] },
                    "maximumOverlapVolume": interfering.compactMap { values[$0].overlapVolume }.max() ?? 0]
                if values.contains(where: { $0.distance <= 1e-6 && $0.overlapVolume == nil }) {
                    summary["unresolvedOverlap"] = true
                }
                if let owners = values[minimum].closestFeatures { summary["closestFeatures"] = featureInfo(owners, in: artifact) }
                if let worst = interfering.max(by: { (values[$0].overlapVolume ?? 0) < (values[$1].overlapVolume ?? 0) }),
                   let faces = values[worst].interferenceFeatures {
                    summary["interferenceFeatures"] = faces.map { featureInfo($0, in: artifact) }
                    summary["interferenceFeaturesAt"] = reachedPositions[worst]
                }
                return summary
            }
            return try result(["artifactID": artifact.id, "joint": jointID, "positionUnit": joint.unit, "from": from, "to": to,
                               "steps": steps, "pairs": summaries, "samples": samples, "unreachablePositions": unreachable,
                               "units": "mm"])
        case "lad_screenshot":
            try allowed(arguments, ["requestView"])
            var view = try requestView(arguments)
            var source = "The user's viewport when the request was made"
            if view == nil, let liveView, let live = liveView() {
                try live.view.validate()
                registerRequestView(live.view, on: live.version)
                view = live.view
                source = "The user's viewport now"
            }
            guard let view else {
                if let latest = latestRequestViewID {
                    throw LADError.message("Pass requestView with a request view ID, such as this request's \(latest.uuidString).")
                }
                let artifact = try await artifact([:])
                let png = try await CADAgentRenderer.renderPNG(preview: artifact.preview!, hiddenSolids: hiddenSolids,
                    solidColors: PartColorState.solidColors(in: artifact.parts, overrides: initialPartColors))
                try checkCancellation()
                let url = try workspace.write(png, path: "renders/\(UUID().uuidString).png")
                return try imageResult(url, metadata: ["source": "LAD offscreen fallback; no viewport is available", "artifactID": artifact.id])
            }
            let artifact = try await requestViewArtifact(view)
            return try await render(["artifactID": artifact.id], through: view, source: source)
        case "lad_export_step":
            try allowed(arguments, ["artifactID", "path", "solidIndices"])
            let requestedID = try string("artifactID", arguments) ?? "current"
            guard !reconstructionArtifacts.contains(requestedID),
                  artifacts[requestedID].map({ !reconstructionPrograms.contains($0.model.script) }) ?? true else {
                throw LADError.message("Use lad_mesh_export_step with this reconstruction's committed revision and accepted comparison for source verification and STEP readback.")
            }
            let previous = artifacts[requestedID]
            let artifact = try await artifact(arguments)
            let preview = artifact.preview!
            var indices = try indices(arguments, preview: preview)
            if let requested = indices, let previous, previous.preview == nil, !previous.parts.isEmpty {
                indices = try Self.remappedExportIndices(requested, from: previous.parts, to: artifact.parts)
            }
            let data = try await engine.exportSTEP(preview, solidIndices: indices, solidColors: renderColors(for: artifact),
                                                   names: stepNames(for: artifact), python: python, threads: threads)
            try checkCancellation()
            let relative = try string("path", arguments) ?? "exports/\(artifact.id).step"
            let workspace = self.workspace
            let url = try await fileWork { try workspace.write(data, path: relative) }
            return try result(["artifactID": artifact.id, "path": url.path, "byteCount": data.count,
                               "solidIndices": (indices ?? Set(0..<preview.solids)).sorted()])
        default: throw LADError.message("Unknown LAD tool ‘\(name)’.")
        }
    }

    private func stageVersion(_ version: ProjectVersionContext.Version) async throws -> CADAgentToolResult {
        let workspace = self.workspace
        let prepared = try await fileWork { try CADAgentVersionFiles.prepare(version, workspace: workspace) }
        var sizes = versionInputSizes
        for (path, count) in prepared.inputSizes { sizes[path] = count }
        var total = 0
        for count in sizes.values {
            guard count <= ProjectStore.maximumFileBytes - total else {
                throw LADError.message("Saved version inputs exceed the design's 1,024 MB storage limit.")
            }
            total += count
        }
        versionInputSizes = sizes
        try await fileWork { try CADAgentVersionFiles.write(prepared, workspace: workspace) }
        guard let object = try JSONSerialization.jsonObject(with: prepared.payload) as? [String: Any] else {
            throw LADError.message("The saved version metadata is unavailable.")
        }
        return try result(object)
    }

    /// Reads, hashes or writes files that can take hundreds of megabytes away
    /// from the main actor, until the call or all the agent's work is canceled.
    private func fileWork<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        let id = UUID()
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try operation()
        }
        fileWorkStops[id] = { task.cancel() }
        defer { fileWorkStops.removeValue(forKey: id) }
        let value = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
        try checkCancellation()
        return value
    }

    private func build(_ model: ModelSpec, id: String? = nil, version: ProjectVersionContext.Version? = nil, preparedPreview: PreviewMesh? = nil,
                       print: Bool = false, validateInputs: Bool = false, hasTitle: Bool = false, hasSummary: Bool = false) async throws -> Artifact {
        let id = id ?? UUID().uuidString
        var preview: PreviewMesh
        if let preparedPreview { preview = preparedPreview }
        else if let cached = validatedPreview(for: model, print: print) { preview = cached }
        else { preview = try await engine.buildPreview(model, print: print, python: python, threads: threads, verifyLater: true,
                                                       validateInputs: validateInputs, checking: true) }
        try checkCancellation()
        if print {
            // The printing version must keep the ordinary build's parts.
            let design: PreviewMesh
            if let cached = validatedPreview(for: model) { design = cached }
            else { design = try await build(model, version: version).preview! }
            do { try PrintLayout.validateParts(of: preview, matching: design) }
            catch let failure as EngineBuildFailure { throw LADError.message(EngineFailureDiagnostic.repairText(for: failure)) }
        }
        runtime = preview.runtime
        let programURL = try workspace.write(Data(model.script.utf8), path: "artifacts/\(id)/program.py")
        let metadataURL = workspace.root.appendingPathComponent("artifacts/\(id)/metadata.json")
        let defaults = Self.parts(in: preview)
        let previous = artifacts[id]
        let layout = previous?.partLayout ?? version?.partLayout ?? (version == nil ? partLayout : nil)
            ?? previous.flatMap { $0.parts.isEmpty ? nil : PartLayout(nodes: $0.parts) }
        let resolvedLayout = layout.map {
            $0.remappingGenericParts(to: defaults).reconciled(with: defaults,
                allowingPlacementChanges: Set(model.reorganizePartIDs ?? []))
        } ?? PartLayout(nodes: defaults)
        let nodes = resolvedLayout.nodes
        if let version, let positions = version.jointPositions,
           constructionMatches(version.model, model), let motion = preview.assemblyMotion {
            let solving = Task.detached(priority: .userInitiated) { try motion.solve(parts: nodes, positions: positions) }
            preview.assemblyPose = try await withTaskCancellationHandler(operation: { try await solving.value }, onCancel: { solving.cancel() })
            try checkCancellation()
        }
        let inherited = previous?.partColors ?? (version != nil ? version?.partColors ?? [:]
            : artifacts["current"]?.partColors ?? initialPartColors)
        let physicalIDs = Self.physicalIDs(in: nodes)
        let patch = (previous?.colorChanges ?? (version == nil ? artifacts["current"]?.colorChanges ?? [] : []))
            .filter { physicalIDs.contains($0.partID) }
        let inheritedMaterials = previous?.partMaterials ?? (version != nil ? version?.partMaterials ?? [:]
            : artifacts["current"]?.partMaterials ?? initialPartMaterials)
        let materialPatch = (previous?.materialChanges ?? (version == nil ? artifacts["current"]?.materialChanges ?? [] : []))
            .filter { physicalIDs.contains($0.partID) }
        // A repair's current design can have staged changes for parts its own
        // layout does not list yet, so a build applies the changes it inherits.
        var artifact = Artifact(id: id, model: model, preview: preview, programURL: programURL, metadataURL: metadataURL,
            version: version, parts: nodes, partLayout: resolvedLayout,
            partColors: Self.completePartColors(in: nodes, colors: Self.applying(patch, to: inherited)),
            colorChanges: patch,
            partMaterials: Self.applying(materialPatch, to: inheritedMaterials.filter { physicalIDs.contains($0.key) && $0.value.isValid }),
            materialChanges: materialPatch, print: print,
            hasTitle: previous?.hasTitle ?? hasTitle, hasSummary: previous?.hasSummary ?? hasSummary)
        // Rebuilding an evicted artifact keeps what was staged on its geometry.
        if let previous, previous.print == print, constructionMatches(previous.model, model) {
            artifact.demonstrations = previous.demonstrations
        }
        _ = try workspace.write(JSONSerialization.data(withJSONObject: summary(artifact, complete: true), options: [.sortedKeys, .prettyPrinted]), path: "artifacts/\(id)/metadata.json")
        artifacts[id] = artifact
        if !artifactOrder.contains(id) { artifactOrder.append(id) }
        startVerification(of: artifact)
        // Retain recipes for replay while bounding heavyweight display caches.
        // An evicted candidate rebuilds when inspected or committed, and then
        // counts as the most recently built one.
        previewOrder.removeAll { $0 == id }
        previewOrder.append(id)
        for old in previewOrder.dropLast(Self.retainedCandidatePreviews) where old != "current" { artifacts[old]?.preview = nil }
        previewOrder = previewOrder.filter { artifacts[$0]?.preview != nil }
        return artifact
    }

    /// Exact checks and STEP verification run while the agent reviews the
    /// candidate; a failure is reported with the next tool result.
    private func startVerification(of artifact: Artifact) {
        guard let preview = artifact.preview,
              let task = engine.startVerification(preview, python: python, threads: threads) else { return }
        let id = artifact.id
        Task { [weak self] in
            guard case .failure(let error) = await task.result, error is EngineBuildFailure, let self, !cancelled else { return }
            verificationFailures.append(["artifactID": id, "error": EngineFailureDiagnostic.repairText(for: error)])
        }
    }

    private func verificationStatus(_ summary: [String: Any], _ artifact: Artifact) -> [String: Any] {
        guard artifact.preview?.pendingValidationHash != nil else { return summary }
        var result = summary
        result["verification"] = "running; lad_validate reports the outcome"
        return result
    }

    private static func parts(in preview: PreviewMesh?) -> [PartNode] {
        guard let preview else { return [] }
        return preview.parts ?? (0..<preview.solids).map {
            PartNode(id: "solid/\($0)", name: "Part \($0 + 1)", solidIndices: [$0])
        }
    }

    private static func physicalIDs(in nodes: [PartNode]) -> Set<String> {
        Set(nodes.flatMap(\.flattened).filter { !$0.solidIndices.isEmpty }.map(\.id))
    }

    /// Color lookup can expose saved ownership before a cold replay. Keep an
    /// export subset attached to those physical identities if native order changes.
    private static func remappedExportIndices(_ requested: Set<Int>, from previous: [PartNode],
                                             to current: [PartNode]) throws -> Set<Int> {
        let owners = Dictionary(uniqueKeysWithValues: current.flatMap(\.flattened).filter {
            !$0.solidIndices.isEmpty
        }.map { ($0.id, $0.solidIndices) })
        var result = Set<Int>()
        for part in previous.flatMap(\.flattened) where !Set(part.solidIndices).isDisjoint(with: requested) {
            guard let indices = owners[part.id], indices.count == part.solidIndices.count else {
                throw LADError.message("Part ownership changed while rebuilding this artifact. Inspect its current parts before exporting a subset.")
            }
            for (old, new) in zip(part.solidIndices, indices) where requested.contains(old) { result.insert(new) }
        }
        guard result.count == requested.count else {
            throw LADError.message("The selected export parts are no longer available. Inspect the artifact's current parts.")
        }
        return result
    }

    private func colorArtifact(_ arguments: [String: Any]) throws -> Artifact {
        let id = try string("artifactID", arguments) ?? "current"
        guard let artifact = artifacts[id] else {
            throw LADError.message(id == "current" ? "There is no current design with parts to color."
                : "The requested CAD artifact is unavailable in this task.")
        }
        return artifact
    }

    private func materialArtifact(_ arguments: [String: Any]) throws -> Artifact {
        let id = try string("artifactID", arguments) ?? "current"
        guard let artifact = artifacts[id] else {
            throw LADError.message(id == "current" ? "There is no current design with parts to assign materials to."
                : "The requested CAD artifact is unavailable in this task.")
        }
        return artifact
    }

    private func colorChanges(_ arguments: [String: Any]) throws -> [CADPartColorChange] {
        guard let values = arguments["changes"] as? [[String: Any]], !values.isEmpty, values.count <= 256 else {
            throw LADError.message("Provide between 1 and 256 part color assignments.")
        }
        return try values.map { value in
            try allowed(value, ["partID", "color"])
            let id = try string("partID", value, required: true)!
            guard let raw = value["color"] else { throw LADError.message("Each part color assignment requires color, or null to use the neutral default finish.") }
            if raw is NSNull { return CADPartColorChange(partID: id, color: nil) }
            guard let components = raw as? [String: Any],
                  Set(components.keys).subtracting(["alpha"]) == ["red", "green", "blue"] else {
                throw LADError.message("Part colors require red, green and blue sRGB components between 0 and 1, with optional alpha.")
            }
            func component(_ name: String) throws -> Double {
                guard let number = components[name] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      number.doubleValue.isFinite, (0...1).contains(number.doubleValue) else {
                    throw LADError.message("Part color components must be finite numbers between 0 and 1.")
                }
                return number.doubleValue
            }
            return CADPartColorChange(partID: id, color: PartColor(red: try component("red"),
                green: try component("green"), blue: try component("blue"),
                alpha: components["alpha"] == nil ? 1 : try component("alpha")))
        }
    }

    private static func applying(_ changes: [CADPartColorChange], to colors: [String: PartColor]) -> [String: PartColor] {
        changes.reduce(into: colors) { $0[$1.partID] = $1.color ?? PartColorState.defaultFinish }
    }

    private static func applying(_ changes: [CADPartMaterialChange], to materials: [String: PartMaterial]) -> [String: PartMaterial] {
        changes.reduce(into: materials) { $0[$1.partID] = $1.material }
    }

    private static func completePartColors(in nodes: [PartNode], colors: [String: PartColor]) -> [String: PartColor] {
        Dictionary(uniqueKeysWithValues: nodes.flatMap(\.flattened).filter { !$0.solidIndices.isEmpty }.map { node in
            (node.id, colors[node.id] ?? node.color ?? PartColorState.defaultFinish)
        })
    }

    /// Agents always see the complete color, including full opacity.
    private func colorInfo(_ node: PartNode, in artifact: Artifact) throws -> [String: Any] {
        let color = artifact.partColors[node.id] ?? PartColorState.defaultFinish
        return ["color": ["red": color.red, "green": color.green, "blue": color.blue, "alpha": color.alpha]]
    }

    private func colorPage(_ artifact: Artifact, offset: Int, limit: Int) throws -> [String: Any] {
        var nodes: [(PartNode, String?)] = []
        func append(_ children: [PartNode], parent: String?) {
            for node in children { nodes.append((node, parent)); append(node.children ?? [], parent: node.id) }
        }
        append(artifact.parts, parent: nil)
        let page = try nodes.dropFirst(offset).prefix(limit).map { node, parent -> [String: Any] in
            var item: [String: Any] = ["partID": node.id, "name": node.name, "isGroup": node.isGroup,
                                      "solidIndices": node.solidIndices]
            if let parent { item["parentID"] = parent }
            if !node.solidIndices.isEmpty { item.merge(try colorInfo(node, in: artifact)) { _, color in color } }
            return item
        }
        return ["artifactID": artifact.id, "offset": offset, "total": nodes.count, "items": page,
                "hasMore": offset + page.count < nodes.count, "staged": !artifact.colorChanges.isEmpty]
    }

    /// Design materials take precedence over library materials of the same name.
    private func designMaterials(for artifact: Artifact?) -> [PartMaterial] {
        var seen = Set<PartMaterial>()
        let assigned = (artifact?.partMaterials.values.map { $0 } ?? []) + initialPartMaterials.values
        return (definedMaterials + projectMaterials + assigned.sorted(by: PartMaterial.alphabetical)).filter { seen.insert($0).inserted }
    }

    private func materialDefinitions(_ arguments: [String: Any]) throws -> [PartMaterial] {
        guard let raw = arguments["materials"] else { return [] }
        guard let values = raw as? [[String: Any]], !values.isEmpty, values.count <= 64 else {
            throw LADError.message("Define between 1 and 64 materials at once.")
        }
        let existing = designMaterials(for: nil) + artifacts.values.flatMap { $0.partMaterials.values }
        var result: [PartMaterial] = []
        for value in values {
            try allowed(value, ["name", "density"])
            let name = try string("name", value, required: true)!
            guard let number = value["density"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
                throw LADError.message("Each material requires a density in \(PartMaterial.densityUnit).")
            }
            let material = try PartMaterial.validated(name: name, density: number.doubleValue)
            if let known = (existing + result).first(where: { $0.key == material.key }) {
                guard known == material else {
                    throw LADError.message("This design already has a material named ‘\(known.name)’ at \(known.density.formatted()) \(PartMaterial.densityUnit). Assign it by name or choose a distinct name.")
                }
                if !definedMaterials.contains(material) && !projectMaterials.contains(material) && !result.contains(material) {
                    result.append(material)
                }
                continue
            }
            if let library = materialLibrary.first(where: { $0.key == material.key }), library != material {
                throw LADError.message("LAD's material library has ‘\(library.name)’ at \(library.density.formatted()) \(PartMaterial.densityUnit). Assign it by name or choose a distinct name.")
            }
            result.append(material)
        }
        guard projectMaterials.count + definedMaterials.count + result.count <= PartMaterialState.maximumDesignMaterials else {
            throw LADError.message("The design has too many materials.")
        }
        return result
    }

    private func materialChanges(_ arguments: [String: Any], known: [PartMaterial]) throws -> [CADPartMaterialChange] {
        guard let values = arguments["changes"] as? [[String: Any]], !values.isEmpty, values.count <= 256 else {
            throw LADError.message("Provide between 1 and 256 part material assignments.")
        }
        return try values.map { value in
            try allowed(value, ["partID", "material"])
            let id = try string("partID", value, required: true)!
            guard let raw = value["material"] else {
                throw LADError.message("Each part material assignment requires material, or null to leave the part unassigned.")
            }
            if raw is NSNull { return CADPartMaterialChange(partID: id, material: nil) }
            guard let name = raw as? String else {
                throw LADError.message("Assign a material by name, or null to leave the part unassigned.")
            }
            let key = PartMaterial.key(try PartMaterial.validatedName(name))
            let design = Set(known.filter { $0.key == key })
            guard design.count <= 1 else {
                throw LADError.message("Several design materials are named ‘\(name)’. Define a material with a distinct name.")
            }
            guard let material = design.first ?? materialLibrary.first(where: { $0.key == key }) else {
                throw LADError.message("No design or library material is named ‘\(name)’. Define it with materials first.")
            }
            return CADPartMaterialChange(partID: id, material: material)
        }
    }

    private func materialCatalog(for artifact: Artifact?) -> [String: Any] {
        let library = Set(materialLibrary)
        func entries(_ materials: [PartMaterial]) -> [[String: Any]] {
            materials.map { ["name": $0.name, "density": $0.density] }
        }
        return ["densityUnit": PartMaterial.densityUnit, "massUnit": "g",
                "designMaterials": entries(designMaterials(for: artifact).filter { !library.contains($0) }),
                "libraryMaterials": entries(materialLibrary)]
    }

    private func materialPage(_ artifact: Artifact, offset: Int, limit: Int) throws -> [String: Any] {
        var nodes: [(PartNode, String?)] = []
        func append(_ children: [PartNode], parent: String?) {
            for node in children { nodes.append((node, parent)); append(node.children ?? [], parent: node.id) }
        }
        append(artifact.parts, parent: nil)
        let page = try nodes.dropFirst(offset).prefix(limit).map { node, parent -> [String: Any] in
            var item: [String: Any] = ["partID": node.id, "name": node.name, "isGroup": node.isGroup,
                                      "solidIndices": node.solidIndices]
            if let parent { item["parentID"] = parent }
            if !node.solidIndices.isEmpty {
                item["material"] = try artifact.partMaterials[node.id].map { try json($0) } ?? NSNull()
            }
            return item
        }
        var info = materialCatalog(for: artifact)
        info.merge(["artifactID": artifact.id, "offset": offset, "total": nodes.count, "items": page,
                    "hasMore": offset + page.count < nodes.count, "staged": !artifact.materialChanges.isEmpty]) { _, new in new }
        return info
    }

    /// Native features with the stable IDs of the parts that own them; null
    /// where a feature is unknown.
    private func featureInfo(_ ids: [CADFeatureID?], in artifact: Artifact) -> [Any] {
        let owners = Dictionary(artifact.parts.flatMap(\.flattened).flatMap { node in node.solidIndices.map { ($0, node.id) } }) { first, _ in first }
        return ids.map { id -> Any in
            guard let id else { return NSNull() }
            var info: [String: Any] = ["id": id.id, "kind": id.kind.rawValue, "solidIndex": id.solidIndex, "localIndex": id.localIndex]
            if let partID = owners[id.solidIndex] { info["partID"] = partID }
            return info
        }
    }

    private func renderColors(for artifact: Artifact) -> [Int: PartColor] {
        PartColorState.solidColors(in: artifact.parts, overrides: artifact.partColors)
    }

    private func stepNames(for artifact: Artifact) -> STEPItem {
        STEPItem(design: versions.designName ?? artifact.model.title, parts: artifact.parts)
    }

    private func artifact(_ arguments: [String: Any]) async throws -> Artifact {
        let id = try string("artifactID", arguments) ?? "current"
        if let artifact = artifacts[id] {
            return artifact.preview == nil
                ? try await build(artifact.model, id: id, version: artifact.version, print: artifact.print) : artifact
        }
        if id == "current", let current { return try await build(current, id: "current") }
        throw LADError.message(id == "current" ? "There is no current design. Build a CAD program first." : "The requested CAD artifact is unavailable in this task.")
    }

    /// `complete` includes the samples of coupling tables, for the artifact's metadata file.
    private func summary(_ artifact: Artifact, complete: Bool = false) -> [String: Any] {
        let preview = artifact.preview!
        var result: [String: Any] = ["artifactID": artifact.id, "units": "mm", "programPath": artifact.programURL.path,
                                    "metadataPath": artifact.metadataURL.path, "solids": preview.solids, "faces": preview.faces,
                                    "volume": preview.volume, "surfaceArea": preview.area,
                                    "buildSeconds": preview.buildSeconds, "threads": preview.threads,
                                    "assetIDs": (artifact.model.inputAssets ?? []).map(\.id),
                                    "topologyCounts": ["vertices": preview.topology?.vertices.count ?? 0,
                                                       "edges": preview.topology?.edges.count ?? 0, "faces": preview.topology?.faces.count ?? 0]]
        if !(preview.assemblyPose?.solidTransforms.isEmpty ?? true) {
            result["builtBounds"] = preview.bounds; result["builtSize"] = preview.size
            result["boundsAvailability"] = "Use lad_inspect kind=parts for exact bounds at the current assembly pose."
        } else {
            result["bounds"] = preview.bounds; result["size"] = preview.size
        }
        if let motion = preview.assemblyMotion, var definition = try? json(motion) {
            if !complete, motion.couplings.contains(where: { $0.samples != nil }), let couplings = definition["couplings"] as? [[String: Any]] {
                definition["couplings"] = couplings.map(Self.withoutSamples)
                definition["samples"] = "The file at metadataPath lists the samples of the coupling tables."
            }
            result["assemblyMotion"] = definition
            result["jointPositions"] = preview.assemblyPose?.positions ?? Dictionary(uniqueKeysWithValues: motion.joints.map { ($0.id, $0.position) })
        }
        if let runtime = preview.runtime, let info = try? json(runtime) { result["runtime"] = info }
        if let version = artifact.version { result["versionID"] = version.id.uuidString }
        if artifact.print { result["print"] = true }
        else if preview.printVersion == true { result["definesPrintVersion"] = true }
        if let pins = preview.printDown, !pins.isEmpty {
            result["printDown"] = pins.map { ["solidIndex": $0.solid, "direction": $0.direction] as [String: Any] }
        }
        return result
    }

    /// A coupling table can have thousands of samples, which the agent wrote itself.
    private static func withoutSamples(_ coupling: [String: Any]) -> [String: Any] {
        guard let samples = coupling["samples"] as? [[Double]] else { return coupling }
        var result = coupling
        result["samples"] = nil
        result["sampleCount"] = samples.count
        for (index, key) in ["driverRange", "followerRange"].enumerated() {
            let values = samples.map { $0[index] }
            result[key] = [values.min(), values.max()].compactMap { $0 }
        }
        return result
    }

    private func constructionMatches(_ first: ModelSpec, _ second: ModelSpec) -> Bool {
        guard first.units == second.units, first.script == second.script, first.sourceSTEP == second.sourceSTEP else { return false }
        // Programs have the full Python API and may iterate imported_assets.
        // Its insertion order is therefore part of the construction contract.
        let a = first.inputAssets ?? []
        let b = second.inputAssets ?? []
        return a.count == b.count && zip(a, b).allSatisfy { $0.id == $1.id && $0.format == $1.format && $0.data == $1.data }
    }

    private func imageResult(_ url: URL, metadata: [String: Any]) throws -> CADAgentToolResult {
        // Verify the renderer wrote a regular workspace file before the MCP
        // adapter reads it. The audited call saves these exact bytes with its
        // activity event.
        let bytes = try workspace.read(url.path, maximumBytes: 32 * 1024 * 1024)
        var info = metadata
        info["path"] = url.path
        info["byteCount"] = bytes.count
        info["sha256"] = SHA256.hexDigest(bytes)
        return try CADAgentToolResult(metadata: info, image: .init(path: url.path, data: bytes))
    }

    private func result(_ object: [String: Any]) throws -> CADAgentToolResult {
        try CADAgentToolResult(metadata: object)
    }
    private func json<T: Encodable>(_ value: T) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as! [String: Any]
    }
    private func checkCancellation() throws {
        if cancelled { throw CancellationError() }
        try Task.checkCancellation()
    }
    private func allowed(_ values: [String: Any], _ keys: Set<String>) throws {
        guard Set(values.keys).isSubset(of: keys) else { throw LADError.message("The LAD tool request contains unsupported arguments.") }
    }
    private func string(_ key: String, _ values: [String: Any], required: Bool = false) throws -> String? {
        guard required || values[key] != nil else { return nil }
        return try AgentToolText.line(self.required(key, values), named: key)
    }
    private func required(_ key: String, _ values: [String: Any]) throws -> Any {
        guard let value = values[key] else { throw LADError.message("The LAD tool requires ‘\(key)’.") }
        return value
    }
    private func bool(_ key: String, _ values: [String: Any]) throws -> Bool? {
        guard let value = values[key] else { return nil }
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw LADError.message("The LAD tool argument ‘\(key)’ must be true or false.")
        }
        return number.boolValue
    }
    private func strings(_ key: String, _ values: [String: Any]) throws -> [String]? {
        guard let value = values[key] else { return nil }
        guard let list = value as? [String], list.count <= 256,
              list.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 1_024 }) else {
            throw LADError.message("The LAD tool argument ‘\(key)’ must be an array of identities.")
        }
        return list
    }
    private func boundedText(_ key: String, _ values: [String: Any], fallback: String, maximum: Int) throws -> String {
        guard let given = values[key] else { return fallback }
        guard let value = given as? String,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.count <= maximum, !value.contains("\0") else {
            throw LADError.message("‘\(key)’ must be nonempty text of at most \(maximum) characters.")
        }
        return value
    }
    /// lad_import's `name`, when it has one.
    private func inputName(_ values: [String: Any]) throws -> String? {
        guard let value = values["name"] else { return nil }
        guard let name = value as? String else { throw LADError.message("‘name’ must be text.") }
        if let problem = CADInputAsset.nameProblem(name) {
            throw LADError.message("‘name’ \(problem). Use a filename of at most \(CADInputAsset.maximumNameBytes) UTF-8 bytes without slashes, backslashes, line breaks or control characters, or leave ‘name’ out to use the file's own.")
        }
        return name
    }
    private func integer(_ key: String, _ values: [String: Any], fallback: Int, range: ClosedRange<Int>) throws -> Int {
        guard let raw = values[key] else { return fallback }
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue == Double(number.intValue), range.contains(number.intValue) else {
            throw LADError.message("The LAD tool argument ‘\(key)’ is outside its supported range.")
        }
        return number.intValue
    }
    private func finite(_ key: String, _ values: [String: Any]) throws -> Double {
        guard let number = values[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, abs(number.doubleValue) <= 1e9 else {
            throw LADError.message("The LAD tool requires ‘\(key)’ as a finite number.")
        }
        return number.doubleValue
    }

    static let requestViewAspects: Set<String> = ["camera", "section", "hiddenParts", "selection", "pose", "grid", "demonstration"]

    /// A request view with its version as it was then: a version made or
    /// recolored after the task began is not among the task's `versions`.
    typealias SeenView = (view: ProjectRequestView, version: ProjectVersionContext.Version?)

    func registerRequestView(_ view: ProjectRequestView, on version: ProjectVersionContext.Version? = nil) {
        requestViews[view.id] = view
        seenVersions[view.id] = version
        latestRequestViewID = view.id
    }

    private func requestView(_ arguments: [String: Any]) throws -> ProjectRequestView? {
        guard let raw = arguments["requestView"] else { return nil }
        guard let text = raw as? String, let id = UUID(uuidString: text) else {
            throw LADError.message("The requestView must be a request view ID.")
        }
        guard let view = requestViews[id] else {
            throw LADError.message("Request view \(text) is not available. Use a request view ID from this request or the saved request view manifest.")
        }
        return view
    }

    private func omittedAspects(_ arguments: [String: Any]) throws -> Set<String> {
        guard let raw = arguments["omit"] else { return [] }
        guard arguments["requestView"] != nil else { throw LADError.message("Pass omit only with requestView.") }
        guard let list = raw as? [String], Set(list).isSubset(of: Self.requestViewAspects) else {
            throw LADError.message("omit may list camera, section, hiddenParts, selection, pose, grid and demonstration.")
        }
        return Set(list)
    }

    private func version(shownIn view: ProjectRequestView) -> ProjectVersionContext.Version? {
        seenVersions[view.id] ?? versions.versions.first { $0.id == view.revisionID }
    }

    /// The geometry the user saw in a request view: its version's build, or
    /// that build's printing version. A repair's current design is not the
    /// selected version but the program LAD rejected.
    private func requestViewArtifact(_ view: ProjectRequestView) async throws -> Artifact {
        guard let version = version(shownIn: view) else {
            throw LADError.message("The version request view \(view.id.uuidString) shows is not available in this task.")
        }
        var artifact: Artifact
        if version.id == versions.selectedRevisionID, let current = artifacts["current"], constructionMatches(current.model, version.model) {
            artifact = try await self.artifact(["artifactID": "current"])
        } else {
            artifact = try await build(version.model, version: version)
        }
        if view.printVersion == true, artifact.preview?.printVersion == true {
            artifact = try await build(artifact.model, version: artifact.version, print: true)
        }
        return artifact
    }

    /// A request view's native indices and anchors belong to this artifact's geometry.
    private func requestViewGeometryMatches(_ view: ProjectRequestView, _ artifact: Artifact) -> Bool {
        guard let version = version(shownIn: view),
              constructionMatches(artifact.model, version.model) else { return false }
        return artifact.print == (view.printVersion == true) || artifact.preview?.printVersion != true
    }

    /// Whether the parts of the view's geometry stand where the view showed them.
    private func stands(_ preview: PreviewMesh, asIn view: ProjectRequestView, printLayout: Bool) -> Bool {
        guard !printLayout else { return false }
        guard let motion = preview.assemblyMotion else { return true }
        let shown = motion.independentPositions(preview.assemblyPose?.positions ?? [:])
        return (view.jointPositions ?? [:]).allSatisfy { abs((shown[$0.key] ?? .infinity) - $0.value) <= 1e-6 }
    }

    private func solids(ofParts ids: [String], in artifact: Artifact) -> (solids: Set<Int>, unmapped: [String]) {
        let nodes = Dictionary(artifact.parts.flatMap(\.flattened).map { ($0.id, $0) }) { first, _ in first }
        var solids = Set<Int>(), unmapped: [String] = []
        for id in ids {
            if let node = nodes[id] { solids.formUnion(node.allSolidIndices) } else { unmapped.append(id) }
        }
        return (solids, unmapped)
    }

    /// What lad_render draws and lad_pick looks at: the posed geometry, view,
    /// visibility, highlights and the facts the result reports.
    private struct RenderSetup {
        var preview: PreviewMesh
        var preset: String
        var projection: ViewportProjectionMode
        var display: ViewportDisplayMode
        var hidden: Set<Int>
        var colors: [Int: PartColor]
        var width: Int
        var height: Int
        var camera: CADAgentCamera
        var sectionPlane: CADSectionPlane?
        var grid: Bool
        var selectedSolids: Set<Int>
        var selectedFeatures: [CADFeatureID]
        var highlight: CADAgentHighlight
        var ghosted: Set<Int>
        var fitsVisibleParts: Bool
        var pixelsPerPoint: Double
        var artifact: Artifact
        /// Reported over the renderer's own capture facts.
        var metadata: [String: Any]
    }

    /// lad_render, optionally through a request view. Explicit arguments win;
    /// the view supplies what they leave out, apart from omitted aspects.
    /// `source` describes a lad_screenshot reconstruction of the view itself.
    private func render(_ arguments: [String: Any], through view: ProjectRequestView?, omitting omit: Set<String> = [],
                        source: String? = nil) async throws -> CADAgentToolResult {
        let setup = try await renderSetup(arguments, through: view, omitting: omit, source: source)
        let captured = try await CADAgentRenderer.renderWithMetadata(preview: setup.preview, view: setup.preset,
            projection: setup.projection, display: setup.display, hiddenSolids: setup.hidden, solidColors: setup.colors,
            width: setup.width, height: setup.height, camera: setup.camera, sectionPlane: setup.sectionPlane, grid: setup.grid,
            selectedSolids: setup.selectedSolids, selectedFeatures: setup.selectedFeatures, agentHighlight: setup.highlight,
            ghostedSolids: setup.ghosted, fitsVisibleParts: setup.fitsVisibleParts, pixelsPerPoint: setup.pixelsPerPoint)
        try checkCancellation()
        let url = try workspace.write(captured.png, path: "renders/\(UUID().uuidString).png")
        return try imageResult(url, metadata: captured.metadata.merging(setup.metadata) { _, supplied in supplied })
    }

    /// lad_pick: what a click at each point of the matching lad_render image
    /// would pick, with stable part IDs, native feature IDs and anchors.
    private func pick(_ points: [CGPoint], _ arguments: [String: Any], through view: ProjectRequestView?,
                      omitting omit: Set<String>) async throws -> CADAgentToolResult {
        let setup = try await renderSetup(arguments, through: view, omitting: omit, source: nil)
        guard points.allSatisfy({ (0...CGFloat(setup.width)).contains($0.x) && (0...CGFloat(setup.height)).contains($0.y) }) else {
            throw LADError.message("Image points must lie within the \(setup.width)×\(setup.height) image they come from.")
        }
        let picked = try await CADAgentRenderer.pickWithMetadata(points: points, preview: setup.preview, view: setup.preset,
            projection: setup.projection, display: setup.display, hiddenSolids: setup.hidden, solidColors: setup.colors,
            width: setup.width, height: setup.height, camera: setup.camera, sectionPlane: setup.sectionPlane, grid: setup.grid,
            selectedSolids: setup.selectedSolids, selectedFeatures: setup.selectedFeatures, agentHighlight: setup.highlight,
            ghostedSolids: setup.ghosted, fitsVisibleParts: setup.fitsVisibleParts, pixelsPerPoint: setup.pixelsPerPoint)
        try checkCancellation()
        let preview = setup.preview, nodes = setup.artifact.parts
        let items = try zip(points, picked.picks).map { point, hit -> [String: Any] in
            var item: [String: Any] = ["point": [Double(point.x), Double(point.y)], "hit": hit.solid != nil || hit.feature != nil]
            if let surface = hit.surfacePoint { item["surfacePoint"] = [surface.x, surface.y, surface.z] }
            // Recorded like a request's selection, at the shown pose.
            let recorded = ProjectRequestView.capture(revisionID: UUID(), preview: preview, nodes: nodes,
                selectedSolids: hit.solid.map { [$0] } ?? [], selectedNodeIDs: [], selectedFeatures: hit.feature.map { [$0] } ?? [],
                assemblyPose: preview.assemblyPose)
            if let part = recorded.parts.first { item["part"] = try json(part) }
            if let feature = recorded.features.first {
                var info: [String: Any] = ["id": feature.id.id, "kind": feature.id.kind.rawValue,
                                           "solidIndex": feature.id.solidIndex, "localIndex": feature.id.localIndex]
                if let partID = feature.partID { info["partID"] = partID }
                if let anchor = feature.anchor { info["anchor"] = try json(anchor) }
                item["feature"] = info
            }
            return item
        }
        var metadata = picked.metadata.merging(setup.metadata) { _, supplied in supplied }
        metadata["picks"] = items
        metadata["pointUnits"] = "Image pixels from the top-left corner."
        return try result(metadata)
    }

    /// lad_pick's points: [x, y] image pixels from the top-left corner.
    private func imagePoints(_ values: [String: Any]) throws -> [CGPoint] {
        guard let list = values["points"] as? [Any], (1...64).contains(list.count) else {
            throw LADError.message("Pick between 1 and 64 image points.")
        }
        return try list.map { raw in
            guard let pair = raw as? [Any], pair.count == 2,
                  let numbers = pair as? [NSNumber], numbers.allSatisfy({ CFGetTypeID($0) != CFBooleanGetTypeID() && $0.doubleValue.isFinite }) else {
                throw LADError.message("Each image point is [x, y] in pixels from the top-left corner.")
            }
            return CGPoint(x: numbers[0].doubleValue, y: numbers[1].doubleValue)
        }
    }

    private func renderSetup(_ arguments: [String: Any], through view: ProjectRequestView?, omitting omit: Set<String>,
                             source: String?) async throws -> RenderSetup {
        let recorded = omit.contains("camera") ? nil : view?.viewport
        let explicitCamera = ["view", "yawDegrees", "elevationDegrees", "cameraPosition", "cameraTarget"].contains { arguments[$0] != nil }
        let recordedCamera = explicitCamera ? nil : recorded
        let explicitLayout = try bool("printLayout", arguments), explicitAsBuilt = try bool("asBuilt", arguments)
        var printLayout = explicitLayout ?? false, asBuilt = explicitAsBuilt ?? false
        let preset = try string("view", arguments) ?? "isometric"
        let projectionName = try string("projection", arguments)
            ?? recorded.map { $0.orthographic ? ViewportProjectionMode.isometric.rawValue : ViewportProjectionMode.perspective.rawValue }
            ?? ViewportProjectionMode.isometric.rawValue
        let displayName = try string("display", arguments) ?? view?.viewport?.display.rawValue ?? ViewportDisplayMode.edges.rawValue
        guard ["isometric", "front", "back", "top", "bottom", "left", "right"].contains(preset),
              let projection = ViewportProjectionMode(rawValue: projectionName),
              let display = ViewportDisplayMode(rawValue: displayName) else {
            throw LADError.message("Choose a standard camera view, perspective/isometric projection, and a supported rendering mode.")
        }
        let recordedSize = recorded?.renderSize
        let width = try integer("width", arguments, fallback: recordedSize?.width ?? 1024, range: CADAgentRenderer.renderDimensions)
        let height = try integer("height", arguments, fallback: recordedSize?.height ?? 768, range: CADAgentRenderer.renderDimensions)
        // Lines and text as large, beside the design, as the user saw them. In
        // an image of another size they are never smaller than in one without a view.
        var pixelsPerPoint = recorded.map { Double(height) / $0.height } ?? 1
        if arguments["width"] != nil || arguments["height"] != nil { pixelsPerPoint = max(1, pixelsPerPoint) }
        var camera = try renderCamera(arguments)
        if let recordedCamera {
            var reproduced = CADAgentCamera.reproducing(recordedCamera.rig)
            if arguments["rollDegrees"] != nil { reproduced.rollDegrees = camera.rollDegrees }
            reproduced.zoom = camera.zoom
            try reproduced.validate()
            camera = reproduced
        }
        var sectionPlane = try renderSectionPlane(arguments)
        let recordedSection = arguments["sectionPlane"] == nil && !omit.contains("section") ? view?.viewport?.section?.plane : nil
        if let recordedSection { sectionPlane = recordedSection }
        var jointPositions = try renderJointPositions(arguments)
        let drivingJoint = try string("drivingJoint", arguments)
        if let drivingJoint {
            guard !drivingJoint.isEmpty, drivingJoint.utf8.count <= 1024, jointPositions?[drivingJoint] != nil else {
                throw LADError.message("The assembly drivingJoint must name a joint supplied in jointPositions.")
            }
        }
        let shownStep = try demonstrationArgument(arguments)
        guard !asBuilt || (jointPositions == nil && !printLayout) else {
            throw LADError.message("Render asBuilt without jointPositions or printLayout; it keeps every part where the program built it.")
        }
        let posing = view != nil && !omit.contains("pose") && !printLayout && !asBuilt && jointPositions == nil
        var applied = Set<String>(), unmapped: [String: [String]] = [:]
        if posing, let view {
            // An explicit false replaces its own recorded printing view, as true does.
            if view.printLayout == true, explicitLayout == nil { printLayout = true }
            else if view.printVersion == true, explicitAsBuilt == nil { asBuilt = true }
            if printLayout || asBuilt { applied.insert("pose") }
        }
        var artifact = try await artifact(arguments)
        var preview = artifact.preview!
        // A staged demonstration step supplies its scripted aspects that
        // explicit arguments leave out.
        var scene: DemonstrationScene?, demonstrated = Set<String>()
        var shownDemonstration: ProjectDemonstration?
        if let shownStep {
            guard !artifact.demonstrations.isEmpty else {
                throw LADError.message("Stage a demonstration on this artifact with lad_demonstrate before rendering one of its steps.")
            }
            guard let staged = artifact.demonstrations.first(where: { $0.demonstration.id == shownStep.id }) else {
                throw LADError.message("No demonstration " + (shownStep.id.map { "with id ‘\($0)’" } ?? "without an id")
                    + " is staged on this artifact; it has \(Self.describe(artifact.demonstrations)).")
            }
            guard staged.demonstration.steps.indices.contains(shownStep.step) else {
                throw LADError.message("The staged demonstration has steps 0 to \(staged.demonstration.steps.count - 1).")
            }
            shownDemonstration = staged.demonstration
            let shown = try await demonstrationScene(staged, step: shownStep.step, progress: shownStep.progress, artifact: artifact)
            scene = shown
            if let shownCamera = shown.camera, !explicitCamera {
                var reproduced = shownCamera
                if arguments["rollDegrees"] != nil { reproduced.rollDegrees = camera.rollDegrees }
                reproduced.zoom = camera.zoom
                try reproduced.validate()
                camera = reproduced
                demonstrated.insert("camera")
            }
            if staged.demonstration.scripts(.section), arguments["sectionPlane"] == nil {
                sectionPlane = shown.section
                demonstrated.insert("section")
            }
            if staged.demonstration.scripts(.pose), jointPositions == nil, !asBuilt, !printLayout {
                preview.assemblyPose = shown.preview.assemblyPose
                demonstrated.insert("pose")
            }
        }
        if posing, let view, !printLayout, !asBuilt, let recordedPositions = view.jointPositions, !recordedPositions.isEmpty {
            if let motion = preview.assemblyMotion {
                let missing = recordedPositions.keys.filter { id in !motion.joints.contains { $0.id == id } }.sorted()
                if !missing.isEmpty { unmapped["joints"] = missing }
                let known = motion.independentPositions(recordedPositions)
                if !known.isEmpty { jointPositions = known; applied.insert("pose") }
            } else { unmapped["joints"] = recordedPositions.keys.sorted() }
        }
        if asBuilt {
            preview.assemblyPose = nil
        } else if printLayout {
            guard jointPositions == nil else {
                throw LADError.message("Render printLayout without jointPositions; the printing layout replaces assembly poses.")
            }
            // A reconstruction shows the layout of whatever geometry the user saw.
            guard source != nil || artifact.print || preview.printVersion != true else {
                throw LADError.message("This program reads lad.print. Build its 3D printing version with lad_build print=true and render that artifact with printLayout.")
            }
            let solids = Set(0..<preview.solids)
            let missing = solids.subtracting(artifact.printOrientations.keys)
            if !missing.isEmpty {
                let found = try await engine.printOrientations(preview, solids: missing, python: python, threads: threads)
                try checkCancellation()
                artifact.printOrientations.merge(found) { current, _ in current }
                if artifacts[artifact.id]?.preview?.brepPath == preview.brepPath { artifacts[artifact.id] = artifact }
            }
            preview.assemblyPose = AssemblyPose(positions: [:],
                solidTransforms: PrintLayout.transforms(for: solids, orientations: artifact.printOrientations))
        } else if demonstrated.contains("pose") {
            // The step's solved pose is already in place.
        } else if let jointPositions {
            guard let motion = preview.assemblyMotion else {
                throw LADError.message("The design has no assembly joints to position.")
            }
            for id in jointPositions.keys.sorted() { try motion.requireIndependent(id) }
            let parts = artifact.parts
            let shown = preview.assemblyPose?.positions ?? [:]
            let solving = Task.detached(priority: .userInitiated) {
                try motion.move(parts: parts, from: shown, to: jointPositions, driving: drivingJoint)
            }
            preview.assemblyPose = try await withTaskCancellationHandler(operation: { try await solving.value }, onCancel: { solving.cancel() })
            try checkCancellation()
        }
        let matches = view.map { requestViewGeometryMatches($0, artifact) } ?? false
        let allSolids = Set(0..<preview.solids)
        var hidden = Set<Int>()
        if let selected = try indices(arguments, preview: preview) {
            hidden = allSolids.subtracting(selected)
        } else if let view, !omit.contains("hiddenParts"), !(view.hiddenSolids ?? []).isEmpty {
            applied.insert("hiddenParts")
            if matches {
                hidden = Set(view.hiddenSolids ?? []).intersection(allSolids)
            } else {
                let mapped = solids(ofParts: view.hiddenPartIDs ?? [], in: artifact)
                hidden = mapped.solids
                if !mapped.unmapped.isEmpty { unmapped["hiddenParts"] = mapped.unmapped }
            }
        } else if let shownHidden = scene?.hiddenSolids {
            hidden = shownHidden
            demonstrated.insert("visibility")
        }
        var ghosted = scene?.ghostedSolids ?? []
        if scene?.hiddenSolids != nil { demonstrated.insert("visibility") }
        // The agent highlight: explicit groups, a demonstration step's, or the
        // one a request view recorded while a demonstration showed.
        var highlight = CADAgentHighlight(), highlightUnmapped = [String: [String]]()
        if let raw = arguments["highlight"] {
            let groups = try highlightGroups(raw, artifact: artifact, preview: preview)
            highlight = ProjectDemonstrationTargets.highlight(groups.groups, nodes: artifact.parts, topology: preview.topology,
                                                              solidCount: preview.solids)
            highlightUnmapped = groups.unmapped
        } else if let scene, shownDemonstration?.scripts(.highlight) == true {
            highlight.groups = scene.highlight.groups
            demonstrated.insert("highlight")
        }
        if let view, let shown = view.demonstration, !omit.contains("demonstration") {
            // An explicit highlight replaces the recorded groups, and nothing else.
            let groups = arguments["highlight"] == nil ? shown.highlight ?? [] : []
            let dimensions = shown.dimensions ?? []
            var recorded = CADAgentHighlight()
            if matches {
                recorded = ProjectDemonstrationTargets.highlight(groups, dimensions: dimensions, nodes: artifact.parts,
                                                                 topology: preview.topology, solidCount: preview.solids)
                if !stands(preview, asIn: view, printLayout: printLayout) {
                    // A distance between two parts holds only where they stood.
                    let moved = recorded.dimensions.filter { $0.fromSolid != $0.toSolid }
                    recorded.dimensions.removeAll { moved.contains($0) }
                    if !moved.isEmpty { unmapped["demonstrationDimensions"] = moved.map(\.text) }
                }
                ghosted = ProjectDemonstrationTargets.solids(ofParts: shown.ghostedPartIDs ?? [], in: artifact.parts)
            } else {
                // Other geometry keeps parts by stable ID; features stay behind.
                var missing = [String]()
                recorded.groups = groups.map { group in
                    let mapped = solids(ofParts: group.parts.map(\.partID), in: artifact)
                    missing += mapped.unmapped
                    return CADAgentHighlight.Group(label: group.label, solids: mapped.solids)
                }
                let mappedGhosts = solids(ofParts: shown.ghostedPartIDs ?? [], in: artifact)
                ghosted = mappedGhosts.solids
                missing += mappedGhosts.unmapped
                if !missing.isEmpty { unmapped["demonstrationParts"] = Array(Set(missing)).sorted() }
                let features = groups.flatMap(\.features).map(\.id.id)
                if !features.isEmpty { unmapped["demonstrationFeatures"] = features }
                // Dimensions hold only on the geometry they were measured on.
                if !dimensions.isEmpty { unmapped["demonstrationDimensions"] = dimensions.map(\.text) }
            }
            if !recorded.isEmpty || !ghosted.isEmpty { applied.insert("demonstration") }
            if arguments["highlight"] == nil { highlight.groups = recorded.groups }
            highlight.dimensions = recorded.dimensions
        }
        // The agent highlights a translucent part to see it.
        if arguments["highlight"] != nil { ghosted.subtract(highlight.solids) }
        // A step's dimensions hold at the pose they were measured at.
        if let scene, let staged = shownDemonstration, staged.scripts(.dimensions),
           !staged.scripts(.pose) || demonstrated.contains("pose") {
            highlight.dimensions = scene.highlight.dimensions
            demonstrated.insert("dimensions")
        }
        // An explode displaces parts after the pose, for display only.
        var solidOffsets = [Int: SIMD3<Double>]()
        if !printLayout, let scene, shownDemonstration?.scripts(.explode) == true {
            solidOffsets = scene.solidOffsets
            demonstrated.insert("explode")
        } else if !printLayout, let view, let shown = view.demonstration, !omit.contains("demonstration") {
            solidOffsets = ProjectDemonstrationTargets.solidOffsets(shown.explodeOffsets, in: artifact.parts)
            let known = Set(ProjectDemonstrationTargets.partSolids(in: artifact.parts).keys)
            let missing = (shown.explodeOffsets ?? [:]).keys.filter { !known.contains($0) }.sorted()
            if !missing.isEmpty { unmapped["demonstrationExplode"] = missing }
            if !solidOffsets.isEmpty { applied.insert("demonstration") }
        }
        var selectedSolids = Set<Int>(), selectedFeatures: [CADFeatureID] = []
        if let view, view.hasSelection, !omit.contains("selection") {
            applied.insert("selection")
            if matches {
                selectedSolids = Set(view.parts.map(\.solidIndex)).intersection(allSolids)
                selectedFeatures = view.features.map(\.id).filter { allSolids.contains($0.solidIndex) }
            } else {
                let mapped = solids(ofParts: view.parts.map(\.partID), in: artifact)
                selectedSolids = mapped.solids
                if !mapped.unmapped.isEmpty { unmapped["selectedParts"] = mapped.unmapped }
                if !view.features.isEmpty { unmapped["features"] = view.features.map(\.id.id) }
            }
        }
        if recordedCamera != nil { applied.insert("camera") }
        if recordedSection != nil { applied.insert("section") }
        let grid = view?.viewport?.grid == true && !omit.contains("grid")
        if grid { applied.insert("grid") }
        var colors = renderColors(for: artifact)
        if source != nil, let view {
            // The colors the user saw, without those staged on the artifact.
            colors = PartColorState.solidColors(in: artifact.parts,
                overrides: (version(shownIn: view)?.partColors ?? [:]).merging(view.colorOverrides ?? [:]) { $1 })
        }
        var metadata: [String: Any] = ["artifactID": artifact.id, "view": preset, "projection": projection.rawValue,
                                       "display": display.rawValue, "width": width, "height": height,
                                       "zoom": camera.zoom, "customCamera": camera.isCustom,
                                       "source": source ?? "LAD offscreen renderer"]
        metadata["cameraParameters"] = arguments.filter {
            ["yawDegrees", "elevationDegrees", "rollDegrees", "cameraPosition", "cameraTarget", "zoom"].contains($0.key)
        }
        if printLayout { metadata["printLayout"] = true }
        else if asBuilt { metadata["asBuilt"] = true }
        else if let pose = preview.assemblyPose { metadata["jointPositions"] = pose.positions }
        if !highlight.isEmpty {
            metadata["highlight"] = highlight.groups.map { group -> [String: Any] in
                var item: [String: Any] = ["solidIndices": group.solids.sorted(), "features": group.features.map(\.id)]
                if let label = group.label { item["label"] = label }
                return item
            }
        }
        if !highlight.dimensions.isEmpty {
            metadata["dimensions"] = highlight.dimensions.map { ["shows": $0.text, "solidIndices": [$0.fromSolid, $0.toSolid]] as [String: Any] }
        }
        if !highlightUnmapped.isEmpty { metadata["highlightUnmapped"] = highlightUnmapped }
        if !ghosted.isEmpty { metadata["ghostedSolidIndices"] = ghosted.sorted() }
        if let shownStep, let scene {
            var report: [String: Any] = ["step": shownStep.step, "progress": shownStep.progress, "applied": demonstrated.sorted()]
            if let id = shownStep.id { report["id"] = id }
            if let caption = scene.frame.caption { report["caption"] = caption }
            metadata["demonstration"] = report
        }
        if let view {
            var report: [String: Any] = ["id": view.id.uuidString, "revisionID": view.revisionID.uuidString,
                                         "capturedAt": view.capturedAt.agentText,
                                         "applied": applied.sorted()]
            if let shown = view.demonstration {
                var demonstration: [String: Any] = ["responseMessageID": shown.responseMessageID.uuidString, "step": shown.step]
                if let id = shown.demonstrationID { demonstration["id"] = id }
                report["demonstration"] = demonstration
            }
            if !unmapped.isEmpty { report["unmapped"] = unmapped }
            metadata["requestView"] = report
        }
        if !solidOffsets.isEmpty {
            metadata["explodedSolidIndices"] = solidOffsets.keys.sorted()
            preview.assemblyPose = AssemblyPose(positions: preview.assemblyPose?.positions ?? [:],
                solidTransforms: ProjectDemonstrationTargets.exploding(preview.assemblyPose?.solidTransforms ?? [:], by: solidOffsets))
        }
        return RenderSetup(preview: preview, preset: preset, projection: projection, display: display, hidden: hidden,
            colors: colors, width: width, height: height, camera: camera, sectionPlane: sectionPlane, grid: grid,
            selectedSolids: selectedSolids, selectedFeatures: selectedFeatures, highlight: highlight, ghosted: ghosted,
            fitsVisibleParts: recordedCamera == nil && !demonstrated.contains("camera"), pixelsPerPoint: pixelsPerPoint,
            artifact: artifact, metadata: metadata)
    }

    // MARK: Demonstrations

    /// Validates and resolves a demonstration against the artifact's geometry
    /// and stages it there under `id`, replacing the one staged with the same
    /// ID in its place or adding it after the others. This is the only point a
    /// demonstration is validated; saved demonstrations are trusted. Any flaw
    /// rejects the whole call and leaves the staged demonstrations as they
    /// were: a pose the assembly cannot reach, at a step or on the way to one,
    /// a target LAD cannot find on the artifact, a title another staged one
    /// has, or no room for another.
    private func stageDemonstration(id: String?, title: String, steps rawSteps: [Any], artifact: Artifact) async throws
        -> CADAgentToolResult {
        try Self.checkRoom(for: id, title: title, among: artifact.demonstrations)
        let preview = artifact.preview!
        var specs = [ProjectDemonstrationStepSpec](), applied = [[String]]()
        for (index, raw) in rawSteps.enumerated() {
            do {
                let step = try demonstrationStep(raw, artifact: artifact, preview: preview)
                specs.append(step.spec); applied.append(step.applied)
            } catch let error as LADError { throw LADError.message("steps[\(index)]: \(error.localizedDescription)") }
        }
        let parts = artifact.parts, motion = preview.assemblyMotion, initialPose = preview.assemblyPose
        // The version is known only when a response commits; it is set then.
        var version = ProjectDemonstrationVersion(revisionID: UUID(), parts: parts, preview: preview, pose: initialPose)
        if initialPose == nil, let motion {
            version.jointPositions = Dictionary(motion.joints.map { ($0.id, $0.position) }, uniquingKeysWith: { first, _ in first })
        }
        let resolving = Task.detached(priority: .userInitiated) { [version] () throws -> (ProjectDemonstration, [AssemblyPose?]) in
            var solved = [Int: AssemblyPose]()
            var posing = specs.indices.filter { specs[$0].jointPositions != nil }.makeIterator()
            let demonstration = try ProjectDemonstration.resolve(title: title, steps: specs, version: version) { positions, requested, driving in
                guard let step = posing.next(), let motion else {
                    return AssemblyPose(positions: positions.merging(requested) { $1 }, solidTransforms: version.solidTransforms)
                }
                let pose = try motion.move(parts: parts, from: positions, to: requested, driving: driving)
                solved[step] = pose
                return pose
            }
            // Playback solves each moment's eased pose without a driving
            // joint; every pose it can ask for must solve.
            if let motion {
                for sample in demonstration.poseSamples(entry: version.jointPositions) {
                    do {
                        _ = try motion.solve(parts: parts, positions: sample.jointPositions)
                    } catch let error as LADError {
                        throw LADError.message(sample.unreachable(error.localizedDescription))
                    }
                }
            }
            var poses = [AssemblyPose?](), current = initialPose
            if demonstration.scripts(.pose), current == nil, let motion {
                current = try motion.solve(parts: parts, positions: version.jointPositions)
            }
            for index in demonstration.steps.indices {
                if let pose = solved[index] { current = pose }
                poses.append(demonstration.scripts(.pose) ? current : nil)
            }
            return (demonstration, poses)
        }
        var (demonstration, poses) = try await withTaskCancellationHandler(operation: { try await resolving.value },
                                                                          onCancel: { resolving.cancel() })
        try checkCancellation()
        demonstration.id = id
        if demonstration.scripts(.dimensions) {
            // Each step's dimensions are measured at the pose it shows.
            let requests = ProjectDemonstration.dimensionRequests(specs)
            var cache = [DimensionKey: ProjectDemonstrationDimension]()
            for index in demonstration.steps.indices {
                let transforms = poses[index]?.solidTransforms ?? initialPose?.solidTransforms ?? [:]
                var measured = [ProjectDemonstrationDimension]()
                for request in requests[index] {
                    do { measured.append(try await measure(request, preview: preview, transforms: transforms, cache: &cache)) }
                    catch let error as LADError { throw LADError.message("steps[\(index)]: \(error.localizedDescription)") }
                }
                demonstration.steps[index].dimensions = measured
            }
            try demonstration.validate()
        }
        let encoding = Task.detached(priority: .userInitiated) { [demonstration] in try ProjectPackage.encodedBytes(demonstration) }
        let staged = StagedDemonstration(demonstration: demonstration, poses: poses, encodedBytes: try await encoding.value)
        try checkCancellation()
        try Self.checkSize(of: staged, among: artifacts[artifact.id]?.demonstrations ?? [])

        // One frame per step as it arrives, through the real renderer.
        let tile = CADAgentContactSheet.tileSize(count: demonstration.steps.count)
        var frames = [(png: Data, label: String)]()
        var sectionOverlaps = [Int: Any]()
        for (index, step) in demonstration.steps.enumerated() {
            let scene = try await demonstrationScene(staged, step: index, progress: 1, artifact: artifact)
            let captured = try await CADAgentRenderer.renderWithMetadata(preview: scene.exploded, display: .edges,
                hiddenSolids: scene.hiddenSolids ?? [], solidColors: renderColors(for: artifact), width: tile.width,
                height: tile.height, camera: scene.camera ?? CADAgentCamera(), sectionPlane: scene.section,
                agentHighlight: scene.highlight, ghostedSolids: scene.ghostedSolids, fitsVisibleParts: false)
            try checkCancellation()
            sectionOverlaps[index] = captured.metadata["sectionOverlaps"]
            frames.append((captured.png, "Step \(index)" + (step.caption.map { " · " + $0 } ?? "")))
        }
        let composing = Task.detached(priority: .userInitiated) { [composeSheet, frames] in try composeSheet(frames, tile.width, tile.height) }
        let sheet = try await withTaskCancellationHandler(operation: { try await composing.value }, onCancel: { composing.cancel() })
        try checkCancellation()
        // Another call may have staged meanwhile; the list stays within its limits.
        var list = artifacts[artifact.id]?.demonstrations ?? []
        try Self.checkRoom(for: id, title: demonstration.title, among: list)
        try Self.checkSize(of: staged, among: list)
        let url = try workspace.write(sheet, path: "renders/demonstration-\(UUID().uuidString).png")
        if let index = list.firstIndex(where: { $0.demonstration.id == id }) { list[index] = staged } else { list.append(staged) }
        artifacts[artifact.id]?.demonstrations = list

        let starts = demonstration.stepStartTimes
        let reports = demonstration.steps.enumerated().map { index, step -> [String: Any] in
            var report: [String: Any] = ["step": index, "start": starts[index], "transition": step.transition,
                                         "hold": step.hold, "applied": applied[index]]
            if let caption = step.caption { report["caption"] = caption }
            if let positions = step.jointPositions { report["jointPositions"] = positions }
            if let overlaps = sectionOverlaps[index] { report["sectionOverlaps"] = overlaps }
            if let dimensions = step.dimensions, !dimensions.isEmpty {
                report["dimensions"] = dimensions.map { dimension -> [String: Any] in
                    let ends = [dimension.from, dimension.to].map { $0.feature?.id.id ?? $0.part?.partID ?? "" }
                    var item: [String: Any] = ["value": dimension.value, "unit": "mm", "between": ends, "shows": dimension.text]
                    if let label = dimension.label { item["label"] = label }
                    return item
                }
            }
            return report
        }
        var metadata: [String: Any] = [
            "artifactID": artifact.id, "staged": true, "title": demonstration.title, "stepCount": demonstration.steps.count,
            "duration": demonstration.duration, "scriptedAspects": demonstration.scriptedAspects.map(\.rawValue),
            "steps": reports, "demonstrations": Self.stagedList(list),
            "contactSheet": "One frame per step as it arrives, in step order, labelled with its step index and caption. Aspects no step scripts show LAD's defaults here and stay the user's in the viewport.",
            "nextStep": "Staged on this artifact only, with the demonstrations listed. A lad_demonstrate call with the same id replaces this one in place, an empty steps list removes it, and another id adds one, up to \(ProjectDemonstration.maximumPerResponse) with different titles. A successful answer saves the demonstrations staged on current; a design response saves only those staged on the artifact whose artifactID it delivers, not on another build of the same program. The user starts each from the response."]
        if let id { metadata["id"] = id }
        return try imageResult(url, metadata: metadata)
    }

    /// lad_demonstrate's optional id; nil names the default demonstration.
    private func demonstrationID(_ values: [String: Any]) throws -> String? {
        guard let raw = values["id"] else { return nil }
        guard let id = raw as? String, ProjectDemonstration.isValidID(id) else {
            throw LADError.message("A demonstration's id is 1 to \(ProjectDemonstration.maximumIDLength) letters, digits, hyphens or underscores; omit it for the default demonstration.")
        }
        return id
    }

    /// Rejects staging a demonstration under `id` that would leave a response
    /// with more demonstrations than it holds or two with the same title.
    private static func checkRoom(for id: String?, title: String, among staged: [StagedDemonstration]) throws {
        let others = staged.filter { $0.demonstration.id != id }
        guard others.count < ProjectDemonstration.maximumPerResponse else {
            throw LADError.message("A response holds at most \(ProjectDemonstration.maximumPerResponse) demonstrations, and this artifact has \(others.count) staged: \(describe(others)). Replace one by passing its id, or remove one with an empty steps list.")
        }
        if let same = others.first(where: { ProjectDemonstration.titlesMatch($0.demonstration.title, title) }) {
            throw LADError.message("The staged demonstration \(describe([same])) already has this title; give each demonstration its own title, or pass its id to replace it.")
        }
    }

    /// Rejects a demonstration too large to save with the others in one response.
    private static func checkSize(of staged: StagedDemonstration, among list: [StagedDemonstration]) throws {
        let others = list.filter { $0.demonstration.id != staged.demonstration.id }
        let maximum = ProjectDemonstration.maximumEncodedBytesPerResponse
        guard staged.encodedBytes > maximum - others.reduce(0, { $0 + $1.encodedBytes }) else { return }
        func megabytes(_ bytes: Int) -> String { String(format: "%.1f MB", Double(bytes) / 1_000_000) }
        var message = "This demonstration takes \(megabytes(staged.encodedBytes)) to save, and a response's demonstrations can take \(megabytes(maximum)) together."
        if !others.isEmpty {
            message += " Also staged: " + others.map { describe([$0]) + ", \(megabytes($0.encodedBytes))" }.joined(separator: "; ") + "."
        }
        throw LADError.message(message + " Every step saves each part it displaces, hides, ghosts or highlights, including those a folder names and those carried forward from the step before. Use fewer steps or fewer such parts"
            + (others.isEmpty ? "." : ", or remove a staged demonstration with an empty steps list."))
    }

    /// Staged demonstrations by ID and title, for messages.
    private static func describe(_ staged: [StagedDemonstration]) -> String {
        staged.map { ($0.demonstration.id.map { "id ‘\($0)’" } ?? "the default one") + " “\($0.demonstration.title)”" }
            .joined(separator: ", ")
    }

    /// The demonstrations staged on an artifact, in order, for results.
    private static func stagedList(_ staged: [StagedDemonstration]) -> [[String: Any]] {
        staged.map { staged in
            let demonstration = staged.demonstration
            var item: [String: Any] = ["title": demonstration.title, "stepCount": demonstration.steps.count,
                                       "duration": demonstration.duration]
            if let id = demonstration.id { item["id"] = id }
            return item
        }
    }

    // MARK: Response images

    /// Attaches the workspace image at `path` under `title`, replacing the
    /// image attached under that title, or removes that image when `path` is
    /// nil. The image is kept as a response attachment the user sees.
    private func attachImage(title: String, path: String?) async throws -> CADAgentToolResult {
        func attached() -> Int? { attachedImages.firstIndex { ProjectDemonstration.titlesMatch($0.title, title) } }
        guard let path else {
            let index = attached()
            if let index {
                let removed = attachedImages.remove(at: index).image
                try? library?.reserveFiles([:], [removed.sha256])
            }
            return try result(["title": title, "attached": false, "removed": index != nil,
                               "images": attachedImages.map(\.title)])
        }
        let workspace = self.workspace
        let reading = Task.detached(priority: .userInitiated) { () throws -> SourceAttachment in
            let data = try workspace.read(path, maximumBytes: SourceImport.maximumImageFileBytes)
            do { return try SourceImport.imageAttachment(data: data, path: try workspace.url(path).path) }
            catch { throw LADError.message("The file is not a readable image: \(error.localizedDescription)") }
        }
        var image = try await withTaskCancellationHandler(operation: { try await reading.value }, onCancel: { reading.cancel() })
        try checkCancellation()
        image.name = Self.imageName(title: title, extension: image.fileExtension)
        guard image.name.utf8.count <= SourceImport.maximumNameBytes else {
            throw LADError.message("The image title is too long; use a shorter one.")
        }
        // Another call may have changed the attached images during the read.
        let index = attached()
        let others = attachedImages.enumerated().filter { $0.offset != index }.map(\.element)
        if let same = others.first(where: { $0.image.sha256 == image.sha256 }) {
            throw LADError.message("This image is already attached as “\(same.title)”.")
        }
        guard others.count < SourceImport.maximumImages else {
            throw LADError.message("A response holds at most \(SourceImport.maximumImages) images, and these are attached: "
                + others.map { "“\($0.title)”" }.joined(separator: ", ")
                + ". Attach under one of their titles to replace it, or pass a title without a path to remove that image.")
        }
        guard image.byteCount <= SourceImport.maximumImageTotalBytes - others.reduce(0, { $0 + $1.image.byteCount }) else {
            throw LADError.message("A response's images total at most \(SourceImport.maximumImageTotalBytes / 1_048_576) MiB; attach a smaller image or remove one.")
        }
        try library?.reserveFiles([image.sha256: image.byteCount], index.map { [attachedImages[$0].image.sha256] } ?? [])
        if let index { attachedImages[index] = (title, image) } else { attachedImages.append((title, image)) }
        return try result(["title": title, "attached": true, "replaced": index != nil, "byteCount": image.byteCount,
                           "images": attachedImages.map(\.title),
                           "nextStep": "Attached to your response, in the order listed. A successful final response saves these images; an unsupported response saves none."])
    }

    // MARK: Library

    private func currentLibrary() throws -> (connection: ProjectLibraryConnection, library: ProjectLibrary) {
        guard let library else { throw LADError.message("The design's library is unavailable to this task.") }
        return (library, try library.library())
    }

    /// Edits a copy of the live library and publishes it only when the edit
    /// succeeds, so a failed call changes nothing.
    private func editLibrary(_ edit: (inout ProjectLibrary) throws -> [String: Any]) throws -> CADAgentToolResult {
        var (connection, library) = try currentLibrary()
        let original = library
        var metadata = try edit(&library)
        if library != original { try connection.update(library) }
        metadata["documentCount"] = library.documentCount
        metadata["nextStep"] = "The change is in the design's library now, where the user sees it."
        return try result(metadata)
    }

    private func libraryEntry(_ item: ProjectLibraryItem, in library: ProjectLibrary) -> [String: Any] {
        var entry: [String: Any] = ["path": library.path(of: item.id) ?? item.name, "kind": item.isFolder ? "folder" : "document",
                                    "modifiedAt": item.modifiedAt.agentText, "addedBy": item.addedBy.rawValue]
        if !item.isFolder { entry["byteCount"] = item.byteCount; entry["sha256"] = item.sha256 }
        return entry
    }

    /// Lists the library, or one folder of it, depth first in name order. A
    /// document's path copies that document into the workspace for reading.
    private func libraryContents(at path: String?) async throws -> CADAgentToolResult {
        let library = try currentLibrary().library
        let item = try path.map { path in
            guard let item = try library.item(atPath: path) else { throw LADError.message("The library has no item at “\(path)”.") }
            return item
        }
        if let item, let data = item.data, let sha256 = item.sha256 {
            let workspace = self.workspace, name = item.name
            let staging = Task.detached(priority: .userInitiated) {
                try workspace.write(data, path: "context/library/\(sha256)/\(ProjectLibraryPolicy.fileName(name))")
            }
            let url = try await withTaskCancellationHandler(operation: { try await staging.value }, onCancel: { staging.cancel() })
            try checkCancellation()
            var entry = libraryEntry(item, in: library)
            entry["readPath"] = url.path
            return try result(entry)
        }
        // One level at a time keeps a large library's listing small.
        let entries = library.children(of: item?.id).map { child in
            var entry = libraryEntry(child, in: library)
            if child.isFolder { entry["documentsInside"] = library.documentCount(inside: child.id) }
            return entry
        }
        return try result(["path": item.flatMap { library.path(of: $0.id) } ?? "", "items": entries,
                           "documentCount": library.documentCount, "folderCount": library.folderCount,
                           "nextStep": entries.isEmpty ? "" : "Pass a folder's path to lad_library to list it, or a document's path to copy it into the task workspace, then read the copy."])
    }

    private func addLibraryDocument(from path: String, to libraryPath: String, replacing: Bool) async throws -> CADAgentToolResult {
        let components = try ProjectLibrary.pathComponents(libraryPath)
        try ProjectLibraryPolicy.validateDocumentName(components.last!)
        _ = try currentLibrary()
        let workspace = self.workspace
        let name = components.last!
        // Checking and hashing a large document happens off the main actor.
        let reading = Task.detached(priority: .userInitiated) {
            try ProjectLibraryDocument(name: name, data: workspace.read(path, maximumBytes: ProjectLibrary.maximumDocumentBytes))
        }
        let document = try await withTaskCancellationHandler(operation: { try await reading.value }, onCancel: { reading.cancel() })
        try checkCancellation()
        return try editLibrary { library in
            let folder = try library.folder(atPath: Array(components.dropLast()), creatingFor: .agent)
            let replaced = library.child(named: name, in: folder) != nil
            let id = try library.addDocument(document, in: folder, by: .agent, replacing: replacing)
            if !addedLibraryDocuments.contains(id) { addedLibraryDocuments.append(id) }
            return ["path": library.path(of: id) ?? libraryPath, "replaced": replaced, "byteCount": document.data.count]
        }
    }

    /// The title and the image's extension make its saved name, which must
    /// keep that extension.
    private func imageTitle(_ values: [String: Any]) throws -> String {
        let title = (values["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty, title.count <= Self.maximumImageTitleLength, ProjectDemonstration.isOneLine(title) else {
            throw LADError.message("An attached image needs a one-line title of at most \(Self.maximumImageTitleLength) characters.")
        }
        guard (Self.imageName(title: title, extension: "png") as NSString).pathExtension == "png" else {
            throw LADError.message("An image title can't end with “/”, and what follows its last “/” can't be only dots.")
        }
        return title
    }

    private static func imageName(title: String, extension ext: String) -> String { title + "." + ext }

    nonisolated static func imageTitle(of image: SourceAttachment) -> String {
        String(image.name.dropLast(image.fileExtension.count + 1))
    }

    /// One staged step as the agent wrote it: validated, with cameras and
    /// section planes resolved and highlighted targets recorded with their
    /// part IDs and anchors. Part and folder IDs are checked when resolved.
    private func demonstrationStep(_ raw: Any, artifact: Artifact, preview: PreviewMesh) throws
        -> (spec: ProjectDemonstrationStepSpec, applied: [String]) {
        guard let values = raw as? [String: Any] else { throw LADError.message("Each step must be an object.") }
        try allowed(values, ["camera", "section", "jointPositions", "drivingJoint", "hide", "showOnly", "ghost", "explode",
                             "highlight", "dimensions", "caption", "transition", "hold"])
        var spec = ProjectDemonstrationStepSpec()
        if let raw = values["camera"] {
            guard let camera = raw as? [String: Any] else { throw LADError.message("A step's camera must be an object of lad_render camera arguments.") }
            try allowed(camera, ["view", "yawDegrees", "elevationDegrees", "rollDegrees", "cameraPosition", "cameraTarget", "zoom"])
            let preset = try string("view", camera) ?? "isometric"
            guard ["isometric", "front", "back", "top", "bottom", "left", "right"].contains(preset) else {
                throw LADError.message("A step's camera view is isometric, front, back, top, bottom, left or right.")
            }
            // Resolved with the step, for the parts it shows.
            spec.camera = ProjectDemonstrationCameraRequest(view: preset, camera: try renderCamera(camera))
        }
        if let raw = values["section"] {
            if let text = raw as? String {
                guard text == "off" else { throw LADError.message("A step's section is a plane {point, normal} or \"off\".") }
                spec.section = .off
            } else if let plane = try renderSectionPlane(["sectionPlane": raw]) {
                spec.section = .plane(ProjectRequestSection(plane))
            }
        }
        if let positions = try renderJointPositions(values) {
            guard let motion = preview.assemblyMotion else { throw LADError.message("The design has no assembly joints to position.") }
            for id in positions.keys.sorted() {
                guard motion.joints.contains(where: { $0.id == id && $0.isMovable }) else {
                    throw LADError.message("‘\(id)’ is not a movable joint of this design.")
                }
                try motion.requireIndependent(id)
            }
            spec.jointPositions = positions
        }
        if let driving = try string("drivingJoint", values) {
            guard spec.jointPositions?[driving] != nil else {
                throw LADError.message("The drivingJoint must name a joint supplied in the step's jointPositions.")
            }
            spec.drivingJoint = driving
        }
        spec.hide = try strings("hide", values)
        spec.showOnly = try strings("showOnly", values)
        spec.ghost = try strings("ghost", values)
        if let raw = values["explode"] {
            guard let list = raw as? [Any], list.count <= 64 else {
                throw LADError.message("explode must be a list of at most 64 groups of parts and offsets.")
            }
            spec.explode = try list.map { item in
                guard let group = item as? [String: Any], let offset = group["offset"] as? [Any], offset.count == 3,
                      let numbers = offset as? [NSNumber], numbers.allSatisfy({ CFGetTypeID($0) != CFBooleanGetTypeID() &&
                          $0.doubleValue.isFinite && abs($0.doubleValue) <= CameraRig.maximumCoordinate }) else {
                    throw LADError.message("Each explode group is {parts, offset} with an [x, y, z] offset in millimetres.")
                }
                try allowed(group, ["parts", "offset"])
                guard let ids = try strings("parts", group), !ids.isEmpty else {
                    throw LADError.message("Each explode group lists the parts it moves.")
                }
                return ProjectDemonstrationExplode(parts: ids, offset: numbers.map(\.doubleValue))
            }
        }
        if let raw = values["highlight"] {
            spec.highlight = try highlightGroups(raw, artifact: artifact, preview: preview, strict: true).groups
        }
        if let raw = values["dimensions"] { spec.dimensions = try dimensionRequests(raw, artifact: artifact, preview: preview) }
        if let raw = values["caption"] {
            guard let caption = raw as? String else { throw LADError.message("A step's caption must be plain text.") }
            spec.caption = caption
        }
        func seconds(_ key: String) throws -> Double? {
            guard let raw = values[key] else { return nil }
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite else {
                throw LADError.message("A step's \(key) must be a number of seconds.")
            }
            return number.doubleValue
        }
        spec.transition = try seconds("transition")
        spec.hold = try seconds("hold")
        var applied = [ProjectDemonstrationAspect]()
        if spec.camera != nil { applied.append(.camera) }
        if spec.section != nil { applied.append(.section) }
        if spec.jointPositions != nil { applied.append(.pose) }
        if spec.explode != nil { applied.append(.explode) }
        if spec.setsVisibility { applied.append(.visibility) }
        if spec.highlight != nil { applied.append(.highlight) }
        if spec.dimensions != nil { applied.append(.dimensions) }
        return (spec, applied.map(\.rawValue))
    }

    /// Dimensions as lad_demonstrate takes them: a label and two ends, each a
    /// single-solid part's stable ID or a native feature, recorded like a
    /// request's selection. LAD measures them; nothing here is a value.
    private func dimensionRequests(_ raw: Any, artifact: Artifact, preview: PreviewMesh) throws
        -> [ProjectDemonstrationDimension.Request] {
        let maximum = ProjectDemonstrationDimension.maximumPerStep
        guard let list = raw as? [Any], list.count <= maximum else {
            throw LADError.message("dimensions must be a list of at most \(maximum) dimensions.")
        }
        let owners = ProjectDemonstrationTargets.partSolids(in: artifact.parts)
        let invalidEnd = LADError.message("A dimension end is a stable part ID or a native feature {kind, solidIndex, localIndex} from lad_inspect or lad_pick.")
        return try list.map { item in
            guard let values = item as? [String: Any] else { throw LADError.message("Each dimension must be an object.") }
            try allowed(values, ["label", "between"])
            var label: String?
            if let raw = values["label"] {
                let maximum = ProjectDemonstrationHighlightGroup.maximumLabelLength
                guard let text = raw as? String, !text.isEmpty, text.count <= maximum, ProjectDemonstration.isOneLine(text) else {
                    throw LADError.message("A dimension label must be one line of at most \(maximum) characters.")
                }
                label = text
            }
            guard let between = values["between"] as? [Any], between.count == 2 else {
                throw LADError.message("A dimension lists the two ends it measures between.")
            }
            let ends = try between.map { raw -> ProjectDemonstrationDimension.End in
                var solids = Set<Int>(), features = [CADFeatureID]()
                if let id = raw as? String {
                    guard let owned = owners[id], owned.count == 1 else {
                        throw LADError.message("‘\(id)’ is not a part of this design made of one solid; measure to one of its features instead.")
                    }
                    solids = [owned[0]]
                } else if let object = raw as? [String: Any] {
                    try allowed(object, ["kind", "solidIndex", "localIndex"])
                    guard let id = try? JSONDecoder().decode(CADFeatureID.self, from: JSONSerialization.data(withJSONObject: object)) else {
                        throw invalidEnd
                    }
                    guard (0..<preview.solids).contains(id.solidIndex), preview.topology?.contains(id) == true else {
                        throw LADError.message("‘\(id.id)’ is not a feature of this artifact.")
                    }
                    features = [id]
                } else { throw invalidEnd }
                let recorded = ProjectRequestView.capture(revisionID: UUID(), preview: preview, nodes: artifact.parts,
                    selectedSolids: solids, selectedNodeIDs: [], selectedFeatures: features, assemblyPose: preview.assemblyPose)
                guard let end = recorded.parts.first.map({ ProjectDemonstrationDimension.End(part: $0) })
                        ?? recorded.features.first.map({ ProjectDemonstrationDimension.End(feature: $0) }) else { throw invalidEnd }
                return end
            }
            guard ends[0] != ends[1] else { throw LADError.message("A dimension measures between two different ends.") }
            return ProjectDemonstrationDimension.Request(label: label, from: ends[0], to: ends[1])
        }
    }

    private struct DimensionKey: Hashable {
        var features: [CADFeatureID]
        var solids: [Int]
        var transforms: [AssemblySolidTransform]
    }

    /// Measures a dimension with LAD's measurement code at a pose: the exact
    /// minimum distance between its ends and the closest points, kept in each
    /// end's solid coordinates.
    private func measure(_ request: ProjectDemonstrationDimension.Request, preview: PreviewMesh,
                         transforms: [Int: [Double]], cache: inout [DimensionKey: ProjectDemonstrationDimension])
        async throws -> ProjectDemonstrationDimension {
        var ends = [request.from, request.to]
        // The measurement lists features before parts, and parts by solid
        // index; its closest points follow that order.
        let order = ends.indices.filter { ends[$0].feature != nil }
            + ends.indices.filter { ends[$0].part != nil }.sorted { ends[$0].part!.solidIndex < ends[$1].part!.solidIndex }
        let features = order.compactMap { ends[$0].feature?.id }, solids = order.compactMap { ends[$0].part?.solidIndex }
        let owners = Set(ends.compactMap(\.solidIndex))
        let key = DimensionKey(features: features, solids: solids,
                               transforms: AssemblySolidTransform.records(transforms.filter { owners.contains($0.key) }))
        if var cached = cache[key] {
            cached.label = request.label
            return cached
        }
        let report = try await engine.measure(preview, features: features, solids: Set(solids), solidTransforms: transforms,
                                              python: python, threads: threads)
        try checkCancellation()
        guard let value = report.metrics.first(where: { $0.id == "pair:distance" })?.values.first, value.isFinite, value >= 0,
              let points = report.closestPoints, points.count == 2 else {
            throw LADError.message("LAD could not measure the distance between these ends.")
        }
        for (position, index) in order.enumerated() {
            let solid = ends[index].solidIndex ?? 0
            ends[index].point = transforms[solid].map { Self.unposed(points[position], by: $0) } ?? points[position]
        }
        let dimension = ProjectDemonstrationDimension(label: request.label, from: ends[0], to: ends[1], value: value)
        cache[key] = dimension
        return dimension
    }

    /// A posed point in its solid's built coordinates, undoing a row-major rigid transform.
    private static func unposed(_ point: [Double], by matrix: [Double]) -> [Double] {
        guard point.count == 3, matrix.count == 16 else { return point }
        let delta = [point[0] - matrix[3], point[1] - matrix[7], point[2] - matrix[11]]
        return (0..<3).map { column in (0..<3).reduce(0) { $0 + matrix[$1 * 4 + column] * delta[$1] } }
    }

    /// Highlight groups as lad_demonstrate and lad_render take them, recorded
    /// like a request's selection. lad_render leaves out and reports unknown
    /// parts and features and drops a group left with nothing; a
    /// demonstration is `strict` and rejects them.
    private func highlightGroups(_ raw: Any, artifact: Artifact, preview: PreviewMesh, strict: Bool = false) throws
        -> (groups: [ProjectDemonstrationHighlightGroup], unmapped: [String: [String]]) {
        guard let list = raw as? [Any], list.count <= 64 else {
            throw LADError.message("highlight must be a list of at most 64 groups of parts and features.")
        }
        let known = Set(artifact.parts.flatMap(\.flattened).map(\.id))
        var groups = [ProjectDemonstrationHighlightGroup](), missingParts = [String](), missingFeatures = [String]()
        for (number, item) in list.enumerated() {
            guard let values = item as? [String: Any] else { throw LADError.message("Each highlight group must be an object.") }
            try allowed(values, ["label", "parts", "features"])
            var label: String?
            if let raw = values["label"] {
                let maximum = ProjectDemonstrationHighlightGroup.maximumLabelLength
                guard let text = raw as? String, !text.isEmpty, text.count <= maximum, ProjectDemonstration.isOneLine(text) else {
                    throw LADError.message("A highlight label must be one line of at most \(maximum) characters.")
                }
                label = text
            }
            let ids = try strings("parts", values) ?? []
            missingParts += ids.filter { !known.contains($0) }
            if strict {
                for id in ids where ProjectDemonstrationTargets.parts([id], in: artifact.parts).isEmpty {
                    throw LADError.message("‘\(id)’ in highlight[\(number)] " + (known.contains(id)
                        ? "is a part or folder without geometry." : "is not a part or folder of this design."))
                }
            }
            let solids = ProjectDemonstrationTargets.solids(ofParts: ProjectDemonstrationTargets.parts(ids, in: artifact.parts),
                                                            in: artifact.parts)
            var features = [CADFeatureID]()
            if let raw = values["features"] {
                guard let entries = raw as? [Any], entries.count <= 256 else {
                    throw LADError.message("A highlight group lists at most 256 features.")
                }
                let decoded: [CADFeatureID]
                do { decoded = try JSONDecoder().decode([CADFeatureID].self, from: JSONSerialization.data(withJSONObject: entries)) }
                catch { throw LADError.message("Each highlighted feature is {kind, solidIndex, localIndex} from lad_inspect.") }
                for id in decoded {
                    if (0..<preview.solids).contains(id.solidIndex), preview.topology?.contains(id) == true { features.append(id) }
                    else if strict { throw LADError.message("‘\(id.id)’ in highlight[\(number)] is not a feature of this artifact.") }
                    else { missingFeatures.append(id.id) }
                }
            }
            let recorded = ProjectRequestView.capture(revisionID: UUID(), preview: preview, nodes: artifact.parts,
                selectedSolids: solids, selectedNodeIDs: [], selectedFeatures: features, assemblyPose: preview.assemblyPose)
            guard !recorded.parts.isEmpty || !recorded.features.isEmpty else {
                if strict { throw LADError.message("highlight[\(number)] names no part or feature to highlight.") }
                continue
            }
            groups.append(ProjectDemonstrationHighlightGroup(label: label, parts: recorded.parts, features: recorded.features))
        }
        var unmapped = [String: [String]]()
        if !missingParts.isEmpty { unmapped["highlightParts"] = missingParts }
        if !missingFeatures.isEmpty { unmapped["highlightFeatures"] = missingFeatures }
        return (groups, unmapped)
    }

    /// What a staged step shows `progress` of the way through its
    /// transition, in the artifact's solids. The first step eases in from the
    /// fitted isometric view and the artifact's own pose.
    private struct DemonstrationScene {
        var frame: ProjectDemonstrationFrame
        /// The artifact's preview at the frame's pose.
        var preview: PreviewMesh
        var camera: CADAgentCamera?
        var section: CADSectionPlane?
        /// Nil while visibility is not scripted.
        var hiddenSolids: Set<Int>?
        var ghostedSolids: Set<Int>
        var highlight: CADAgentHighlight
        /// Explode offsets by solid, applied after the pose.
        var solidOffsets: [Int: SIMD3<Double>] = [:]

        /// The preview drawn: its pose displaced by the explode.
        var exploded: PreviewMesh {
            guard !solidOffsets.isEmpty else { return preview }
            var shown = preview
            shown.assemblyPose = AssemblyPose(positions: preview.assemblyPose?.positions ?? [:],
                solidTransforms: ProjectDemonstrationTargets.exploding(preview.assemblyPose?.solidTransforms ?? [:], by: solidOffsets))
            return shown
        }
    }

    private func demonstrationScene(_ staged: StagedDemonstration, step index: Int, progress: Double,
                                    artifact: Artifact) async throws -> DemonstrationScene {
        let demonstration = staged.demonstration, step = demonstration.steps[index]
        var preview = artifact.preview!
        // The frame playback shows at the same moment, from the fitted view.
        let shown = preview.bounds(at: preview.assemblyPose)
        var camera = ProjectDemonstrationCamera.fittedIsometric(bounds: shown)?.rig()
        camera?.adoptBounds(shown)
        let entry = ProjectDemonstrationEntry(camera: camera, jointPositions: preview.assemblyPose?.positions ?? [:])
        let frame = demonstration.frame(at: demonstration.moment(ofStep: index, transitionProgress: progress), entry: entry,
                                        bounds: preview.bounds)
        if let pose = staged.poses[index] {
            preview.assemblyPose = pose
            if let positions = frame.jointPositions, positions != step.jointPositions, let motion = preview.assemblyMotion {
                let parts = artifact.parts
                let solving = Task.detached(priority: .userInitiated) { try motion.solve(parts: parts, positions: positions) }
                if let eased = try? await withTaskCancellationHandler(operation: { try await solving.value },
                                                                      onCancel: { solving.cancel() }) {
                    preview.assemblyPose = eased
                }
                try checkCancellation()
            }
        }
        let nodes = artifact.parts
        let highlight = ProjectDemonstrationTargets.highlight(frame.highlight, dimensions: frame.dimensions, nodes: nodes,
                                                              topology: preview.topology, solidCount: preview.solids)
        return DemonstrationScene(frame: frame, preview: preview, camera: frame.camera?.agentCamera,
            section: frame.section?.plane,
            hiddenSolids: frame.hiddenPartIDs.map { ProjectDemonstrationTargets.solids(ofParts: $0, in: nodes).subtracting(highlight.shownSolids) },
            ghostedSolids: ProjectDemonstrationTargets.solids(ofParts: frame.ghostedPartIDs ?? [], in: nodes),
            highlight: highlight, solidOffsets: ProjectDemonstrationTargets.solidOffsets(frame.explodeOffsets, in: nodes))
    }

    /// lad_render's demonstration argument: which staged demonstration (nil
    /// for the default one), a step counted from 0, and how far through its
    /// transition (1, the default, is arrived).
    private func demonstrationArgument(_ values: [String: Any]) throws -> (id: String?, step: Int, progress: Double)? {
        guard let raw = values["demonstration"] else { return nil }
        guard let shown = raw as? [String: Any], shown["step"] != nil else {
            throw LADError.message("The demonstration argument is {id, step, progress} for a staged step.")
        }
        try allowed(shown, ["id", "step", "progress"])
        let id = try demonstrationID(shown)
        let step = try integer("step", shown, fallback: 0, range: 0...(ProjectDemonstration.maximumSteps - 1))
        var progress = 1.0
        if let value = shown["progress"] {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, (0...1).contains(number.doubleValue) else {
                throw LADError.message("The demonstration progress is a number from 0, the start of the step's transition, to 1, arrived.")
            }
            progress = number.doubleValue
        }
        return (id, step, progress)
    }

    private func renderCamera(_ values: [String: Any]) throws -> CADAgentCamera {
        func number(_ raw: Any, key: String) throws -> Double {
            guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite else {
                throw LADError.message("The camera argument ‘\(key)’ must be a finite number.")
            }
            return value.doubleValue
        }
        func scalar(_ key: String) throws -> Double? {
            try values[key].map { try number($0, key: key) }
        }
        func point(_ key: String) throws -> [Double]? {
            guard let raw = values[key] else { return nil }
            guard let list = raw as? [Any], list.count == 3 else {
                throw LADError.message("The camera argument ‘\(key)’ must contain three millimetre coordinates.")
            }
            return try list.map { try number($0, key: key) }
        }
        var camera = CADAgentCamera()
        camera.yawDegrees = try scalar("yawDegrees")
        camera.elevationDegrees = try scalar("elevationDegrees")
        camera.rollDegrees = try scalar("rollDegrees") ?? 0
        camera.position = try point("cameraPosition")
        camera.target = try point("cameraTarget")
        camera.zoom = try scalar("zoom") ?? 1
        try camera.validate()
        return camera
    }
    private func renderSectionPlane(_ values: [String: Any]) throws -> CADSectionPlane? {
        guard let raw = values["sectionPlane"] else { return nil }
        guard let section = raw as? [String: Any], Set(section.keys) == ["point", "normal"] else {
            throw LADError.message("The sectionPlane must contain a point and normal.")
        }
        func vector(_ key: String) throws -> SIMD3<Double> {
            let invalid = LADError.message("The sectionPlane.\(key) must contain three finite numbers.")
            guard let list = section[key] as? [Any], list.count == 3 else { throw invalid }
            let components = try list.map { raw -> Double in
                guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                      value.doubleValue.isFinite else { throw invalid }
                return value.doubleValue
            }
            return SIMD3(components[0], components[1], components[2])
        }
        let point = try vector("point")
        guard (0..<3).allSatisfy({ abs(point[$0]) <= 1_000_000 }) else {
            throw LADError.message("The sectionPlane.point coordinates must be within ±1,000,000 mm.")
        }
        let normal = try vector("normal")
        // Rescale first so the length calculation handles any finite nonzero direction.
        let scale = max(abs(normal.x), abs(normal.y), abs(normal.z))
        guard scale > 0,
              let plane = CADSectionPlane(point: point, normal: normal / scale, cameraRight: SIMD3(1, 0, 0)) else {
            throw LADError.message("The sectionPlane.normal must be nonzero.")
        }
        return plane
    }
    private func renderJointPositions(_ values: [String: Any]) throws -> [String: Double]? {
        guard let raw = values["jointPositions"] else { return nil }
        guard let positions = raw as? [String: Any], positions.count <= 256 else {
            throw LADError.message("Assembly jointPositions must map at most 256 joint IDs to finite positions.")
        }
        var result = [String: Double]()
        for (id, raw) in positions {
            guard PartNaming.isID(id),
                  let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                  value.doubleValue.isFinite, abs(value.doubleValue) <= 1e9 else {
                throw LADError.message("Assembly jointPositions must map joint IDs to finite numeric positions.")
            }
            result[id] = value.doubleValue
        }
        return result
    }
    private func indices(_ values: [String: Any], preview: PreviewMesh, allowEmpty: Bool = false) throws -> Set<Int>? {
        guard let raw = values["solidIndices"] else { return nil }
        guard let numbers = raw as? [NSNumber], (allowEmpty || !numbers.isEmpty), numbers.count <= preview.solids else {
            throw LADError.message("Choose at least one available solid index.")
        }
        var indices = Set<Int>()
        for number in numbers {
            guard CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue == Double(number.intValue),
                  (0..<preview.solids).contains(number.intValue), indices.insert(number.intValue).inserted else {
                throw LADError.message("The selected parts contain invalid or duplicate solid indices.")
            }
        }
        return indices
    }
}

/// Descriptor-relative I/O keeps the native host inside this task's workspace,
/// even if an agent replaces a parent directory while a tool is reading/writing.
struct CADAgentWorkspace: Sendable {
    let root: URL
    private let suppliedRoot: URL
    init(directory: URL) throws {
        suppliedRoot = directory.standardizedFileURL
        root = try EngineArtifact.canonicalDirectory(directory)
    }

    func url(_ path: String) throws -> URL {
        guard !path.isEmpty, !NameText.holdsRefusedCharacters(path) else {
            throw LADError.message("Use a valid file path inside the task workspace.")
        }
        var url = (path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)).standardizedFileURL
        if url.path.hasPrefix(suppliedRoot.path + "/") {
            url = root.appendingPathComponent(String(url.path.dropFirst(suppliedRoot.path.count + 1)))
        }
        guard url.path.hasPrefix(root.path + "/"), url.path != root.path,
              !url.lastPathComponent.isEmpty else { throw LADError.message("Use a file path inside the task workspace.") }
        return url
    }

    func read(_ path: String, maximumBytes: Int, allowEmpty: Bool = false) throws -> Data {
        let url = try url(path)
        let parent = try parentDescriptor(url, create: false)
        defer { Darwin.close(parent) }
        let descriptor = Darwin.openat(parent, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw LADError.message("The workspace file is missing or is a symbolic link.") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard Darwin.fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_nlink == 1, info.st_size >= (allowEmpty ? 0 : 1), info.st_size <= maximumBytes else {
            throw LADError.message("Use a bounded regular workspace file without symbolic or hard links.")
        }
        var data = Data()
        while let chunk = try handle.piece(upToCount: min(1_048_576, maximumBytes + 1 - data.count)), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= maximumBytes else { throw LADError.message("The workspace file exceeds its size limit.") }
        }
        // It can have been emptied since its size was checked.
        guard allowEmpty || !data.isEmpty else { throw LADError.message("The workspace file is empty.") }
        return data
    }

    /// Inspect bounded output metadata without reading a potentially large
    /// external reference or STEP export into the UI process a second time.
    func fileSize(_ path: String, maximumBytes: Int, allowEmpty: Bool = false) throws -> Int {
        let url = try url(path)
        let parent = try parentDescriptor(url, create: false)
        defer { Darwin.close(parent) }
        let descriptor = Darwin.openat(parent, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw LADError.message("The workspace file is missing or is a symbolic link.") }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard Darwin.fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_nlink == 1, info.st_size >= (allowEmpty ? 0 : 1), info.st_size <= maximumBytes else {
            throw LADError.message("Use a bounded regular workspace file without symbolic or hard links.")
        }
        return Int(info.st_size)
    }

    func removeFile(_ path: String) throws {
        let url = try url(path)
        let parent = try parentDescriptor(url, create: false)
        defer { Darwin.close(parent) }
        guard Darwin.unlinkat(parent, url.lastPathComponent, 0) == 0 || errno == ENOENT else {
            throw LADError.message("Could not remove the temporary task file.")
        }
    }

    @discardableResult
    func write(_ data: Data, path: String) throws -> URL {
        let url = try url(path)
        let parent = try parentDescriptor(url, create: true)
        defer { Darwin.close(parent) }
        let temporary = ".lad-\(UUID().uuidString)"
        let descriptor = Darwin.openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw LADError.message("Could not create a private workspace output.") }
        defer { Darwin.unlinkat(parent, temporary, 0) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        guard Darwin.renameat(parent, temporary, parent, url.lastPathComponent) == 0 else {
            throw LADError.message("Could not finish writing the workspace output.")
        }
        return url
    }

    func prepareOutput(_ path: String) throws -> URL {
        let url = try url(path)
        let parent = try parentDescriptor(url, create: true)
        Darwin.close(parent)
        return url
    }

    private func parentDescriptor(_ url: URL, create: Bool) throws -> Int32 {
        let relative = String(url.path.dropFirst(root.path.count + 1))
        let components = relative.split(separator: "/").dropLast().map(String.init)
        var descriptor = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw LADError.message("The task workspace is unavailable.") }
        for component in components {
            if create { _ = Darwin.mkdirat(descriptor, component, mode_t(0o700)) }
            let next = Darwin.openat(descriptor, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            Darwin.close(descriptor)
            guard next >= 0 else { throw LADError.message("Workspace output directories must not contain symbolic links.") }
            descriptor = next
        }
        return descriptor
    }
}
