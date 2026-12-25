import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// Observation tracks each property separately, so a view re-renders only
/// when the state it actually reads changes.
@MainActor
@Observable
final class AppState {
    var messages: [ChatMessage] = []
    let projectActivity = ProjectActivityStore()
    var taskAudits: [ProjectTaskAudit] { projectActivity.tasks }
    var activityImages: ProjectActivityImages { projectActivity.images }
    @ObservationIgnored weak var viewportView: CADSceneView?
    /// One in each window that shows the design.
    @ObservationIgnored private let viewports = NSHashTable<CADSceneView>.weakObjects()
    var revisions: [ProjectRevision] = [] {
        didSet {
            if !ProjectReconciliation.sameDesign(oldValue, revisions) { agentStateGeneration &+= 1 }
            projectThumbnailRevisionsChanged(from: oldValue)
        }
    }
    var selectedRevisionID: UUID? {
        didSet {
            if selectedRevisionID != oldValue {
                // A demonstration ends when its version leaves the viewport.
                if let shown = demonstrationDisplay, shown.demonstration.revisionID != selectedRevisionID { stopDemonstration() }
                demonstrationReturn = nil
                pendingDemonstrationViewReturn = nil; demonstrationReturnCamera = nil; returnsToSectionView = false
                cancelAssemblyGrab()
                endPartColorEdit()
                if pendingRequestSelection?.revisionID != selectedRevisionID { pendingRequestSelection = nil }
                agentStateGeneration &+= 1; scheduleProjectThumbnail()
            }
        }
    }
    /// A request the conversation keeps in view after version navigation,
    /// rather than following later activity to the bottom.
    struct ConversationFocus: Equatable {
        var id = UUID()
        var messageID: UUID
        /// Scroll to and briefly highlight the request.
        var reveals: Bool
    }
    private(set) var conversationFocus: ConversationFocus?
    /// Counts the requests the user has sent: submitted, also to the queue,
    /// or sent now from the queue. The conversation shows itself for each.
    /// A queued request that starts by itself is not counted.
    private(set) var sentRequestCount = 0
    /// A shown request's selection, applied once its version's geometry is displayed.
    @ObservationIgnored private var pendingRequestSelection: ProjectRequestView?
    var mesh: PreviewMesh? {
        didSet {
            projectThumbnailMeshModel = mesh == nil ? nil : current
            // Feature IDs belong to one native topology. Even a replacement
            // at the same artifact path must not keep old feature selections.
            featureSelectionOrigin = nil; selectedFeaturesGeometry = nil
            demonstrationReturnCamera = nil
            loadAssemblyPose()
            preparePrintView()
            selectedFeatures = []
            refreshDemonstrationGeometry()
            refreshMeasurements()
            scheduleProjectThumbnail()
        }
    }
    var prompt = "" {
        didSet {
            guard prompt != oldValue else { return }
            // A design with a longer draft could not be saved at all.
            guard prompt.utf8.count <= ProjectStore.maximumDraftBytes else {
                prompt = oldValue
                error = "The text was not added because the request would exceed the design file's 1 MB message limit."
                return
            }
            scheduleDebouncedAutosave()
        }
    }
    private(set) var queuedRequests: [ProjectQueuedRequest] = []
    private(set) var queuePaused = false
    private(set) var isSendingQueuedRequestID: UUID?
    private(set) var editingQueuedRequestID: UUID?
    private(set) var isReadingQueuedAttachments = false
    private(set) var isReadingDraftAttachments = false
    private(set) var preparingQueuedRequestIDs: Set<UUID> = []
    private(set) var canSteerQueuedRequests = false
    private(set) var queuedRequestErrors: [UUID: String] = [:]
    private(set) var queuePauseReason: String?
    var isWorking = false {
        didSet {
            if isWorking && !oldValue && workBlocksAssemblyGrab { cancelAssemblyGrab() }
            if oldValue && !isWorking { scheduleQueueAfterBusyOperation() }
        }
    }
    var activity = "Ready"
    private(set) var runningCodexSelection: String?
    private(set) var codexSettings = CodexProjectSettings()
    private(set) var projectName: String?
    private(set) var recentPartColors: [PartColor] = []
    /// The open part color editor and the parts it opened for. The
    /// selection stays as it is until the editor closes.
    struct PartColorEditor {
        let id = UUID()
        /// The parts sidebar row presenting it.
        let nodeID: String
        let revisionID: UUID
        /// Physical part IDs.
        let targetIDs: [String]
        let selection: PartColorSelection
    }
    private(set) var partColorEditor: PartColorEditor?
    var allowsSelectionChanges: Bool { partColorEditor == nil }
    /// The open editor's uncommitted choice, shown only in the viewport.
    private(set) var partColorPreview: PartColorChoice?
    /// Materials defined for this design rather than LAD's material library.
    private(set) var projectMaterials: [PartMaterial] = []
    /// Long-term documents kept with this design, which the user and the
    /// agent arrange.
    private(set) var library = ProjectLibrary()
    /// The library folders left open in the library pane. A folder inside a
    /// closed folder stays open for when that folder opens again.
    private(set) var libraryExpandedFolderIDs = Set<UUID>()
    /// Whether Save New copies the library to the new design.
    private(set) var saveNewCopiesLibrary = false
    /// Runs Save New's dialog and returns where to save, or nil when cancelled.
    /// Tests answer it instead.
    @ObservationIgnored var runSaveNewPanel: @MainActor (NSSavePanel) -> URL? = {
        SavePanelPresentation.runModal($0) == .OK ? $0.url : nil
    }
    /// Runs Save Design As's dialog and returns where to save, or nil when
    /// cancelled. Tests answer it instead.
    @ObservationIgnored var runSaveAsPanel: @MainActor (NSSavePanel) -> URL? = {
        SavePanelPresentation.runModal($0) == .OK ? $0.url : nil
    }
    /// Runs an export's dialog and returns where to save, or nil when
    /// cancelled. Tests answer it instead.
    @ObservationIgnored var runExportPanel: @MainActor (NSSavePanel) -> URL? = {
        SavePanelPresentation.runModal($0) == .OK ? $0.url : nil
    }
    /// Opens a library document's staged copy with the app LAD checked. Tests
    /// observe it instead.
    @ObservationIgnored var openLibraryFile: @MainActor (_ file: URL, _ application: URL) async throws -> Void = { file, application in
        let configuration = NSWorkspace.OpenConfiguration()
        _ = try await NSWorkspace.shared.open([file], withApplicationAt: application, configuration: configuration)
    }
    private(set) var partsPaneFraction = 0.75
    var error: String?
    var displayMode: ViewportDisplayMode = .edges {
        didSet {
            if displayMode != oldValue { scheduleProjectThumbnail(); autosave() }
        }
    }
    var projectionMode: ViewportProjectionMode = .perspective {
        didSet {
            if projectionMode != oldValue {
                if isGrabbingAssembly { cancelAssemblyGrab() }
                scheduleProjectThumbnail(); autosave()
            }
        }
    }
    var showGrid = true {
        didSet {
            if showGrid != oldValue { autosave() }
        }
    }
    /// The 3D printing version view shows the program's printing version,
    /// with its print-only features, in built coordinates.
    var printVersionView = false {
        didSet {
            guard printVersionView != oldValue else { return }
            if printVersionView { stopDemonstration() }
            if !printVersionView, pendingRequestSelection?.printVersion == true { pendingRequestSelection = nil }
            printViewChanged(layoutChanged: false); autosave()
        }
    }
    /// The 3D printing layout view orients each displayed part and packs the
    /// parts on the build plate. Together with the printing version, it shows
    /// exactly what is exported for printing. Hidden parts are only hidden;
    /// the plate is not packed again.
    var printLayoutView = false {
        didSet {
            if printLayoutView != oldValue {
                if printLayoutView { stopDemonstration() }
                printViewChanged(layoutChanged: true); autosave()
            }
        }
    }
    /// Either 3D printing view replaces the posed design display.
    var showsPrintView: Bool { printVersionView || printLayoutView }
    private(set) var isPreparingPrintView = false
    private struct PrintViewKey: Equatable {
        var build: String
        var version: Bool
        var layout: Bool
    }
    /// The displayed geometry and plate layout of the current build's 3D printing views.
    private struct PrintViewGeometry {
        var key: PrintViewKey
        var preview: PreviewMesh
        var transforms: [Int: [Double]]
    }
    private var printViewGeometry: PrintViewGeometry?
    /// Session-only printing versions of recently displayed builds, keyed by
    /// the ordinary build's native path, and the print orientations found so
    /// far, keyed by the native path of the geometry they orient. The views
    /// and STEP export share them; neither is ever saved.
    @ObservationIgnored private var printVersions: [String: PreviewMesh] = [:]
    @ObservationIgnored private var printOrientationCache: [String: [Int: PrintOrientation]] = [:]
    @ObservationIgnored private var printPreviewTasks: [String: Task<PreviewMesh, Error>] = [:]
    @ObservationIgnored private var printViewTask: Task<Void, Never>?
    @ObservationIgnored private var printViewToken = UUID()
    /// A layout toggle frames the next shown 3D printing display.
    @ObservationIgnored private var fitsPrintViewWhenShown = false
    /// Printing versions build on their own engine, so they never cancel a
    /// design build or agent validation running on the main engine.
    private let printEngine = EngineService()
    var viewportCommand: ViewportCommand? {
        didSet { if viewportCommand != oldValue && isGrabbingAssembly { cancelAssemblyGrab() } }
    }
    var projectURL: URL?
    var saveStatus: String?
    /// Saves started this session. Changes made while an autosave is being
    /// written share one follow-up save rather than starting their own.
    /// Regression tests compare it, like `projectThumbnailWork`.
    @ObservationIgnored private(set) var startedSaves = 0
    private(set) var saveConflict: ProjectSaveConflict? {
        didSet { if saveConflict != nil { stopRetryingSave() } }
    }
    /// A conflict to ask the user about now. Work in progress finishes
    /// first, and quitting asks by itself.
    var unpresentedSaveConflict: ProjectSaveConflict? {
        isWorking || isQuitting || presentedSaveConflict == saveConflict ? nil : saveConflict
    }
    /// LAD is saving its designs to quit.
    private(set) var isQuitting = false
    private(set) var hasUnsavedChanges = false {
        didSet { if !hasUnsavedChanges { stopRetryingSave() } }
    }
    /// Changes could not be saved for a reason that may pass, such as a
    /// disconnected disk, so LAD tries again.
    private(set) var retriesSave = false
    var notice: String?
    /// The design about to take this one's place, once that takes long.
    var incomingProjectName: String?
    var selectedSolids: Set<Int> = [] {
        didSet { if selectedSolids != oldValue { refreshMeasurements() } }
    }
    private(set) var selectedFeatures: [CADFeatureID] = [] {
        didSet {
            guard selectedFeatures != oldValue else { return }
            let solids = Set(selectedFeatures.map(\.solidIndex))
            if solids != featureSelectedSolids { featureSelectedSolids = solids }
            refreshMeasurements()
        }
    }
    /// Solids owning the selected features. Kept with the selection so each
    /// parts-tree row does not rebuild it.
    private(set) var featureSelectedSolids: Set<Int> = []
    /// A build's design or printing version, whose native topology indexes features.
    private struct FeatureSelectionGeometry {
        var preview: PreviewMesh
        var printVersion: Bool
    }
    /// The user's feature selection on the geometry where it was made. The
    /// design and its printing version each show the corresponding features,
    /// so switching between them and back restores the selection.
    private struct FeatureSelectionOrigin {
        var geometry: FeatureSelectionGeometry
        var features: [CADFeatureID]
    }
    @ObservationIgnored private var featureSelectionOrigin: FeatureSelectionOrigin?
    /// The geometry `selectedFeatures` index. While a 3D printing view is
    /// being prepared, it remains the previously displayed geometry.
    @ObservationIgnored private var selectedFeaturesGeometry: FeatureSelectionGeometry?
    private(set) var measurementReport: CADMeasurementReport?
    /// The demonstration shown in the viewport, if any: a session-only
    /// display layer over the user's own state (see `showDemonstration`).
    private(set) var demonstrationDisplay: ProjectDemonstrationDisplay? {
        didSet { refreshScriptedControls() }
    }
    /// What the shown demonstration scripts. Controls for these aspects
    /// show its values read-only; this changes only as one starts or ends.
    private(set) var demonstrationScriptedAspects: Set<ProjectDemonstrationAspect> = []
    /// The parts a demonstration scripting visibility hides, as the parts
    /// list shows them; nil otherwise.
    private(set) var scriptedHiddenSolids: Set<Int>?
    @ObservationIgnored private var demonstrationEntry = ProjectDemonstrationEntry()
    /// The displayed version with the placements shown, which a demonstration's frames follow.
    @ObservationIgnored private var demonstrationVersion: ProjectDemonstrationVersion?
    /// The latest frame pose awaiting its solution, the one last requested,
    /// and the solver draining them.
    @ObservationIgnored private var demonstrationPoseRequest: [String: Double]?
    @ObservationIgnored private var demonstrationPoseRequested: [String: Double]?
    @ObservationIgnored private var demonstrationPoseTask: Task<Void, Never>?
    /// Advances a playing demonstration's timeline.
    @ObservationIgnored private var demonstrationClock: Task<Void, Never>?
    /// The demonstration last started on a version that `operationID` had to
    /// display first.
    private var requestedDemonstrationStart: (responseMessageID: UUID, index: Int, operationID: UUID)?
    /// The demonstration waiting for its version: only while that very work
    /// runs, so that no wait outlives it, however it ends.
    private var pendingDemonstrationStart: (responseMessageID: UUID, index: Int, operationID: UUID)? {
        guard let start = requestedDemonstrationStart, isWorking, start.operationID == operationID else { return nil }
        return start
    }
    /// The version and view the user had before a demonstration switched to its own.
    @ObservationIgnored private var demonstrationReturn: DemonstrationReturn?
    /// The view Stop, or a newer file's version, gives back once its version
    /// is displayed; a fit for the saved pose of that display keeps it.
    @ObservationIgnored private var pendingDemonstrationViewReturn: DemonstrationReturn?
    @ObservationIgnored private var demonstrationReturnCamera: (revisionID: UUID, action: ViewportCommand.Action)?
    /// Whether the version just selected keeps Section View on: the one a
    /// demonstration's Stop returned to, or a newer file's.
    private(set) var returnsToSectionView = false
    private(set) var assemblyPose: AssemblyPose?
    private(set) var isSolvingAssembly = false
    private(set) var assemblyMotionError: String?
    private(set) var isGrabbingAssembly = false
    /// What is being typed into a joint's field. It applies when that ends.
    struct JointPositionEdit: Equatable {
        var joint: String
        var text: String
        /// Nil while the text is not a number or is the position shown before.
        var position: Double?
    }
    var jointPositionEdit: JointPositionEdit?
    private var assemblyMotionTask: Task<Void, Never>?
    private var assemblyMotionToken = UUID()
    private var requestedJointPositions: [String: Double] = [:]
    /// A whole pose being solved, which joints move from until it shows.
    private var restoringJointPositions: [String: Double]?
    private final class AssemblyGrabSession {
        let ownerID: UUID
        let revisionID: UUID
        let projectSessionID: UUID
        let geometryToken: UUID
        let solidIndex: Int
        let context: AssemblyGrabContext
        var pendingTarget: [Double]?
        var lastTarget: [Double]?
        var ended = false
        /// The latest accepted pose, recorded in its version when the grab ends.
        var reachedPositions: [String: Double]?

        init(ownerID: UUID, revisionID: UUID, projectSessionID: UUID, geometryToken: UUID,
             solidIndex: Int, context: AssemblyGrabContext) {
            self.ownerID = ownerID; self.revisionID = revisionID; self.projectSessionID = projectSessionID
            self.geometryToken = geometryToken; self.solidIndex = solidIndex; self.context = context
        }
    }
    private var assemblyGrabSession: AssemblyGrabSession? {
        didSet {
            // A grab changes the design once, when it ends however it ends,
            // so the poses along the way neither autosave nor re-render the
            // thumbnail.
            guard let ended = oldValue, ended !== assemblyGrabSession, ended.projectSessionID == projectSessionID,
                  let positions = ended.reachedPositions else { return }
            recordJointPositions(positions, in: ended.revisionID)
        }
    }
    private var assemblyGrabTask: Task<Void, Never>?
    private let assemblyGrabSolver: @Sendable (AssemblyGrabContext, [String: Double], [Double]) async throws -> AssemblyPose
    private(set) var measurementError: String?
    private(set) var isMeasuring = false
    var selectedPartNodeIDs: Set<String> = []
    var hiddenSolids: Set<Int> = [] {
        didSet {
            if hiddenSolids != oldValue {
                if let grabbed = assemblyGrabSession?.solidIndex, hiddenSolids.contains(grabbed) { cancelAssemblyGrab() }
                agentStateGeneration &+= 1; scheduleProjectThumbnail()
            }
        }
    }
    var pendingAttachments: [SourceAttachment] = [] {
        didSet { if pendingAttachments != oldValue { scheduleDebouncedAutosave() } }
    }
    var onOpenProject: ((URL) -> Void)?
    var onRecentProjectChanged: ((URL, URL?) -> Void)?
    /// Why the file at a place can't be replaced, when another window has it.
    @ObservationIgnored var saveTargetRefusal: (URL) -> ProjectFileInUse? = { _ in nil }
    var onProjectAgentInvalidated: (() -> Void)?
    /// Advances with every change of the design that an agent's commit could undo or miss.
    private var agentStateGeneration: UInt64 = 0
    var awaitingResponse: Bool { awaitedReplyID != nil }
    /// The agent's reply that the user's next message answers.
    var awaitedReplyID: UUID? {
        guard !isWorking, let last = messages.last(where: { $0.role == "assistant" && $0.phase != "commentary" }),
              last.phase == "response" else { return nil }
        return last.id
    }
    var submissionWillQueue: Bool {
        isWorking || isSendingQueuedRequestID != nil || (!queuedRequests.isEmpty && !awaitingResponse)
    }
    private let codex = CodexService()
    @ObservationIgnored private var agentPreferenceSubscription: AnyCancellable?
    /// A new design uses the agent for new designs until one is chosen for it.
    @ObservationIgnored private var agentFollowsNewDesignPreference = false
    let engine = EngineService()
    /// Validated copies of this Project's imported inputs, which its engines
    /// and agent tasks share.
    var inputCache: CADValidatedInputCache { engine.inputCache }
    /// Displayed versions' validated geometry kept across launches.
    private let geometryCache: CADGeometryCache?
    private var operation: Task<Void, Never>?
    private var operationID = UUID()
    /// Present exactly while a design request is in progress.
    private var generationFeedback: CodexConversationFeedback? {
        didSet {
            guard generationFeedback !== oldValue else { return }
            awaitingAgentPermission = false
            updateSystemSleepPrevention()
        }
    }
    var hasRequestInProgress: Bool { generationFeedback != nil }
    /// A design request in progress keeps the Mac out of idle sleep, except
    /// while its agent waits for the user to answer a permission prompt.
    /// External agent tasks never keep the Mac awake.
    private let systemSleepPrevention = SystemSleepPrevention(reason: "Design request in progress")
    @ObservationIgnored private var awaitingAgentPermission = false
    var preventsSystemSleep: Bool { systemSleepPrevention.isActive }
    private var autosaveDebounceTask: Task<Void, Never>?
    private var steeringTask: Task<Void, Never>?
    private var queueSourceTasks: [UUID: Task<Void, Never>] = [:]
    private var queueSourceTokens: [UUID: UUID] = [:]
    private var queueCanAdvance = false
    /// The files the running request's result will bring, by their content;
    /// see `reserveFiles`.
    private var reservedFiles: [String: Int] = [:]
    /// The most the design's files may total; tests lower it.
    var maximumFileBytes = ProjectStore.maximumFileBytes
    private var steeringAvailable = false
    private struct QueuedRequestComposerDraft {
        var prompt: String
        var attachments: [SourceAttachment]
        var codexSettings: CodexProjectSettings
    }
    private var queuedRequestComposerDraft: QueuedRequestComposerDraft?
    private var queuedEditorInitialAttachments: [SourceAttachment] = []
    private var queuedAttachmentTask: Task<Void, Never>?
    private var queuedAttachmentToken = UUID()
    private var promptAttachmentReads: [PromptAttachmentInput] = []
    private var loaded = false
    private var projectReady = false {
        didSet { if projectReady { startsProject = false; followProjectFileForPermissions() } }
    }
    private enum Opening { case recent, file(URL, projectID: UUID?) }
    /// What the window opens or restores. Until that is loaded the window
    /// holds a new design, and goes on with it if that fails or is stopped.
    private var opening: Opening?
    /// Whether the window takes text, requests and choices. While a design
    /// opens it doesn't, because the design brings its own in their place.
    var acceptsInput: Bool { opening == nil }
    private var projectSavingEnabled = false
    private var pendingProjectRename = false
    private var builtRevisionID: UUID? {
        didSet {
            if builtRevisionID != oldValue { scheduleProjectThumbnail() }
            if let builtRevisionID { retainRecentRevisionPreviews(including: builtRevisionID) }
        }
    }
    /// Recently displayed revisions keep their session previews for fast
    /// history navigation. Older ones load from the local geometry cache or
    /// rebuild from their saved program when shown again; previews are never
    /// part of the saved design.
    static let retainedRevisionPreviews = 4
    private var recentPreviewRevisionIDs: [UUID] = []
    private var projectSessionID = UUID() {
        didSet { startInputCache(); startsProject = true; permissionDesign = AgentPermissionDesign(windows: permissionDesign.windows) }
    }
    /// What the design's permission choice belongs to. Its agents, and external
    /// ones working in it, follow the choice.
    private(set) var permissionDesign = AgentPermissionDesign()
    /// While a window turns to another design, its identity and file are those
    /// of neither.
    private var startsProject = true
    /// Receipts earned after display by replays whose saved receipt no longer
    /// matched, by native solid path. The displayed preview keeps its value.
    private var verifiedReplayReceipts: [String: String] = [:]
    /// Waits for the displayed replay's checks.
    private var replayVerification: Task<Void, Never>?
    /// Displayed replays, by native solid path, whose checks have no outcome yet.
    private var unverifiedReplays: Set<String> = []
    private var projectID = UUID() {
        didSet { if projectID != oldValue { followProjectFileForPermissions() } }
    }
    private var autosavedProjectURL: URL? {
        didSet {
            guard autosavedProjectURL != oldValue else { return }
            movedProjectURL = nil; monitorProjectFile(); checkForConflictVersions()
            followProjectFileForPermissions()
        }
    }
    private var projectFileOrigin: ProjectFileOrigin?
    /// The design as last loaded from its file or saved to it. Only what
    /// differs from it has changed here.
    @ObservationIgnored private var savedProject: LADProject?
    @ObservationIgnored private var savedSequence = 0
    @ObservationIgnored private var projectFileMonitor: ProjectFileMonitor?
    /// Where the system saw the file go.
    @ObservationIgnored private var movedProjectURL: URL?
    /// The file was renamed, and its name not looked at yet.
    @ObservationIgnored private var fileNameIsNew = false
    /// The name the design has from its file, where someone gave it one. The
    /// file's contents get it with the next change, or when the design closes:
    /// every Mac with the design open sees it, so none saves it at once.
    @ObservationIgnored private var givenProjectName: String?
    @ObservationIgnored private var projectFileCheck: Task<Void, Never>?
    @ObservationIgnored private var projectFileCheckRepeats = false
    /// A newer file waits for the current work to end. Saves and the queue
    /// wait with it.
    @ObservationIgnored private var newerFileWaits = false
    /// A newer file has been read and is about to show. Saves wait for it,
    /// since the window may not have the file's name yet.
    @ObservationIgnored private var newerFileShows = false
    /// Why the file refused a save, and whether later ones wait for it.
    @ObservationIgnored private var refusedSave: (any Error)?
    @ObservationIgnored private var holdsSave = false
    /// The request to send once the file is checked, unless a newer version
    /// loads first.
    private struct HeldRequest { var text: String; var newerVersionsLoaded: Int }
    @ObservationIgnored private var heldRequest: HeldRequest?
    /// The user's choice between two versions is being carried out.
    @ObservationIgnored private var isResolvingSaveConflict = false
    /// Counts the newer versions shown in this window.
    @ObservationIgnored private var newerVersionsLoaded = 0
    @ObservationIgnored private var isLoadingNewerFile = false
    /// Closing brings in a newer file itself, without displaying it.
    @ObservationIgnored private var isFlushingProject = false
    @ObservationIgnored private var needsStoredRevision = false
    /// After a newer version loads, what this Mac works out from it, such as
    /// its thumbnail, waits for a change made here. An idle window never
    /// writes over a design being worked on elsewhere.
    @ObservationIgnored private var holdsDerivedSaves = false
    private var projectThumbnailTask: Task<Void, Never>?
    private var projectThumbnailToken = UUID()
    private var projectThumbnailInput: ProjectThumbnail.Input?
    private var projectThumbnailData: Data?
    private var projectThumbnailMeshModel: ModelSpec?
    private var projectThumbnailRevisionGeneration: UInt64 = 0
    private struct ProjectThumbnailPresentation: Equatable {
        var revisionID: UUID
        var generation: UInt64
        var validationHash: String?
        var projection: ViewportProjectionMode
        var display: ViewportDisplayMode
        var hiddenSolids: Set<Int>
    }
    private var projectThumbnailImagePresentation: ProjectThumbnailPresentation?
    private struct ProjectThumbnailInputKey: Equatable {
        var presentation: ProjectThumbnailPresentation
        var geometryPath: String
        var nativePath: String?
    }
    private var projectThumbnailInputKey: ProjectThumbnailInputKey?
    private var projectThumbnailCachedInput: ProjectThumbnail.Input?
    struct ProjectThumbnailWork {
        var inputResolutions = 0
        var scheduledRenders = 0
        var renders = 0
        var reusedImages = 0
    }
    private(set) var projectThumbnailWork = ProjectThumbnailWork()
    private let projectThumbnailRenderer: @MainActor (PreviewMesh, ProjectThumbnail.Input) async throws -> Data
    private var saveConflictPromptTask: Task<Void, Never>?
    private var presentedSaveConflict: ProjectSaveConflict?
    private var autosaveSequence = 0
    /// The design session whose autosave is being written, and whether a
    /// change arrived while it was. Shared windows share this one writer.
    private struct AutosaveWrite {
        var session: UUID
        var followUp = false
    }
    private var autosaveWrite: AutosaveWrite?
    private let autosaveStore: ProjectAutosaveStore
    /// The app preferences this design reads and writes.
    private let defaults: UserDefaults
    let permissions: AgentPermissionController
    private let runtimeOverride: String?
    private var isActiveProject = false
    private var lastNotedRecentURL: URL?
    private var lastRememberedProjectURL: URL?
    private var measurementTask: Task<Void, Never>?
    private var measurementToken = UUID()
    private struct MeasurementKey: Hashable {
        var previewPath: String
        var brepPath: String?
        var features: [CADFeatureID]
        var solids: [Int]
        var transforms: [AssemblySolidTransform]
    }
    private var measurementCache: [MeasurementKey: CADMeasurementReport] = [:]

    init(autosaveStore: ProjectAutosaveStore = ProjectAutosaveStore(), python: String? = nil,
         thumbnailRenderer: @escaping @MainActor (PreviewMesh, ProjectThumbnail.Input) async throws -> Data = { preview, input in
             try await ProjectThumbnail.render(preview: preview, projection: input.projection, display: input.display,
                                               hiddenSolids: input.hiddenSolids, solidColors: input.solidColors)
         },
         assemblyGrabSolver: @escaping @Sendable (AssemblyGrabContext, [String: Double], [Double]) async throws -> AssemblyPose = {
             try $0.solve(positions: $1, screenPoint: $2)
         },
         geometryCache: CADGeometryCache? = CADGeometryCache.viewport,
         defaults: UserDefaults = .standard, permissionController: AgentPermissionController? = nil) {
        self.autosaveStore = autosaveStore
        self.defaults = defaults
        permissions = permissionController ?? .shared
        self.geometryCache = geometryCache
        runtimeOverride = python
        projectThumbnailRenderer = thumbnailRenderer
        self.assemblyGrabSolver = assemblyGrabSolver
        projectActivity.onChange = { [weak self] in
            guard let self else { return }
            self.autosaveSequence += 1
            if !self.hasUnsavedChanges { self.hasUnsavedChanges = true }
        }
        projectActivity.onSaveRequested = { [weak self] in self?.autosave() }
        projectActivity.fileRoom = { [weak self] in
            self.map { $0.maximumFileBytes - ProjectRoom.resultFileBytes - $0.room().fileBytes } ?? 0
        }
        projectActivity.hasHistoryRoom = { [weak self] in
            (self?.metadataBytes ?? 0) <= ProjectPackage.maximumMetadataBytes - ProjectRoom.resultMetadataBytes
        }
        agentPreferenceSubscription = NotificationCenter.default.publisher(for: AgentVendorPreference.changed)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.adoptPreferredAgentIfUnused() } }
        startInputCache()
    }

    /// Each Project session starts its own validated input copies.
    private func startInputCache() {
        let cache = CADValidatedInputCache()
        engine.inputCache = cache
        printEngine.inputCache = cache
    }

    /// The agent for new designs can change after a new window opened, at the
    /// first-launch choice or in Settings. Only a design that has never sent a
    /// request and has no agent chosen for it follows; others keep their own.
    private func adoptPreferredAgentIfUnused() {
        guard agentFollowsNewDesignPreference, projectReady, !projectSavingEnabled, messages.isEmpty, revisions.isEmpty,
              queuedRequests.isEmpty, !isWorking, editingQueuedRequestID == nil else { return }
        switchAgentVendor(to: AgentVendorPreference.defaultVendor(defaults: defaults))
    }

    private static let recentProjectPathKey = "lastAutosavedProjectPath"
    private static let recentProjectIDKey = "lastAutosavedProjectID"
    private static let recentProjectFileNumberKey = "lastAutosavedProjectFileNumber"
    static func recentProjectURL(defaults: UserDefaults) -> URL? {
        defaults.string(forKey: recentProjectPathKey).map { URL(fileURLWithPath: $0) }
    }

    var posedPreview: PreviewMesh? {
        guard var preview = mesh else { return nil }
        preview.assemblyPose = assemblyPose
        return preview
    }

    /// The geometry the viewport shows: the printing version in the 3D
    /// printing version view, otherwise the build. It is nil while a 3D
    /// printing view is being prepared.
    var displayedMesh: PreviewMesh? {
        guard showsPrintView else { return mesh }
        guard let mesh, let shown = printViewGeometry, shown.key == printViewKey(for: mesh) else { return nil }
        return shown.preview
    }

    /// Displays of one build, the design and its printing version, share the
    /// viewport camera.
    var viewportCameraKey: String? { mesh.map(Self.printKey) }

    /// Rigid placements applied to `displayedMesh`.
    var displayedSolidTransforms: [Int: [Double]] {
        guard showsPrintView else { return assemblyPose?.solidTransforms ?? [:] }
        return displayedMesh == nil ? [:] : printViewGeometry?.transforms ?? [:]
    }

    var current: ModelSpec? { revisions.first(where: { $0.id == selectedRevisionID })?.model }
    var title: String { projectName ?? revisions.last?.model.title ?? "Untitled design" }
    /// The header names the active file, including any collision suffix chosen
    /// by the store. Only an explicit pending rename shows a requested name;
    /// ordinary autosaves must keep the actual filename stable.
    var projectDisplayName: String {
        if !pendingProjectRename, let projectURL { return projectURL.deletingPathExtension().lastPathComponent }
        return title
    }
    var canRenameProject: Bool { projectReady }
    var projectEditingID: UUID { projectSessionID }
    var hasStartedProjectSession: Bool { loaded }
    var projectDocumentID: UUID { projectID }
    var partTree: [PartNode] {
        guard let revision = revisions.first(where: { $0.id == selectedRevisionID }) else { return [] }
        if let layout = revision.partLayout { return layout.nodes }
        if let parts = revision.parts { return parts }
        if let preview = revision.preview { return Self.defaultParts(for: preview) }
        return []
    }
    var solidColors: [Int: PartColor] {
        guard let revision = revisions.first(where: { $0.id == selectedRevisionID }) else { return [:] }
        return PartColorState.solidColors(in: partTree, overrides: revision.partColors ?? [:])
    }
    /// The selected version's colors with the color editor's uncommitted choice.
    var viewportSolidColors: [Int: PartColor] {
        let previewed = partColorPreviewOverrides
        guard !previewed.isEmpty, let revision = revisions.first(where: { $0.id == selectedRevisionID }) else { return solidColors }
        return PartColorState.solidColors(in: partTree, overrides: (revision.partColors ?? [:]).merging(previewed) { $1 })
    }
    /// The color editor's uncommitted choice for its parts, by part ID.
    private var partColorPreviewOverrides: [String: PartColor] {
        guard let editor = partColorEditor, editor.revisionID == selectedRevisionID, let choice = partColorPreview,
              let revision = revisions.first(where: { $0.id == selectedRevisionID }) else { return [:] }
        let current = Self.completePartColors(in: partTree, stored: revision.partColors ?? [:])
        return Dictionary(editor.targetIDs.map { ($0, choice.applied(to: current[$0] ?? PartColorState.defaultFinish)) }) { $1 }
    }
    /// Solids the open color editor changes. The viewport shows their color
    /// rather than the selection fill.
    var partColorEditorSolids: Set<Int> {
        guard let editor = partColorEditor, editor.revisionID == selectedRevisionID else { return [] }
        let ids = Set(editor.targetIDs)
        return Set(partTree.flatMap(\.flattened).filter { ids.contains($0.id) }.flatMap(\.solidIndices))
    }
    /// Material assignments of the selected version, by stable part ID.
    var partMaterials: [String: PartMaterial] {
        revisions.first(where: { $0.id == selectedRevisionID })?.partMaterials ?? [:]
    }
    private var solidDensities: [Int: Double] { PartMaterialState.solidDensities(in: partTree, materials: partMaterials) }
    private var currentSolidCount: Int {
        guard let revision = revisions.first(where: { $0.id == selectedRevisionID }) else { return 0 }
        if let parts = revision.parts { return parts.flatMap { $0.allSolidIndices }.max().map { $0 + 1 } ?? 0 }
        return revision.preview?.solids ?? (partTree.flatMap { $0.allSolidIndices }.max().map { $0 + 1 } ?? 0)
    }
    /// A grab solves each pointer move separately, so it counts as one
    /// change of pose from mouse-down through its final solve.
    var canExport: Bool {
        mesh != nil && builtRevisionID == selectedRevisionID && !isWorking && !isSolvingAssembly && !isGrabbingAssembly
    }
    var canManipulateAssembly: Bool {
        !workBlocksAssemblyGrab && !showsPrintView && builtRevisionID == selectedRevisionID && mesh?.assemblyMotion != nil
            && demonstrationDisplay.map { !$0.demonstration.scripts(.pose) && !$0.demonstration.scripts(.explode) } ?? true
    }
    /// A design request leaves the displayed design free to move until it
    /// presents the next design, whose new geometry ends any grab. All other
    /// work holds the design still.
    private var workBlocksAssemblyGrab: Bool { isWorking && generationFeedback == nil }

    func setPartsPaneFraction(_ fraction: Double) {
        guard fraction.isFinite, (0...1).contains(fraction), fraction != partsPaneFraction else { return }
        partsPaneFraction = fraction
        scheduleDebouncedAutosave()
    }
    var selectedPartSolids: Set<Int> { selectedSolids.union(featureSelectedSolids) }
    var canExportSelectedParts: Bool { canExport && !selectedPartSolids.isEmpty }
    var hasMeasurementSelection: Bool { !selectedSolids.isEmpty || !selectedFeatures.isEmpty }
    var canSaveProject: Bool { projectReady && projectSavingEnabled }
    var canSaveNew: Bool { canSaveProject && !revisions.isEmpty && !isWorking }
    var python: String { runtimeOverride ?? EngineService.defaultPython }
    var agentVendor: AgentVendor { codexSettings.vendor }
    var executable: String { agentVendor.configuredExecutable(defaults: defaults) }
    var model: String { codexSettings.model }
    var reasoningEffort: CodexReasoningEffort {
        let effort = CodexReasoningEffort(rawValue: codexSettings.reasoningEffort) ?? .defaultConfiguration
        let catalog = CodexModelCatalog.catalog(for: agentVendor)
        guard effort != .defaultConfiguration, catalog.matches(executable: executable),
              let selected = CodexModelSelection.effectiveModel(id: model, models: catalog.models,
                                                                configuredModelID: catalog.configuredModelID),
              !selected.reasoningEfforts.contains(where: { $0.id == effort.rawValue }) else { return effort }
        // Catalog capabilities can change while LAD is running. Keep the
        // captured request pair valid even before the picker refreshes.
        let fallback = CodexModelSelection.normalizedEffort(effort.rawValue, for: selected) ?? ""
        return CodexReasoningEffort(rawValue: fallback) ?? .defaultConfiguration
    }
    var threads: Int { let count = defaults.integer(forKey: "workerThreads"); return count > 0 ? count : ProcessInfo.processInfo.activeProcessorCount }
    var activityStatus: String {
        guard let runningCodexSelection else { return activity }
        return "\(activity) · \(runningCodexSelection)"
    }

    func renameProject(to enteredName: String) throws {
        guard canRenameProject else { throw LADError.message("Open a design before renaming it.") }
        // A literal basename can itself end in .lad. Committing the unchanged
        // field must not strip that suffix as though it were a new extension.
        guard enteredName != projectDisplayName else { return }
        let name = try ProjectNaming.userName(enteredName)
        guard name != projectDisplayName else { return }
        pendingProjectRename = true
        fileNameIsNew = false; givenProjectName = nil
        projectName = name
        agentStateGeneration &+= 1
        autosave()
    }

    func revisionName(for id: UUID) -> String {
        guard let index = revisions.firstIndex(where: { $0.id == id }) else { return "" }
        return ProjectRevisionNaming.displayName(revisions[index].name, position: index)
    }

    /// Naming is independent of history navigation and native CAD preparation.
    func renameRevision(id: UUID, to enteredName: String) throws {
        guard let index = revisions.firstIndex(where: { $0.id == id }) else {
            throw LADError.message("This design version no longer exists.")
        }
        let name = try ProjectRevisionNaming.userName(enteredName)
        guard revisions[index].name != name else { return }
        revisions[index].name = name
        autosave()
    }

    func selectCodexModel(_ id: String) {
        guard acceptsInput else { return }
        let selected = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard selected.utf8.count <= 256,
              selected.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return }
        var settings = codexSettings
        let catalog = CodexModelCatalog.catalog(for: settings.vendor)
        settings.reasoningEffort = CodexModelSelection.selectModel(selected, currentModel: settings.model,
                                                                  currentEffort: settings.reasoningEffort,
                                                                  models: catalog.matches(executable: executable) ? catalog.models : [],
                                                                  configuredModelID: catalog.matches(executable: executable) ? catalog.configuredModelID : nil,
                                                                  preferences: &settings.reasoningByModel)
        settings.model = selected
        updateCodexSettings(normalizedCodexSettings(settings))
    }

    /// Switching agents keeps each agent's last model and reasoning choice in
    /// this design; an agent chosen for the first time starts from its own
    /// installed configuration.
    func selectAgentVendor(_ vendor: AgentVendor) {
        guard acceptsInput else { return }
        agentFollowsNewDesignPreference = false
        switchAgentVendor(to: vendor)
    }

    private func switchAgentVendor(to vendor: AgentVendor) {
        guard vendor != codexSettings.vendor else { return }
        var settings = codexSettings
        settings.switchAgent(to: vendor)
        updateCodexSettings(normalizedCodexSettings(settings))
    }

    func selectCodexReasoningEffort(_ value: String) {
        guard acceptsInput, CodexReasoningEffort(rawValue: value) != nil else { return }
        var settings = codexSettings
        settings.reasoningEffort = value
        settings = normalizedCodexSettings(settings)
        CodexModelSelection.rememberEffort(settings.reasoningEffort, for: settings.model,
                                           preferences: &settings.reasoningByModel)
        updateCodexSettings(settings)
    }

    func normalizeCodexSelection() {
        guard projectReady else { return }
        let settings = normalizedCodexSettings(codexSettings)
        guard settings != codexSettings else { return }
        if savedProject?.codexSettings == codexSettings { savedProject?.codexSettings = settings }
        codexSettings = settings
        autosaveDerived()
    }

    private func updateCodexSettings(_ settings: CodexProjectSettings) {
        guard settings != codexSettings else { return }
        codexSettings = settings
        if projectReady { autosave() }
    }

    private func normalizedCodexSettings(_ settings: CodexProjectSettings) -> CodexProjectSettings {
        let catalog = CodexModelCatalog.catalog(for: settings.vendor)
        guard catalog.matches(executable: settings.vendor.configuredExecutable(defaults: defaults)), !catalog.isLoading else { return settings }
        return Self.normalizedCodexSettings(settings, models: catalog.models,
                                            configuredModelID: catalog.configuredModelID,
                                            configuredReasoningEffort: catalog.configuredReasoningEffort)
    }

    /// Resolve an initial CLI default once, then retain the project's explicit
    /// selection even if another file or the CLI configuration chooses differently.
    static func normalizedCodexSettings(_ original: CodexProjectSettings, models: [CodexModelDescriptor],
                                        configuredModelID: String?, configuredReasoningEffort: String?) -> CodexProjectSettings {
        var settings = original
        if settings.model.isEmpty {
            guard let initialModel = configuredModelID.flatMap({ $0.isEmpty ? nil : $0 }) ?? models.first(where: \.isDefault)?.id else { return settings }
            settings.model = initialModel
            if settings.reasoningEffort.isEmpty, let configuredReasoningEffort,
               CodexReasoningEffort(rawValue: configuredReasoningEffort) != nil {
                settings.reasoningEffort = configuredReasoningEffort
            }
        }
        if let selected = models.first(where: { $0.id == settings.model }) {
            settings.reasoningEffort = CodexModelSelection.normalizedEffort(settings.reasoningEffort, for: selected) ?? ""
        }
        CodexModelSelection.rememberEffort(settings.reasoningEffort, for: settings.model,
                                           preferences: &settings.reasoningByModel)
        return settings
    }

    func start(restoringRecent: Bool = true, opening url: URL? = nil, restoringProjectID: UUID? = nil) {
        guard !loaded else { return }; loaded = true
        newProject()
        if let url { open(.file(url, projectID: restoringProjectID)) }
        else if restoringRecent { open(.recent) }
    }

    private func open(_ opening: Opening) {
        cancel()
        self.opening = opening
        projectReady = false
        switch opening {
        case .recent: restoreRecentProject()
        case .file(let url, let projectID): openProject(url, restoringProjectID: projectID)
        }
    }

    /// Goes on with the window's new design instead of the one it was opening.
    private func continueWithNewProject(activity: String, error: String? = nil) {
        opening = nil
        projectReady = true
        show(self.error, error)
        self.activity = activity; isWorking = false; operation = nil
        autosave()
    }

    /// Shows all of these errors. While the window opens its design, another
    /// one dropped on it may have failed.
    private func show(_ errors: String?...) {
        let errors = errors.compactMap { $0 }
        if !errors.isEmpty { error = errors.joined(separator: "\n\n") }
    }

    func stopOpening(activity: String = "Ready") {
        guard opening != nil else { return }
        cancel()
        continueWithNewProject(activity: activity)
    }

    private func restoreRecentProject() {
        let token = UUID()
        let recentURL = Self.recentProjectURL(defaults: defaults)
        let recentID = defaults.string(forKey: Self.recentProjectIDKey).flatMap(UUID.init(uuidString:))
        let recentNumber = recentURL.flatMap { recentFileNumber(at: $0, projectID: recentID) }
        operationID = token; isWorking = true; activity = "Restoring session…"
        operation = Task {
            do {
                let saved: LADProject
                let source: URL?
                var warning: String?
                if recentURL != nil || recentID != nil {
                    guard let restored = try await autosaveStore.restoreRecent(preferredURL: recentURL, projectID: recentID, fileNumber: recentNumber) else {
                        throw LADError.message("The last design could not be found. Open its .lad file to continue.")
                    }
                    saved = restored.project; source = restored.url
                    warning = recentURL.flatMap { Self.warning(restoring: restored, insteadOf: $0) }
                } else if let restored = try await autosaveStore.restoreRecent(preferredURL: nil, projectID: nil) {
                    saved = restored.project; source = restored.url
                } else {
                    guard operationID == token else { return }
                    continueWithNewProject(activity: "Ready")
                    return
                }
                guard operationID == token else { return }
                let shown = error
                restore(saved, from: source)
                autosavedProjectURL = source; projectURL = source
                projectReady = true
                if let source { rememberAutosavedProject(source) }
                if !loadStoredRevision(), let model = current { buildExisting(model) }
                else if current == nil { isWorking = false; activity = "Ready"; operation = nil }
                show(shown, warning)
                if source == nil || saved.projectID == nil || saved.codexSettings != codexSettings { autosaveDerived() }
            } catch {
                guard operationID == token else { return }
                continueWithNewProject(activity: "Design could not be restored", error: error is ProjectUnavailable
                    ? error.localizedDescription
                    : "The previous design could not be restored. Its file has been preserved. Open a design or start a new design.\n\n\(error.localizedDescription)")
            }
        }
    }

    private func recentFileNumber(at url: URL, projectID: UUID?) -> UInt64? {
        guard defaults.string(forKey: Self.recentProjectPathKey) == url.path,
              defaults.string(forKey: Self.recentProjectIDKey) == projectID?.uuidString else { return nil }
        return (defaults.object(forKey: Self.recentProjectFileNumberKey) as? NSNumber)?.uint64Value
    }

    /// Work must not go on in another file of the design unnoticed.
    static func warning(restoring restored: ProjectAutosaveStore.RestoredProject, insteadOf url: URL) -> String? {
        guard restored.mayBeCopy else { return nil }
        let folder = ProjectSaveLocation.exactDisplayName(for: url.deletingLastPathComponent())
        let shown = ProjectSaveLocation.exactDisplayName(for: restored.url.deletingLastPathComponent())
        return "“\(url.deletingPathExtension().lastPathComponent)” could not be found in \(folder). This window shows “\(restored.url.deletingPathExtension().lastPathComponent)”\(shown == folder ? "" : " in \(shown)"), which holds the same design but may be an older copy."
    }

    /// The conversation's note for a request that was stopped.
    private static let canceledRequestNote = "Generation canceled. The last validated design is still available."

    /// Ends the work of a design leaving its last window. A request it
    /// cancels leaves the same note in the conversation as stopping the request.
    func cancelForClosing(preservingAssemblyMotion: Bool = false) {
        let canceledRequest = hasRequestInProgress
        // The version being built is still the one to show if the design stays open.
        if isWorking, !canceledRequest, opening == nil, mesh == nil, selectedRevisionID != nil { needsStoredRevision = true }
        cancel(preservingAssemblyMotion: preservingAssemblyMotion)
        // Nobody sees the 3D printing views and measurements until the design is shown again.
        isClosed = true
        stopPreparingPrintView()
        interruptMeasurement()
        // The user can still decide not to quit.
        if !isQuitting { replayVerification?.cancel() }
        if canceledRequest {
            messages.append(ChatMessage(role: "system", content: Self.canceledRequestNote))
        }
    }

    func prepareToQuit() async {
        isClosed = true
        saveRetryTask?.cancel(); saveRetryTask = nil
        onProjectAgentInvalidated?()
        await finishAssemblyMotion(leaving: true)
        cancelForClosing()
        codex.endConversation()
        cancelProjectThumbnail(clearImage: false)
        projectActivity.cancelPendingSave()
        autosaveDebounceTask?.cancel(); autosaveDebounceTask = nil
        await waitForPromptAttachments()
        await waitForQueuedSources()
        do { try await flushProject() }
        catch { recordSaveFailure(error) }
        await autosaveStore.releaseCachedProjects()
    }

    func flushForReplacement() async throws {
        onProjectAgentInvalidated?()
        await finishAssemblyMotion(leaving: true)
        cancelForClosing()
        cancelProjectThumbnail(clearImage: false)
        autosaveDebounceTask?.cancel(); autosaveDebounceTask = nil
        await waitForPromptAttachments()
        await waitForQueuedSources()
        try await flushProject()
        await autosaveStore.releaseCachedProjects()
    }

    /// Whether `flushForReplacement` would find something to finish or save.
    var needsFlush: Bool {
        hasUnsavedChanges || hasRequestInProgress || isGrabbingAssembly || isSolvingAssembly || jointPositionEdit != nil ||
            isReadingPromptAttachments || !preparingQueuedRequestIDs.isEmpty
    }

    private func flushProject() async throws {
        await finishAssemblyMotion()
        guard canSaveProject else { return }
        if let saveConflict { throw saveConflict }
        isFlushingProject = true
        defer { isFlushingProject = false }
        stopCheckingProjectFile()
        // Another Mac can save again while this window brings in its version.
        for remaining in (0..<4).reversed() {
            if holdsDerivedSaves, givenProjectName == nil, !hasChangesSinceSaved() { hasUnsavedChanges = false; return }
            do { return try await saveProjectNow() }
            catch where error is ProjectSaveConflict || error is ProjectFileMissing {
                let found = remaining > 0 ? try await bringInNewerFileWhileClosing() : false
                if found, !hasUnsavedChanges { return }
                guard found || (remaining > 0 && error is ProjectSaveConflict) else { recordSaveFailure(error); throw error }
            }
        }
    }

    private func saveProjectNow() async throws {
        // The design can close before it has taken its renamed file's name.
        if let url = autosavedProjectURL { await takeGivenFileName(at: url) }
        // This snapshot supersedes any follow-up of an autosave in progress.
        if autosaveWrite?.session == projectSessionID { autosaveWrite?.followUp = false }
        autosaveSequence += 1
        let sequence = autosaveSequence, sessionID = projectSessionID
        let snapshot = projectSnapshot()
        hasUnsavedChanges = true
        let preferExactName = pendingProjectRename
        do {
            let url = try await autosaveStore.write(project: snapshot, projectID: projectID, title: autosaveTitle,
                                                   sequence: sequence, preferredURL: autosavedProjectURL,
                                                   preferExactName: preferExactName)
            guard projectSessionID == sessionID else { return }
            noteSaved(snapshot, sequence: sequence)
            autosavedProjectURL = url
            rememberAutosavedProject(url)
            if sequence == autosaveSequence {
                if projectURL != url { projectURL = url }
                pendingProjectRename = false
                hasUnsavedChanges = false
                saveStatus = nil
            }
        } catch where error is ProjectSaveConflict || error is ProjectFileMissing {
            throw error
        } catch {
            if projectSessionID == sessionID, autosaveSequence == sequence {
                recordSaveFailure(error)
                if !hasUnsavedChanges { return }
            }
            throw error
        }
    }

    /// Whether the file that refused a save was a newer one. Nothing changed
    /// here leaves nothing to save, even while only part of it has arrived.
    private func bringInNewerFileWhileClosing() async throws -> Bool {
        for delay in [100, 200, 400, 800, nil] {
            do {
                let found = try await bringInNewerFile(displaying: false)
                if let saveConflict { throw saveConflict }
                return found
            } catch let conflict as ProjectSaveConflict {
                throw conflict
            } catch {
                guard let delay else { break }
                try? await Task.sleep(for: .milliseconds(delay))
            }
        }
        guard hasChangesSinceSaved() else { hasUnsavedChanges = false; saveStatus = nil; return true }
        let conflict = await unreadableFileConflict()
        recordSaveFailure(conflict)
        throw conflict
    }

    /// A quit-time recovery copy preserves the complete design. Unlike the
    /// ordinary Save As action, it is awaited and does not retry cloud autosave.
    func saveProjectForQuit(to url: URL) async throws {
        await finishAssemblyMotion(leaving: true)
        guard canSaveProject else { throw ProjectNotSavable() }
        try checkSaveTarget(url)
        autosaveDebounceTask?.cancel(); autosaveDebounceTask = nil
        let sequence = autosaveSequence, sessionID = projectSessionID
        let snapshot = projectSnapshot(savedTo: url)
        // A failure says nothing new of the design's own file, which the
        // status tells of. The caller reports it.
        let origin = try await autosaveStore.writeCopy(snapshot, to: url)
        if !snapshot.revisions.isEmpty { onRecentProjectChanged?(url, nil) }
        guard projectSessionID == sessionID, autosaveSequence == sequence else { return }
        savedProject = Self.withoutPreviews(snapshot); fileNameIsNew = false; givenProjectName = nil
        projectName = snapshot.projectName
        projectFileOrigin = origin
        autosavedProjectURL = url
        if projectURL != url { projectURL = url }
        pendingProjectRename = false
        // What became of the former file no longer matters.
        stopCheckingProjectFile()
        clearSaveConflict()
        hasUnsavedChanges = false
        saveStatus = nil
        // The next launch opens this file. Open Recent keeps the former one too.
        if !snapshot.revisions.isEmpty { lastNotedRecentURL = ProjectFileOrigin.canonicalURL(url) }
        rememberAutosavedProject(url)
    }

    func stopGeneration() {
        guard opening == nil else { stopOpening(activity: "Canceled"); return }
        // Nothing but the version a demonstration waits for is being built.
        if pendingDemonstrationStart != nil, returnFromDemonstration(endingBuild: true) { return }
        // A design the agent already completed is still checked and saved; only
        // the work on information added after it stops. Another Stop cancels both.
        if codex.stopAfterCompletedDesign() {
            queuePaused = true; queuePauseReason = nil
            steeringTask?.cancel(); steeringTask = nil
            isSendingQueuedRequestID = nil
            setSteeringAvailable(false)
            activity = "Saving the finished design…"
            autosave()
            return
        }
        cancel()
        messages.append(ChatMessage(role: "system", content: Self.canceledRequestNote))
        activity = "Canceled"; autosave()
    }

    func newProject() {
        onProjectAgentInvalidated?()
        cancel()
        codex.endConversation()
        cancelProjectThumbnail()
        opening = nil
        projectReady = false
        projectSavingEnabled = false
        clearSaveConflict()
        conflictVersionPromptTask?.cancel(); conflictVersionPromptTask = nil
        stopCheckingProjectFile()
        savedSequence = autosaveSequence
        savedProject = nil; fileNameIsNew = false; givenProjectName = nil; holdsDerivedSaves = false; needsStoredRevision = false
        projectFileOrigin = nil
        projectSessionID = UUID()
        projectID = UUID()
        autosavedProjectURL = nil
        lastNotedRecentURL = nil
        lastRememberedProjectURL = nil
        measurementCache = [:]
        projectURL = nil
        saveStatus = nil
        hasUnsavedChanges = false
        pendingProjectRename = false
        projectName = nil
        recentPartColors = []
        projectMaterials = []
        // The default folders alone don't start saving a new design.
        library = ProjectLibrary.initial()
        libraryExpandedFolderIDs = []
        saveNewCopiesLibrary = false
        partsPaneFraction = 0.75
        showGrid = true
        printVersionView = false
        printLayoutView = false
        resetPrintGeometry()
        projectionMode = .perspective
        displayMode = .edges
        codexSettings = normalizedCodexSettings(CodexProjectSettings(vendor: AgentVendorPreference.defaultVendor(defaults: defaults)))
        agentFollowsNewDesignPreference = true
        messages = []; revisions = []; selectedRevisionID = nil; recentPreviewRevisionIDs = []
        conversationFocus = nil; pendingRequestSelection = nil
        projectActivity.restore()
        resetQueueWork()
        queuedRequests = []; queuePaused = false
        mesh = nil; builtRevisionID = nil; prompt = ""; error = nil; notice = nil; pendingAttachments = []
        viewportCommand = nil
        selectedSolids = []; selectedPartNodeIDs = []; hiddenSolids = []
        projectReady = true
    }

    func submit() { submit(fileChecked: false) }

    private func submit(fileChecked: Bool) {
        guard acceptsInput, !isReadingPromptAttachments else { return }
        if editingQueuedRequestID != nil {
            commitEditingQueuedRequest()
            return
        }
        let enteredText = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !enteredText.isEmpty || !pendingAttachments.isEmpty else { return }
        guard enteredText.utf8.count <= 1_000_000 else {
            error = "The request exceeds the design file's 1 MB message limit."; return
        }
        // A request is made on the newest version of the design. One loaded
        // meanwhile leaves the request in the composer to send on it.
        if isResolvingSaveConflict || !fileChecked && !isWorking && mustCheckFile() {
            heldRequest = HeldRequest(text: prompt, newerVersionsLoaded: newerVersionsLoaded)
            // The editor stays open during other work, which would keep the file waiting.
            if newerFileWaits { endPartColorEdit() }
            return
        }
        let enqueue = submissionWillQueue
        guard !enqueue || queuedRequests.count < 10_000 else {
            error = "The design already contains the maximum number of queued requests."; return
        }
        normalizeCodexSelection()
        var settings = codexSettings
        settings.reasoningEffort = reasoningEffort.rawValue
        let view = capturedRequestView()
        let request = ProjectQueuedRequest(content: enteredText, attachments: pendingAttachments.isEmpty ? nil : pendingAttachments,
                                           codexSettings: settings, requestView: view,
                                           originRevisionID: view?.revisionID ?? selectedRevisionID)
        do {
            try view?.validate()
            try room().requireRequest()
            try ProjectRoom.requireQueue(enqueue ? queuedRequests + [request] : [request])
        } catch { self.error = error.localizedDescription; return }
        // A submitted request starts persistence, even if it is later canceled
        // or fails. Drafts and settings alone must not create an empty file.
        projectSavingEnabled = true
        prompt = ""; pendingAttachments = []
        sentRequestCount &+= 1
        if enqueue {
            queuedRequests.append(request)
            if generationFeedback == nil { queueCanAdvance = true }
            prepareQueuedSources(for: request.id)
            autosave()
            drainQueueIfPossible()
        } else {
            queuePaused = false
            startRequest(request)
        }
    }

    /// What the user sees and has selected now, for a request.
    func capturedRequestView() -> ProjectRequestView? {
        guard let revisionID = (displayedMesh == nil ? nil : builtRevisionID) ?? selectedRevisionID else { return nil }
        let viewport = viewportView?.requestViewport()
        // 3D printing view selections refer to the displayed geometry in its
        // built coordinates, never to the plate layout. While a view is being
        // prepared, selected features still index their previous geometry.
        if showsPrintView {
            let geometry = displayedMesh.map(displayedFeatureGeometry) ?? selectedFeaturesGeometry
            return ProjectRequestView.capture(revisionID: revisionID, preview: geometry?.preview, nodes: partTree,
                selectedSolids: selectedSolids, selectedNodeIDs: selectedPartNodeIDs, selectedFeatures: selectedFeatures,
                printVersion: geometry?.printVersion ?? printVersionView, printLayout: printLayoutView,
                hiddenSolids: hiddenSolids, hiddenPartIDs: hiddenPartIDs, colorOverrides: partColorPreviewOverrides,
                viewport: viewport)
        }
        // A shown demonstration's pose and hidden parts are what the request
        // saw, like its camera and section in the viewport; its highlight is
        // recorded apart from the user's selection.
        let display = demonstrationDisplay
        let pose = display?.pose ?? assemblyPose
        let hidden = viewportDemonstrationHiddenSolids ?? hiddenSolids
        let positions = mesh?.assemblyMotion.map { $0.independentPositions(pose?.positions ?? [:]) } ?? [:]
        var view = ProjectRequestView.capture(revisionID: revisionID, preview: mesh, nodes: partTree,
            selectedSolids: selectedSolids, selectedNodeIDs: selectedPartNodeIDs, selectedFeatures: selectedFeatures,
            assemblyPose: pose, jointPositions: positions, hiddenSolids: hidden, hiddenPartIDs: partIDs(hiddenBy: hidden),
            colorOverrides: partColorPreviewOverrides, viewport: viewport)
        if let display {
            view.demonstration = ProjectRequestDemonstration(responseMessageID: display.responseMessageID,
                demonstrationID: display.demonstration.id, step: display.frame.step,
                highlight: display.frame.highlight.isEmpty ? nil : display.frame.highlight,
                ghostedPartIDs: display.frame.ghostedPartIDs.flatMap { $0.isEmpty ? nil : $0 },
                dimensions: display.frame.dimensions.isEmpty ? nil : display.frame.dimensions,
                explodeOffsets: display.frame.explodeOffsets.flatMap { $0.isEmpty ? nil : $0 })
        }
        return view
    }

    /// The viewport in use is the one of the window used last.
    func addViewport(_ view: CADSceneView) {
        viewports.add(view)
        if view.window?.isKeyWindow == true || viewportView == nil { viewportView = view }
    }

    func useViewport(in window: NSWindow) { viewportView = viewports.allObjects.first { $0.window === window } }

    /// The view now with its version, which can be newer than an agent's task or recolored since.
    func capturedAgentView() -> CADAgentTools.SeenView? {
        guard viewportView != nil else { return nil }
        return capturedRequestView().map { ($0, agentVersion(shownIn: $0)) }
    }

    private func agentVersion(shownIn view: ProjectRequestView) -> ProjectVersionContext.Version? {
        versionContext.versions.first { $0.id == view.revisionID }
    }

    var canBeginEditingQueuedRequests: Bool { !isReadingDraftAttachments }

    var canCommitQueuedRequest: Bool {
        guard let id = editingQueuedRequestID, id != isSendingQueuedRequestID,
              queuedRequests.contains(where: { $0.id == id }), !isReadingQueuedAttachments else { return false }
        return prompt.utf8.count <= 1_000_000 &&
            (!prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pendingAttachments.isEmpty)
    }

    func beginEditingQueuedRequest(id: UUID) {
        guard canBeginEditingQueuedRequests, id != isSendingQueuedRequestID,
              let request = queuedRequests.first(where: { $0.id == id }), editingQueuedRequestID != id else { return }
        if queuedRequestComposerDraft == nil {
            queuedRequestComposerDraft = QueuedRequestComposerDraft(prompt: prompt, attachments: pendingAttachments,
                                                                   codexSettings: codexSettings)
        }
        cancelQueuedAttachmentRead()
        editingQueuedRequestID = id
        queuedEditorInitialAttachments = request.attachments ?? []
        prompt = request.content
        pendingAttachments = queuedEditorInitialAttachments
        codexSettings = normalizedCodexSettings(request.codexSettings ?? queuedRequestComposerDraft!.codexSettings)
        refreshSteeringAvailability()
    }

    @discardableResult
    func commitEditingQueuedRequest() -> Bool {
        guard let id = editingQueuedRequestID, id != isSendingQueuedRequestID,
              !isReadingQueuedAttachments, let index = queuedRequests.firstIndex(where: { $0.id == id }) else { return false }
        guard prompt.utf8.count <= 1_000_000 else {
            error = "The request exceeds the design file's 1 MB message limit."; return false
        }
        guard canCommitQueuedRequest else { return false }
        normalizeCodexSelection()
        let latest = queuedRequests[index]
        let initialAttachmentPaths = Set(queuedEditorInitialAttachments.map(\.path))
        let referencedPaths = Set(SourceImport.references(in: prompt, captured: latest.capturedSources).compactMap(latest.capturedPath))
        // Source capture can finish after editing begins. Retain those exact
        // snapshots for unchanged references instead of rereading their files.
        let lateAttachments = (latest.attachments ?? []).filter {
            !initialAttachmentPaths.contains($0.path) && referencedPaths.contains($0.path)
        }
        let attachments: [SourceAttachment]
        do { attachments = try Self.mergedSources(lateAttachments, pendingAttachments) }
        catch { self.error = error.localizedDescription; return false }
        var settings = codexSettings
        settings.reasoningEffort = reasoningEffort.rawValue
        var queue = queuedRequests
        queue[index].content = prompt
        queue[index].attachments = attachments.isEmpty ? nil : attachments
        queue[index].codexSettings = settings
        do { try ProjectRoom.requireQueue(queue) }
        catch { self.error = error.localizedDescription; return false }
        queuedRequests = queue
        prepareQueuedSources(for: id)
        restoreQueuedRequestComposerDraft()
        refreshSteeringAvailability()
        autosave()
        drainQueueIfPossible()
        return true
    }

    func cancelEditingQueuedRequest() {
        guard editingQueuedRequestID != nil else { return }
        restoreQueuedRequestComposerDraft()
        refreshSteeringAvailability()
        autosave()
        drainQueueIfPossible()
    }

    private func restoreQueuedRequestComposerDraft() {
        cancelQueuedAttachmentRead()
        let draft = queuedRequestComposerDraft
        queuedRequestComposerDraft = nil
        editingQueuedRequestID = nil
        queuedEditorInitialAttachments = []
        if let draft {
            prompt = draft.prompt
            pendingAttachments = draft.attachments
            codexSettings = draft.codexSettings
        }
    }

    func removeQueuedRequest(id: UUID) {
        guard id != isSendingQueuedRequestID else { return }
        queueSourceTasks.removeValue(forKey: id)?.cancel()
        queueSourceTokens.removeValue(forKey: id)
        preparingQueuedRequestIDs.remove(id)
        clearQueuedRequestError(id: id)
        queuedRequests.removeAll { $0.id == id }
        if editingQueuedRequestID == id { restoreQueuedRequestComposerDraft() }
        refreshSteeringAvailability()
        autosave()
        drainQueueIfPossible()
    }

    func moveQueuedRequest(id: UUID, beforeID: UUID?) {
        guard id != beforeID, id != isSendingQueuedRequestID,
              let index = queuedRequests.firstIndex(where: { $0.id == id }),
              beforeID == nil || queuedRequests.contains(where: { $0.id == beforeID }) else { return }
        let request = queuedRequests.remove(at: index)
        let target = beforeID.flatMap { targetID in queuedRequests.firstIndex(where: { $0.id == targetID }) } ?? queuedRequests.endIndex
        queuedRequests.insert(request, at: target)
        autosave()
    }

    func resumeQueue() {
        guard !queuedRequests.isEmpty else { return }
        queuePaused = false
        queuePauseReason = nil
        queueCanAdvance = true
        autosave()
        drainQueueIfPossible()
    }

    func sendQueuedRequestNow(id: UUID) {
        guard canSteerQueuedRequests, codex.canSteer, !preparingQueuedRequestIDs.contains(id),
              let queued = queuedRequests.first(where: { $0.id == id }), let auditID = projectActivity.activeTaskID else { return }
        // The agent can still answer each earlier addition by itself.
        do { try room().requireRequest(answers: additionalMessageIDs.count) }
        catch { self.error = error.localizedDescription; return }
        let token = operationID, session = projectSessionID
        isSendingQueuedRequestID = id
        refreshSteeringAvailability()
        // Files its text names that are still unread are read first, as when its turn comes.
        if !unpreparedSources(for: queued).isEmpty { prepareQueuedSources(for: id) }
        let reading = queueSourceTasks[id]
        steeringTask = Task { [weak self] in
            await reading?.value
            guard let self, self.projectSessionID == session, self.operationID == token, self.isSendingQueuedRequestID == id,
                  let request = self.queuedRequests.first(where: { $0.id == id }) else { return }
            guard reading == nil || self.queuedRequestErrors[id] == nil else {
                self.finishSendingQueuedRequest()
                return
            }
            self.sentRequestCount &+= 1
            do {
                let content = request.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "Use the attached source files as additional information for the current design request." : request.content
                let origin = request.requestView.flatMap(self.agentVersion(shownIn:))
                let turn = try await self.codex.steer(prompt: content, attachments: request.attachments ?? [],
                                                      requestView: request.requestView, requestViewModel: origin?.model, requestViewVersion: origin)
                guard self.projectSessionID == session, self.operationID == token, self.isSendingQueuedRequestID == id else { return }
                // Keep the item in the queue until this acknowledgement. A
                // final result may arrive while the steering RPC is in flight.
                let message = ChatMessage(role: "user", content: content, date: request.date, attachments: request.attachments,
                                          requestView: request.requestView, originRevisionID: request.originRevisionID)
                if let audit = self.projectActivity.task(id: auditID), let userMessageID = audit.userMessageID,
                   let revision = self.revisions.last(where: { $0.userMessageID == userMessageID }),
                   let responseID = revision.responseMessageID,
                   let responseIndex = self.messages.firstIndex(where: { $0.id == responseID }) {
                    self.messages.insert(message, at: responseIndex)
                } else { self.messages.append(message) }
                self.projectActivity.acknowledgeSteering(taskID: auditID, requestID: id, messageID: message.id,
                                                        content: content, turn: turn)
                self.queuedRequests.removeAll { $0.id == id }
                self.clearQueuedRequestError(id: id)
                self.finishSendingQueuedRequest()
                self.autosave()
                self.drainQueueIfPossible()
            } catch CodexSteeringError.unavailable {
                guard self.projectSessionID == session, self.operationID == token, self.isSendingQueuedRequestID == id else { return }
                // The task ended first. Nothing was sent, so the request keeps its turn.
                self.finishSendingQueuedRequest()
                self.drainQueueIfPossible()
            } catch {
                guard self.projectSessionID == session, self.operationID == token, self.isSendingQueuedRequestID == id else { return }
                self.finishSendingQueuedRequest()
                // A failed RPC can have an uncertain delivery outcome. Do
                // not automatically replay information Codex may have received.
                self.queuePaused = true
                let diagnostic = error is CodexSteeringError ? error.localizedDescription
                    : "This request was not sent to the running task. It remains queued.\n\n\(error.localizedDescription)"
                self.queuedRequestErrors[id] = diagnostic
                self.queuePauseReason = diagnostic
                self.error = diagnostic
                self.autosave()
                self.drainQueueIfPossible()
            }
        }
    }

    private func finishSendingQueuedRequest() {
        isSendingQueuedRequestID = nil
        steeringTask = nil
        refreshSteeringAvailability()
    }

    /// Takes back a queued request's warning wherever it is shown.
    private func clearQueuedRequestError(id: UUID) {
        guard let warning = queuedRequestErrors.removeValue(forKey: id) else { return }
        if queuePauseReason == warning { queuePauseReason = nil }
        if error == warning { error = nil }
    }

    private func setSteeringAvailable(_ available: Bool) {
        steeringAvailable = available
        refreshSteeringAvailability()
    }

    private func refreshSteeringAvailability() {
        canSteerQueuedRequests = steeringAvailable && isWorking && generationFeedback != nil &&
            isSendingQueuedRequestID == nil && editingQueuedRequestID == nil
    }

    private func prepareQueuedSources(for id: UUID) {
        queueSourceTasks.removeValue(forKey: id)?.cancel()
        queueSourceTokens.removeValue(forKey: id)
        preparingQueuedRequestIDs.remove(id)
        guard let index = queuedRequests.firstIndex(where: { $0.id == id }) else { return }
        let captured = queuedRequests[index].attachments ?? []
        let missing = Self.recordCapturedSources(of: &queuedRequests[index])
        guard !missing.isEmpty else {
            clearQueuedRequestError(id: id)
            return
        }
        let token = UUID(), session = projectSessionID
        queueSourceTokens[id] = token
        preparingQueuedRequestIDs.insert(id)
        queueSourceTasks[id] = Task { [weak self] in
            do {
                let (read, files) = try await Task.detached(priority: .userInitiated) {
                    let files = Dictionary(uniqueKeysWithValues: missing.map { ($0.text, $0.filePath) })
                    return (try SourceImport.load(urls: missing.map(\.url)), files)
                }.value
                guard let self, self.projectSessionID == session, self.queueSourceTokens[id] == token,
                      let index = self.queuedRequests.firstIndex(where: { $0.id == id }) else { return }
                let merged = try Self.mergedSources(captured, read)
                try self.room(adding: merged).requireFiles(for: "this request's source files")
                self.queuedRequests[index].attachments = merged
                self.queuedRequests[index].capturedSources = files.merging(self.queuedRequests[index].capturedSources ?? [:]) { $1 }
                self.finishQueuedSourcePreparation(id: id)
                self.clearQueuedRequestError(id: id)
                self.autosave()
                self.drainQueueIfPossible()
            } catch {
                guard let self, self.projectSessionID == session, self.queueSourceTokens[id] == token else { return }
                self.finishQueuedSourcePreparation(id: id)
                self.queuePaused = true
                let diagnostic = "A queued request's source files could not be prepared. The request remains queued.\n\n\(error.localizedDescription)"
                self.queuedRequestErrors[id] = diagnostic
                self.queuePauseReason = diagnostic
                self.error = diagnostic
                self.autosave()
            }
        }
    }

    private func finishQueuedSourcePreparation(id: UUID) {
        queueSourceTasks.removeValue(forKey: id)
        queueSourceTokens.removeValue(forKey: id)
        preparingQueuedRequestIDs.remove(id)
    }

    private func drainQueueIfPossible(fileChecked: Bool = false) {
        guard queueCanAdvance, !queuePaused, !isWorking, isSendingQueuedRequestID == nil,
              editingQueuedRequestID == nil, let first = queuedRequests.first,
              !preparingQueuedRequestIDs.contains(first.id), !awaitsNewerFile, fileChecked || !mustCheckFile() else { return }
        if !unpreparedSources(for: first).isEmpty { prepareQueuedSources(for: first.id); return }
        do { try room().requireRequest() }
        catch {
            queuePaused = true
            queuePauseReason = error.localizedDescription
            self.error = error.localizedDescription
            autosave()
            return
        }
        queuedRequests.removeFirst()
        queuedRequestErrors.removeValue(forKey: first.id)
        // startRequest saves the queue removal together with the sent user
        // message and audit. Never persist an intermediate handoff that could
        // lose the request from both pending work and conversation history.
        startRequest(first)
    }

    private func unpreparedSources(for request: ProjectQueuedRequest) -> [SourceReference] {
        request.sourceReferences.filter { request.capturedPath(of: $0) == nil }
    }

    /// Records which attachment holds each file the request names, while this
    /// Mac can still tell, and returns the references whose files are unread.
    private static func recordCapturedSources(of request: inout ProjectQueuedRequest) -> [SourceReference] {
        var captured = [String: String](), missing = [SourceReference]()
        for reference in request.sourceReferences {
            if let path = request.capturedPath(of: reference) { captured[reference.text] = path } else { missing.append(reference) }
        }
        request.capturedSources = captured.isEmpty ? nil : captured
        return missing
    }

    private func scheduleDebouncedAutosave() {
        guard canSaveProject, !isLoadingNewerFile else { return }
        // Invalidate older in-flight writes immediately, and coalesce typing
        // or divider dragging before serializing the complete project.
        autosaveSequence += 1
        holdsDerivedSaves = false
        // Observation notifies on every assignment. Typing must not invalidate
        // views that show the unchanged dirty state.
        if !hasUnsavedChanges { hasUnsavedChanges = true }
        autosaveDebounceTask?.cancel()
        let session = projectSessionID
        autosaveDebounceTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            guard let self, self.projectSessionID == session, !Task.isCancelled else { return }
            self.autosaveDebounceTask = nil
            self.autosave()
        }
    }

    private func scheduleQueueAfterBusyOperation() {
        guard queueCanAdvance, !queuePaused, !queuedRequests.isEmpty else { return }
        let session = projectSessionID
        Task { [weak self] in
            await Task.yield()
            guard let self, self.projectSessionID == session, !self.isWorking, !self.queuePaused else { return }
            if let error = self.error {
                self.queuePaused = true
                self.queuePauseReason = error
                self.autosave()
            } else { self.drainQueueIfPossible() }
        }
    }

    private func resetQueueWork() {
        autosaveDebounceTask?.cancel(); autosaveDebounceTask = nil
        steeringTask?.cancel(); steeringTask = nil
        for task in queueSourceTasks.values { task.cancel() }
        queueSourceTasks.removeAll(); queueSourceTokens.removeAll(); preparingQueuedRequestIDs = []
        isSendingQueuedRequestID = nil; editingQueuedRequestID = nil
        cancelQueuedAttachmentRead()
        queuedRequestComposerDraft = nil
        queuedEditorInitialAttachments = []
        isReadingDraftAttachments = false
        queuedRequestErrors = [:]; queuePauseReason = nil
        queueCanAdvance = false
        setSteeringAvailable(false)
    }

    private func waitForQueuedSources() async {
        for task in Array(queueSourceTasks.values) { await task.value }
    }

    private func startRequest(_ request: ProjectQueuedRequest) {
        guard !isWorking else { return }
        queueCanAdvance = false
        setSteeringAvailable(false)
        reservedFiles = [:]
        let hasImages = (request.attachments ?? []).contains(where: \.isImage)
        let fallback = hasImages
            ? "Create or refine the design using the attached image references and any attached source files. Explain any dimensional assumptions."
            : "Import the attached source design as faithfully as possible. Explain any unsupported features; do not substitute another design."
        let text = request.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallback : request.content
        let previous = current
        let previousLayout = selectedPartLayout
        let previouslyHidden = hiddenPartIDs
        let sourceRevisionID = selectedRevisionID
        let previousColors = Self.completePartColors(in: previousLayout.nodes,
            stored: revisions.first(where: { $0.id == sourceRevisionID })?.partColors ?? [:])
        let materialContext = agentMaterialContext
        let previousPreview = posedPreview
        let previousSolidColors = PartColorState.solidColors(in: previousLayout.nodes, overrides: previousColors)
        let previousHiddenSolids = hiddenSolids
        let versions = versionContext
        let revisionModels = Dictionary(uniqueKeysWithValues: revisions.map { ($0.id, $0.model) })
        let requestViewModel = request.requestView.flatMap { revisionModels[$0.revisionID] }
        let history = messages
        let attached = request.attachments ?? []
        let userMessage = ChatMessage(role: "user", content: text, attachments: attached.isEmpty ? nil : attached,
                                      requestView: request.requestView, originRevisionID: request.originRevisionID)
        messages.append(userMessage)
        let token = UUID(); operationID = token
        let feedback = CodexConversationFeedback()
        // Mark the design request before the work starts, so it keeps an active grab.
        generationFeedback = feedback
        error = nil; notice = nil; isWorking = true; activity = "Designing…"
        let settings = request.codexSettings ?? codexSettings
        let vendor = settings.vendor
        let path = vendor.configuredExecutable(defaults: defaults), modelName = settings.model, runtime = python, cores = threads
        let effort = CodexReasoningEffort(rawValue: settings.reasoningEffort) ?? .defaultConfiguration
        let catalog = CodexModelCatalog.catalog(for: vendor)
        let modelStatus = vendor.displayName + " · " + CodexModelSelection.statusLabel(modelID: modelName, effort: effort,
                                                          models: catalog.matches(executable: path) ? catalog.models : [],
                                                          configuredModelID: catalog.matches(executable: path) ? catalog.configuredModelID : nil,
                                                          configuredReasoningEffort: catalog.matches(executable: path) ? catalog.configuredReasoningEffort : nil)
        projectActivity.beginCodex(userMessageID: userMessage.id, agent: vendor, model: modelName, effort: effort.rawValue)
        autosave()
        operation = Task { [self] in
            // For the whole request, with the repair of its design.
            let networkAccess = AgentNetworkAccess()
            defer { networkAccess.end() }
            let progress: @Sendable (String) -> Void = { [weak self] status in
                feedback.enqueueActivity(status)
                Task { @MainActor in
                    self?.drainGenerationFeedback(feedback, token: token)
                }
            }
            let commentary: @Sendable (String, CodexProgressMessage) -> Void = { [weak self] scope, message in
                feedback.enqueue(message, scope: scope)
                Task { @MainActor in
                    self?.drainGenerationFeedback(feedback, token: token)
                }
            }
            let toolActivity: @Sendable (String, ProjectActivityEvent) -> Void = { [weak self] scope, event in
                feedback.enqueue(event, scope: scope)
                Task { @MainActor in self?.drainGenerationFeedback(feedback, token: token) }
            }
            // What the agent's changes start from: an earlier answer's changes
            // are not edits the user made while it worked.
            var startedColors = previousColors, startedMaterials = materialContext.assignments
            let showAnswer: @MainActor (AgentAnswer) -> Void = { [weak self] answer in
                guard let self, self.operationID == token else { return }
                self.drainGenerationFeedback(feedback, token: token)
                self.applyEarlierAnswer(answer, to: sourceRevisionID, matching: previous,
                                        colors: &startedColors, materials: &startedMaterials)
                self.addProjectMaterials(answer.materials.definitions)
                self.showEarlierAnswer(answer, additions: answer.additions, demonstrations: self.answerDemonstrations(
                    answer.demonstrations, revisionID: sourceRevisionID, model: previous))
            }
            do {
                activity = "Reading referenced source files…"
                runningCodexSelection = modelStatus
                // Snapshot only explicit source-file references. The agent
                // chooses whether to inspect directories or invoke a converter.
                let sourceURLs = unpreparedSources(for: request).map(\.url)
                let read = try await Task.detached(priority: .userInitiated) { try SourceImport.load(urls: sourceURLs) }.value
                guard operationID == token else { return }
                try Task.checkCancellation()
                let sources = try Self.mergedSources(attached, read)
                if let index = messages.firstIndex(where: { $0.id == userMessage.id }) {
                    messages[index].attachments = sources.isEmpty ? nil : sources
                }
                autosave()
                guard vendor.resolveExecutable(path) != nil else { throw LADError.message(vendor.setupMessage) }
                let result = try await codex.generate(vendor: vendor, project: agentConversationKey, prompt: text, importing: text != request.content, current: previous, history: history, attachments: sources, partLayout: previousLayout, partColors: previousColors,
                                                    materials: materialContext, executable: path, model: modelName, reasoningEffort: effort, onProgress: progress,
                                                    onMessage: { commentary("project", $0) }, onActivity: { toolActivity("project", $0) },
                                                    python: runtime, threads: cores, engine: engine, currentPreview: previousPreview,
                                                    hiddenSolids: previousHiddenSolids, solidColors: previousSolidColors,
                                                    onSteeringAvailability: { [weak self] available in
                    Task { @MainActor in
                        guard let self, self.operationID == token else { return }
                        self.setSteeringAvailable(available)
                    }
                }, requestView: request.requestView, requestViewModel: requestViewModel, revisionModels: revisionModels, versions: versions,
                   permissionController: permissions, permissionDesign: permissionDesign, networkAccess: networkAccess,
                   onPermissionPending: { [weak self] pending in self?.setAwaitingAgentPermission(pending, token: token) },
                   library: libraryConnection(), onAnswer: showAnswer)
                // Take the single-use validated geometry before any early exit,
                // so the service never retains it past this request.
                var validatedPreview: PreviewMesh?, validatedPrintPreview: PreviewMesh?
                if case .ready(let candidate) = result {
                    (validatedPreview, validatedPrintPreview) = codex.validatedPreviews(for: candidate)
                }
                guard operationID == token else { return }
                drainGenerationFeedback(feedback, token: token)
                try Task.checkCancellation()
                var spec: ModelSpec
                var followUp = codex.followUp
                switch result {
                case .ready(let project): spec = project
                case .response(let message):
                    try applyAgentPartColorChanges(codex.partColorChanges, to: sourceRevisionID,
                                                  matching: previous, startedWith: startedColors)
                    try applyAgentPartMaterialChanges(codex.partMaterialPatch.changes, to: sourceRevisionID,
                                                      matching: previous, startedWith: startedMaterials)
                    addProjectMaterials(codex.partMaterialPatch.definitions)
                    finishConversationResponse(message, demonstrations: answerDemonstrations(codex.demonstrations,
                                                                                             revisionID: sourceRevisionID, model: previous),
                                               images: codex.responseImages,
                                               libraryDocuments: codex.responseLibraryDocuments)
                    return
                }
                activity = "Building solid geometry…"
                var preview: PreviewMesh
                var printPreview: PreviewMesh?
                // Documents the first attempt added stay with the response after a
                // repair, and its images stay attached for the repair to keep.
                var earlierLibraryDocuments: [UUID] = []
                do {
                    if let validated = validatedPreview {
                        if validated.pendingValidationHash != nil {
                            recordTaskEvent(ProjectActivityEvent(id: "final:validation", category: "validation",
                                title: "Validate final CAD program", status: "running"))
                        }
                        preview = try await engine.verified(validated, python: runtime, threads: cores)
                        recordTaskEvent(ProjectActivityEvent(id: "final:validation", category: "validation",
                            title: "Final design matches validated CAD geometry", status: "completed",
                            output: "Reused the geometry built through LAD tools; no additional program replay was needed."))
                    } else {
                        recordTaskEvent(ProjectActivityEvent(id: "final:validation", category: "validation",
                            title: "Validate final CAD program", status: "running"))
                        preview = try await engine.buildPreview(spec, python: runtime, threads: cores, checking: true)
                        recordTaskEvent(ProjectActivityEvent(id: "final:validation", category: "validation",
                            title: "Validate final CAD program", status: "completed",
                            output: "\(preview.solids) valid solids; \(preview.faces) faces; volume \(preview.volume) mm³."))
                    }
                    guard operationID == token else { return }
                    try Task.checkCancellation()
                    printPreview = try await validatedPrintVersion(of: spec, design: preview, reusing: validatedPrintPreview,
                                                                   python: runtime, threads: cores)
                    guard operationID == token else { return }
                    try Task.checkCancellation()
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    guard operationID == token else { return }
                    try Task.checkCancellation()
                    // Repair only a design the worker ran and rejected; runtime,
                    // sandbox, time-limit and engine failures stand as they are.
                    guard let failure = error as? EngineBuildFailure, failure.isRepairable else { throw error }
                    if case .stopped = followUp?.outcome { throw CancellationError() }
                    recordTaskEvent(ProjectActivityEvent(id: "final:validation", category: "validation",
                        title: "Final CAD validation failed", status: "failed", output: failure.message))
                    messages.append(Self.statusMessage(about: failure) { "CAD validation failed: \($0)\nRepairing the design (one attempt)." })
                    activity = "Repairing the geometry…"
                    autosave()
                    let earlierImages = codex.responseImages
                    let stagedColors = codex.partColorChanges, stagedMaterials = codex.partMaterialPatch
                    let repairRequest = """
                    Repair the current design for the original request below. The CAD engine rejected its CadQuery program.

                    Original request: \(text)
                    CAD validation error: \(EngineFailureDiagnostic.repairText(for: failure))

                    Preserve the intended shape and dimensions. Fix or simplify the failing operations and return the complete replacement design.
                    """ + CodexService.stagedWork(colors: stagedColors, materials: stagedMaterials, images: earlierImages,
                                                  demonstrations: codex.demonstrations)
                    earlierLibraryDocuments = codex.responseLibraryDocuments
                    let earlierAdditions = additionalMessageIDs.count
                    let repairResult = try await codex.generate(vendor: vendor, project: agentConversationKey, prompt: repairRequest, repairing: true, current: spec, history: messages, attachments: sources, partLayout: previousLayout, partColors: previousColors,
                                                     materials: materialContext, executable: path, model: modelName, reasoningEffort: effort, onProgress: progress,
                                                     onMessage: { commentary("repair", $0) }, onActivity: { toolActivity("repair", $0) },
                                                     python: runtime, threads: cores, engine: engine,
                                                     hiddenSolids: previousHiddenSolids, solidColors: previousSolidColors,
                                                     onSteeringAvailability: { [weak self] available in
                        Task { @MainActor in
                            guard let self, self.operationID == token else { return }
                            self.setSteeringAvailable(available)
                        }
                    }, requestView: request.requestView, requestViewModel: requestViewModel, revisionModels: revisionModels, versions: versions,
                       permissionController: permissions, permissionDesign: permissionDesign, networkAccess: networkAccess,
                       onPermissionPending: { [weak self] pending in self?.setAwaitingAgentPermission(pending, token: token) },
                       library: libraryConnection(), attachedImages: earlierImages,
                       stagedColors: stagedColors, stagedMaterials: stagedMaterials, onAnswer: { [weak self] answer in
                        guard let self, self.operationID == token else { return }
                        self.drainGenerationFeedback(feedback, token: token)
                        self.addProjectMaterials(answer.materials.definitions)
                        self.showEarlierAnswer(answer, additions: earlierAdditions + answer.additions)
                    })
                    if case .ready(let candidate) = repairResult {
                        (validatedPreview, validatedPrintPreview) = codex.validatedPreviews(for: candidate)
                    }
                    guard operationID == token else { return }
                    drainGenerationFeedback(feedback, token: token)
                    try Task.checkCancellation()
                    // The repaired design follows all that was said before the repair.
                    followUp?.additions = .max
                    if var later = codex.followUp { later.additions += earlierAdditions; followUp = later }
                    switch repairResult {
                    case .ready(let project): spec = project
                    case .response(let message):
                        // Colors, materials and demonstrations of this turn's current
                        // design are the rejected one's, not the previous version's.
                        addProjectMaterials(codex.partMaterialPatch.definitions)
                        finishConversationResponse(message, images: codex.responseImages,
                                                   libraryDocuments: responseLibraryDocuments(after: earlierLibraryDocuments))
                        return
                    }
                    activity = "Validating the repaired geometry…"
                    if let validated = validatedPreview { preview = try await engine.verified(validated, python: runtime, threads: cores) }
                    else { preview = try await engine.buildPreview(spec, python: runtime, threads: cores, checking: true) }
                    guard operationID == token else { return }
                    try Task.checkCancellation()
                    printPreview = try await validatedPrintVersion(of: spec, design: preview, reusing: validatedPrintPreview,
                                                                   python: runtime, threads: cores)
                    guard operationID == token else { return }
                    try Task.checkCancellation()
                    messages.append(ChatMessage(role: "system", content: "CAD repair passed solid geometry validation."))
                    recordTaskEvent(ProjectActivityEvent(id: "repair:validation", category: "validation",
                        title: "Repaired design passed CAD validation", status: "completed",
                        output: "\(preview.solids) valid solids; \(preview.faces) faces; volume \(preview.volume) mm³."))
                    autosave()
                }
                guard operationID == token else { return }
                try Task.checkCancellation()
                let sourceRevision = revisions.first(where: { $0.id == sourceRevisionID })
                if let previous, sourceRevision?.model != previous {
                    throw LADError.message("The original design version changed before the update could be applied.")
                }
                let liveLayout = sourceRevision?.partLayout ?? previousLayout
                let liveHidden = Set(sourceRevision?.hiddenSolids ?? [])
                let hiddenIDs = sourceRevision?.hiddenSolids == nil ? previouslyHidden : Set(liveLayout.nodes.flatMap(\.flattened).filter {
                    !$0.solidIndices.isEmpty && Set($0.solidIndices).isSubset(of: liveHidden)
                }.map(\.id))
                // The printing views and export reuse the validated printing version.
                if let printPreview {
                    printVersions[Self.printKey(preview)] = printPreview
                    storeViewportGeometry(printPreview, for: spec, print: true)
                }
                try commit(spec, preview: preview, previousLayout: liveLayout, previouslyHidden: hiddenIDs, userMessageID: userMessage.id,
                           previousColors: Self.completePartColors(in: liveLayout.nodes, stored: sourceRevision?.partColors ?? [:]),
                           colorChanges: codex.partColorChanges,
                           startedColors: startedColors, materials: codex.partMaterialPatch,
                           previousMaterials: sourceRevision?.partMaterials ?? [:], startedMaterials: startedMaterials,
                           demonstrations: codex.demonstrations, images: codex.responseImages,
                           libraryDocuments: responseLibraryDocuments(after: earlierLibraryDocuments), followUp: followUp)
            } catch is CancellationError {
                if operationID == token {
                    queuePaused = true; queueCanAdvance = false
                    setSteeringAvailable(false)
                    finishGenerationFeedback()
                    finishTaskAudit(status: "canceled")
                    messages.append(ChatMessage(role: "system", content: Self.canceledRequestNote))
                    isWorking = false; activity = "Canceled"; operation = nil
                    autosave()
                }
            } catch {
                guard operationID == token else { return }
                queuePaused = true; queueCanAdvance = false
                queuePauseReason = error.localizedDescription
                setSteeringAvailable(false)
                finishGenerationFeedback()
                recordTaskEvent(ProjectActivityEvent(id: "task:failure", category: "diagnostic",
                    title: "Design task failed", status: "failed", output: error.localizedDescription))
                finishTaskAudit(status: "failed")
                self.error = error.localizedDescription
                self.messages.append(Self.statusMessage(about: error) { "Design could not be completed: \($0)" })
                self.activity = "Design needs attention"; self.isWorking = false; self.operation = nil
                self.autosave()
            }
        }
    }

    /// A status message about a failure, which the agent reads in the words LAD has for it.
    private static func statusMessage(about failure: any Error, _ text: (String) -> String) -> ChatMessage {
        let content = text(EngineFailureDiagnostic.conversationText(for: failure))
        let agentContent = text(EngineFailureDiagnostic.repairText(for: failure))
        return ChatMessage(role: "system", content: content, agentContent: agentContent == content ? nil : agentContent)
    }

    /// An answer's demonstrations belong to the unchanged version it answered
    /// about, while that version still has the design the agent saw.
    private func answerDemonstrations(_ demonstrations: [ProjectDemonstration], revisionID: UUID?,
                                      model: ModelSpec?) -> [ProjectDemonstration] {
        guard let revisionID, let model, revisions.first(where: { $0.id == revisionID })?.model == model else { return [] }
        return demonstrations.map { var bound = $0; bound.revisionID = revisionID; return bound }
    }

    private var additionalMessageIDs: [UUID] {
        projectActivity.activeTaskID.flatMap { projectActivity.task(id: $0) }?.additionalUserMessageIDs ?? []
    }

    /// Where a response that takes some of the running request's additions into
    /// account belongs: before the first one it does not.
    private func responseIndex(additions: Int) -> Int {
        let messageIDs = additionalMessageIDs
        guard additions < messageIDs.count else { return messages.endIndex }
        return messages.firstIndex { $0.id == messageIDs[additions] } ?? messages.endIndex
    }

    /// Applies what an answer staged on the current design at once, so that it
    /// stands whatever becomes of the rest of the request.
    private func applyEarlierAnswer(_ answer: AgentAnswer, to revisionID: UUID?, matching source: ModelSpec?,
                                    colors: inout [String: PartColor], materials: inout [String: PartMaterial]) {
        func state() -> (colors: [String: PartColor], materials: [String: PartMaterial]) {
            guard let revision = revisions.first(where: { $0.id == revisionID }) else { return ([:], [:]) }
            let nodes = revision.partLayout?.nodes ?? revision.parts ?? revision.preview.map(Self.defaultParts(for:)) ?? []
            return (Self.completePartColors(in: nodes, stored: revision.partColors ?? [:]), revision.partMaterials ?? [:])
        }
        let before = state()
        try? applyAgentPartColorChanges(answer.colorChanges, to: revisionID, matching: source, startedWith: colors)
        try? applyAgentPartMaterialChanges(answer.materials.changes, to: revisionID, matching: source, startedWith: materials)
        let after = state()
        for id in answer.colorChanges.map(\.partID) where before.colors[id] == colors[id] { colors[id] = after.colors[id] }
        for id in answer.materials.changes.map(\.partID) where before.materials[id] == materials[id] { materials[id] = after.materials[id] }
    }

    /// Shows a response the agent completed before going on with the request.
    private func showEarlierAnswer(_ answer: AgentAnswer, additions: Int, demonstrations: [ProjectDemonstration] = []) {
        messages.insert(answerMessage(answer.message, demonstrations: demonstrations, images: answer.images,
                                      libraryDocuments: answer.libraryDocuments), at: responseIndex(additions: additions))
        autosave()
    }

    private func answerMessage(_ text: String, demonstrations: [ProjectDemonstration], images: [SourceAttachment],
                               libraryDocuments: [UUID]) -> ChatMessage {
        let (content, attachments) = keepingImages(images, of: text)
        return ChatMessage(role: "assistant", content: content, attachments: attachments,
                           phase: "response", demonstrations: demonstrations.isEmpty ? nil : demonstrations,
                           libraryDocumentIDs: libraryDocuments.isEmpty ? nil : libraryDocuments)
    }

    private func finishConversationResponse(_ response: String, demonstrations: [ProjectDemonstration] = [],
                                            images: [SourceAttachment] = [], libraryDocuments: [UUID] = []) {
        // A question or explanation completes the turn without replacing the
        // design. Keep pending work paused so the next composer submission can
        // answer this response before unrelated queued refinements continue.
        queuePaused = true; queueCanAdvance = false; queuePauseReason = nil
        setSteeringAvailable(false)
        finishGenerationFeedback()
        finishTaskAudit(status: "completed")
        messages.append(answerMessage(response, demonstrations: demonstrations, images: images, libraryDocuments: libraryDocuments))
        error = nil; activity = "Ready"; isWorking = false; operation = nil
        autosave()
    }

    private func commit(_ spec: ModelSpec, preview: PreviewMesh, previousLayout: PartLayout? = nil, previouslyHidden: Set<String> = [], userMessageID: UUID, previousColors: [String: PartColor] = [:], colorChanges: [CADPartColorChange] = [], startedColors: [String: PartColor] = [:],
                        materials: CADPartMaterialPatch = CADPartMaterialPatch(), previousMaterials: [String: PartMaterial] = [:],
                        startedMaterials: [String: PartMaterial] = [:], demonstrations: [ProjectDemonstration] = [],
                        images: [SourceAttachment] = [], libraryDocuments: [UUID] = [], followUp: AgentFollowUp? = nil) throws {
        var response = ChatMessage(role: "assistant", content: spec.summary + "\n\nDesign ready.", phase: "final_answer",
                                   libraryDocumentIDs: libraryDocuments.isEmpty ? nil : libraryDocuments)
        let revisionID = try appendValidatedRevision(spec, preview: preview, previousLayout: previousLayout,
            previouslyHidden: previouslyHidden, previousColors: previousColors, colorChanges: colorChanges,
            startedColors: startedColors, materialChanges: materials.changes, previousMaterials: previousMaterials,
            startedMaterials: startedMaterials, date: response.date, userMessageID: userMessageID, responseMessageID: response.id)
        // A design response's demonstrations belong to the version it made.
        if !demonstrations.isEmpty {
            response.demonstrations = demonstrations.map { var bound = $0; bound.revisionID = revisionID; return bound }
        }
        addProjectMaterials(materials.definitions)
        finishGenerationFeedback()
        (response.content, response.attachments) = keepingImages(images, of: response.content)
        messages.insert(response, at: responseIndex(additions: followUp?.additions ?? .max))
        activity = "Ready"; isWorking = false; operation = nil; error = nil
        setSteeringAvailable(false)
        queueCanAdvance = followUp == nil
        if let followUp { finishFollowUp(followUp.outcome) }
        finishTaskAudit(status: "completed")
        autosave()
        drainQueueIfPossible()
    }

    /// After a design whose agent went on to added information, pending work
    /// waits: a later answer can need a reply, and unprocessed information can
    /// need to be sent again.
    private func finishFollowUp(_ outcome: AgentFollowUp.Outcome) {
        queuePaused = true; queuePauseReason = nil
        switch outcome {
        case .answered: break
        case .stopped:
            messages.append(ChatMessage(role: "system", content: "Generation canceled. The finished design was saved; the information added after it was not processed."))
        case .failed(let failure):
            let message = Self.statusMessage(about: failure) {
                "The finished design was saved, but the information added after it could not be processed: \($0)"
            }
            queuePauseReason = message.content; error = message.content; activity = "Design needs attention"
            recordTaskEvent(ProjectActivityEvent(id: "task:failure", category: "diagnostic",
                title: "Added information not processed", status: "failed", output: failure.localizedDescription))
            messages.append(message)
        }
    }

    /// Both agent entry points publish through the same revision transaction.
    /// Callers own task completion; this operation never finishes another task.
    @discardableResult
    private func appendValidatedRevision(_ spec: ModelSpec, preview: PreviewMesh, previousLayout: PartLayout?,
        previouslyHidden: Set<String>, previousColors: [String: PartColor], colorChanges: [CADPartColorChange],
        startedColors: [String: PartColor], materialChanges: [CADPartMaterialChange] = [],
        previousMaterials: [String: PartMaterial] = [:], startedMaterials: [String: PartMaterial] = [:],
        date: Date = Date(), userMessageID: UUID? = nil, responseMessageID: UUID? = nil) throws -> UUID {
        let defaults = Self.defaultParts(for: preview)
        let layout = previousLayout?.reconciled(with: defaults, allowingPlacementChanges: Set(spec.reorganizePartIDs ?? [])) ?? PartLayout(nodes: defaults)
        try ProjectStore.validatePartHierarchy(layout.nodes, solidCount: preview.solids)
        let colors = try Self.partColors(applying: colorChanges, in: layout.nodes,
                                        current: previousColors, startedWith: startedColors)
        let materials = try PartMaterialState.applyingAgentChanges(materialChanges, in: layout.nodes,
                                                                   current: previousMaterials, startedWith: startedMaterials)
        let hidden = Set(layout.nodes.flatMap(\.flattened).filter { previouslyHidden.contains($0.id) }.flatMap(\.solidIndices))
        var revision = ProjectRevision(model: spec, date: date, preview: preview, partLayout: layout, hiddenSolids: hidden.sorted(), parts: defaults, runtime: preview.runtime,
                                      userMessageID: userMessageID, responseMessageID: responseMessageID,
                                      partColors: colors.isEmpty ? nil : colors, validatedHash: preview.validatedHash,
                                      jointPositions: preview.assemblyPose?.positions)
        revision.partMaterials = materials.isEmpty ? nil : materials
        try room(adding: spec).requireVersion()
        revisions.append(revision)
        projectActivity.measureRoom()
        selectedRevisionID = revision.id; builtRevisionID = revision.id
        mesh = preview; selectedSolids = []; selectedPartNodeIDs = []; hiddenSolids = hidden
        viewportCommand = ViewportCommand(.fit)
        storeViewportGeometry(preview, for: spec)
        return revision.id
    }

    private func drainGenerationFeedback(_ feedback: CodexConversationFeedback, token: UUID) {
        guard operationID == token, generationFeedback === feedback else { return }
        var conversation = messages
        let update = feedback.apply(to: &conversation, hasRoom: hasProgressRoom)
        if update.messagesChanged { messages = conversation }
        if let latestActivity = update.activity, activity != latestActivity { activity = latestActivity }
        for event in update.events { recordTaskEvent(event) }
    }

    /// Whether a conversation of a length takes another progress message and
    /// leaves the running request's result the room set aside for it.
    private func hasProgressRoom(_ messages: Int) -> Bool {
        messages < ProjectStore.maximumMessages - ProjectRoom.resultMessages && projectActivity.hasHistoryRoom()
    }

    private func updateSystemSleepPrevention() {
        systemSleepPrevention.isActive = generationFeedback != nil && !awaitingAgentPermission
    }

    private func setAwaitingAgentPermission(_ pending: Bool, token: UUID) {
        guard operationID == token, generationFeedback != nil else { return }
        awaitingAgentPermission = pending
        updateSystemSleepPrevention()
    }

    private func finishGenerationFeedback() {
        runningCodexSelection = nil
        defer { reservedFiles = [:] }
        guard let feedback = generationFeedback else { return }
        var conversation = messages
        let update = feedback.apply(to: &conversation, hasRoom: hasProgressRoom)
        if update.messagesChanged { messages = conversation }
        for event in update.events { recordTaskEvent(event) }
        feedback.close()
        generationFeedback = nil
    }

    func recordTaskEvent(_ incoming: ProjectActivityEvent) {
        projectActivity.record(incoming)
    }

    func recordTaskEvent(_ incoming: ProjectActivityEvent, taskID id: UUID) {
        projectActivity.record(incoming, taskID: id)
    }

    private func finishTaskAudit(status: String) {
        projectActivity.finishActive(status: status)
    }

    var isReadingPromptAttachments: Bool { isReadingDraftAttachments || isReadingQueuedAttachments }

    func attachSourceFiles() {
        guard acceptsInput, !isReadingPromptAttachments else { return }
        let editID = editingQueuedRequestID, session = projectSessionID
        let panel = NSOpenPanel()
        panel.title = "Attach images or CAD source"
        panel.allowedContentTypes = SourceImport.imageTypes + SourceImport.supportedExtensions.sorted().compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = true; panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        guard projectSessionID == session, editingQueuedRequestID == editID else { return }
        attachSourceFiles(urls: panel.urls)
    }

    func attachSourceFiles(urls: [URL]) {
        guard !urls.isEmpty else { return }
        readPromptAttachments(.files(urls))
    }

    func attachPromptImages(_ images: [PromptImagePayload]) {
        guard !images.isEmpty else { return }
        readPromptAttachments(.images(images))
    }

    @available(macOS 14.4, *)
    func attachScreenshot(in window: NSWindow) {
        guard acceptsInput else { return }
        let editID = editingQueuedRequestID, session = projectSessionID
        Task { [weak self] in
            do {
                guard let image = try await PromptScreenshot.capture(in: window),
                      let self, self.projectSessionID == session, self.editingQueuedRequestID == editID else { return }
                self.attachPromptImages([image])
            } catch {
                guard let self, self.projectSessionID == session else { return }
                self.error = error.localizedDescription
            }
        }
    }

    private func readPromptAttachments(_ input: PromptAttachmentInput) {
        guard acceptsInput else { return }
        guard promptAttachmentReads.count < SourceImport.maximumAttachmentCount else {
            error = "Too many attachments are being added. Wait for them to finish, then try again."
            return
        }
        promptAttachmentReads.append(input)
        isReadingDraftAttachments = editingQueuedRequestID == nil
        isReadingQueuedAttachments = editingQueuedRequestID != nil
        guard queuedAttachmentTask == nil else { return }
        let token = queuedAttachmentToken, session = projectSessionID, editID = editingQueuedRequestID
        queuedAttachmentTask = Task { [weak self] in
            while let self, self.projectSessionID == session, self.queuedAttachmentToken == token,
                  self.editingQueuedRequestID == editID, !Task.isCancelled, !self.promptAttachmentReads.isEmpty {
                let next = self.promptAttachmentReads.removeFirst()
                do {
                    let read = try await Task.detached(priority: .userInitiated) { try next.attachments() }.value
                    guard self.projectSessionID == session, self.queuedAttachmentToken == token,
                          self.editingQueuedRequestID == editID, !Task.isCancelled else { return }
                    let merged = try Self.mergedSources(self.pendingAttachments, read)
                    try self.room(adding: merged).requireFiles(for: "these attachments")
                    self.pendingAttachments = merged
                } catch {
                    guard self.projectSessionID == session, self.queuedAttachmentToken == token,
                          self.editingQueuedRequestID == editID, !Task.isCancelled else { return }
                    self.error = error.localizedDescription
                }
            }
            guard let self, self.projectSessionID == session, self.queuedAttachmentToken == token else { return }
            self.isReadingQueuedAttachments = false
            self.isReadingDraftAttachments = false
            self.queuedAttachmentTask = nil
        }
    }

    private func waitForPromptAttachments() async {
        while let task = queuedAttachmentTask { await task.value }
    }

    private func cancelQueuedAttachmentRead() {
        queuedAttachmentTask?.cancel(); queuedAttachmentTask = nil
        queuedAttachmentToken = UUID()
        promptAttachmentReads = []
        isReadingQueuedAttachments = false
        isReadingDraftAttachments = false
    }

    func removeAttachment(id: UUID) { pendingAttachments.removeAll { $0.id == id } }

    private var selectedPartLayout: PartLayout {
        revisions.first(where: { $0.id == selectedRevisionID })?.partLayout ?? PartLayout(nodes: partTree)
    }

    var collapsedPartFolderIDs: Set<String> { Set(selectedPartLayout.collapsedNodeIDs) }

    private var hiddenPartIDs: Set<String> { partIDs(hiddenBy: hiddenSolids) }

    private func partIDs(hiddenBy solids: Set<Int>) -> Set<String> {
        Set(partTree.flatMap(\.flattened).filter { !$0.solidIndices.isEmpty && Set($0.solidIndices).isSubset(of: solids) }.map(\.id))
    }

    func selectParts(_ solids: Set<Int>, extending: Bool = false) {
        guard allowsSelectionChanges else { return }
        pendingRequestSelection = nil
        let valid = solids.intersection(Set(0..<currentSolidCount))
        selectedSolids = extending ? selectedSolids.symmetricDifference(valid) : valid
        selectedPartNodeIDs = PartSelection.nodeIDs(for: selectedSolids, keeping: [], in: partTree)
    }

    func selectPartNodes(_ ids: Set<String>, extending: Bool = false) {
        guard allowsSelectionChanges else { return }
        pendingRequestSelection = nil
        let nodes = partTree.flatMap(\.flattened)
        let valid = ids.intersection(Set(nodes.map(\.id)))
        let clickedSolids = Set(nodes.filter { valid.contains($0.id) }.flatMap { $0.allSolidIndices })
        var preferred = valid
        if extending {
            preferred.formUnion(selectedPartNodeIDs)
            for node in nodes where valid.contains(node.id) && node.allSolidIndices.isEmpty && selectedPartNodeIDs.contains(node.id) {
                preferred.remove(node.id)
            }
            if !clickedSolids.isEmpty && clickedSolids.isSubset(of: selectedSolids) { selectedSolids.subtract(clickedSolids) }
            else { selectedSolids.formUnion(clickedSolids) }
        } else { selectedSolids = clickedSolids }
        selectedPartNodeIDs = PartSelection.nodeIDs(for: selectedSolids, keeping: preferred, in: partTree)
    }

    func togglePartNode(_ id: String, extendingRange: Bool = false) {
        guard allowsSelectionChanges else { return }
        pendingRequestSelection = nil
        guard extendingRange else { selectPartNodes([id], extending: true); return }
        let tree = partTree
        let range = PartSelection.range(toggling: id, in: tree,
                                        collapsedNodeIDs: Set(selectedPartLayout.collapsedNodeIDs),
                                        selectedSolids: selectedSolids, selectedNodeIDs: selectedPartNodeIDs)
        guard let clicked = range.first(where: { $0.id == id }) else {
            selectPartNodes([id], extending: true)
            return
        }
        let solids = Set(range.flatMap(\.allSolidIndices))
        let ids = Set(range.map(\.id))
        let deselecting = PartSelectionPresentation(solidIndices: clicked.allSolidIndices, selectedSolids: selectedSolids,
                                                   featureSelectedSolids: [], explicitlySelected: selectedPartNodeIDs.contains(id)).isFull
        let preferred = deselecting ? selectedPartNodeIDs.subtracting(range.flatMap(\.allNodeIDs)) : selectedPartNodeIDs.union(ids)
        if deselecting { selectedSolids.subtract(solids) }
        else { selectedSolids.formUnion(solids) }
        selectedPartNodeIDs = PartSelection.nodeIDs(for: selectedSolids, keeping: preferred, in: tree)
    }

    func selectFeatures(_ features: [CADFeatureID]) {
        guard allowsSelectionChanges else { return }
        pendingRequestSelection = nil
        guard let preview = displayedMesh, let topology = preview.topology else { return }
        var seen = Set<CADFeatureID>()
        let valid = features.filter {
            seen.insert($0).inserted && topology.contains($0) && !hiddenSolids.contains($0.solidIndex)
        }
        let geometry = displayedFeatureGeometry(preview)
        selectedFeaturesGeometry = geometry
        featureSelectionOrigin = valid.isEmpty ? nil : FeatureSelectionOrigin(geometry: geometry, features: valid)
        selectedFeatures = valid
    }

    func clearSelections() {
        guard allowsSelectionChanges else { return }
        deselectAll()
    }

    /// The shown demonstration's highlighted parts and features that the
    /// user's selection lacks and can hold: none on a part the user hid.
    private var demonstrationHighlightAdditions: (solids: Set<Int>, features: [CADFeatureID]) {
        guard let highlight = demonstrationDisplay?.highlight else { return ([], []) }
        let solids = highlight.solids.intersection(Set(0..<currentSolidCount)).subtracting(hiddenSolids).subtracting(selectedSolids)
        let topology = displayedMesh?.topology, selected = Set(selectedFeatures)
        let features = highlight.features.filter {
            !selected.contains($0) && !hiddenSolids.contains($0.solidIndex) && topology?.contains($0) == true
        }
        return (solids, features)
    }

    var canAddDemonstrationHighlightToSelection: Bool {
        let additions = demonstrationHighlightAdditions
        return allowsSelectionChanges && (!additions.solids.isEmpty || !additions.features.isEmpty)
    }

    /// Adds the parts and features the shown demonstration highlights to
    /// the user's selection, after what it holds.
    func addDemonstrationHighlightToSelection() {
        let additions = demonstrationHighlightAdditions
        guard allowsSelectionChanges, !additions.solids.isEmpty || !additions.features.isEmpty else { return }
        pendingRequestSelection = nil
        if !additions.solids.isEmpty {
            selectedSolids.formUnion(additions.solids)
            selectedPartNodeIDs = PartSelection.nodeIDs(for: selectedSolids, keeping: selectedPartNodeIDs, in: partTree)
        }
        if !additions.features.isEmpty { selectFeatures(selectedFeatures + additions.features) }
    }

    /// Hidden parts leave the selection even while it cannot otherwise change.
    private func deselectAll() {
        pendingRequestSelection = nil
        selectedSolids = []
        selectedPartNodeIDs = []
        featureSelectionOrigin = nil
        selectedFeatures = []
        refreshMeasurements()
    }

    private func displayedFeatureGeometry(_ preview: PreviewMesh) -> FeatureSelectionGeometry {
        FeatureSelectionGeometry(preview: preview, printVersion: showsPrintView && printVersionView)
    }

    /// Select the displayed geometry's counterparts of the user's features
    /// when the design and its printing version replace each other. Solid
    /// indices identify the same parts in both.
    private func showFeatureSelection() {
        guard let preview = displayedMesh else { return }
        let shown = displayedFeatureGeometry(preview)
        let changed = selectedFeaturesGeometry.map { Self.printKey($0.preview) } != Self.printKey(preview)
        selectedFeaturesGeometry = shown
        guard changed else { return }
        guard let origin = featureSelectionOrigin else { selectedFeatures = []; return }
        var features: [CADFeatureID] = []
        if Self.printKey(origin.geometry.preview) == Self.printKey(preview) {
            features = origin.features
        } else if let source = origin.geometry.preview.topology, let target = preview.topology {
            features = CADFeatureCorrespondence.features(origin.features, from: source, to: target)
        }
        selectedFeatures = features.filter { !hiddenSolids.contains($0.solidIndex) }
    }

    private func cancelMeasurement() {
        interruptMeasurement()
        isMeasuring = false
    }

    /// Ends the work alone; `continueShowing` measures again.
    private func interruptMeasurement() {
        measurementTask?.cancel()
        measurementTask = nil
        measurementToken = UUID()
    }

    /// `leaving` the design ends what is being typed and dragged.
    private func finishAssemblyMotion(leaving: Bool = false) async {
        if leaving {
            applyJointPositionEdit()
            if isGrabbingAssembly { cancelAssemblyGrab() }
        }
        await assemblyMotionTask?.value
        // One worker drains the latest queued pointer target through mouse-up.
        await assemblyGrabTask?.value
    }

    func beginAssemblyGrab(ownerID: UUID, solidIndex: Int, point: [Double], projection: AssemblyGrabProjection) -> Bool {
        guard canManipulateAssembly, assemblyGrabSession == nil,
              !hiddenSolids.contains(solidIndex), let preview = mesh, (0..<preview.solids).contains(solidIndex),
              let motion = preview.assemblyMotion, let pose = assemblyPose, let revisionID = selectedRevisionID else { return false }
        do {
            guard let context = try motion.prepareGrab(parts: preview.parts ?? partTree, positions: pose.positions,
                                                       solidIndex: solidIndex, point: point, projection: projection) else { return false }
            assemblyGrabSession = AssemblyGrabSession(ownerID: ownerID, revisionID: revisionID,
                projectSessionID: projectSessionID, geometryToken: assemblyMotionToken, solidIndex: solidIndex, context: context)
            isGrabbingAssembly = true
            assemblyMotionError = nil
            return true
        } catch {
            assemblyMotionError = error.localizedDescription
            return false
        }
    }

    func moveAssemblyGrab(ownerID: UUID, screenPoint: [Double]) {
        guard let session = assemblyGrabSession, session.ownerID == ownerID, !session.ended,
              canManipulateAssembly, screenPoint.count == 2,
              screenPoint.allSatisfy({ $0.isFinite && abs($0) <= 1e9 }), session.lastTarget != screenPoint else { return }
        session.lastTarget = screenPoint
        session.pendingTarget = screenPoint
        if assemblyGrabTask == nil { startAssemblyGrabWorker(session) }
    }

    func endAssemblyGrab(ownerID: UUID) {
        guard let session = assemblyGrabSession, session.ownerID == ownerID, !session.ended else { return }
        session.ended = true
        isGrabbingAssembly = false
        if assemblyGrabTask == nil { assemblyGrabSession = nil }
    }

    func cancelAssemblyGrab(ownerID: UUID? = nil) {
        guard let session = assemblyGrabSession, ownerID == nil || session.ownerID == ownerID else { return }
        assemblyGrabSession = nil
        assemblyGrabTask?.cancel(); assemblyGrabTask = nil
        isGrabbingAssembly = false
        if assemblyMotionTask == nil { isSolvingAssembly = false }
        requestedJointPositions = assemblyPose?.positions ?? [:]
    }

    private func isCurrentAssemblyGrab(_ session: AssemblyGrabSession) -> Bool {
        assemblyGrabSession === session && projectSessionID == session.projectSessionID &&
            selectedRevisionID == session.revisionID && assemblyMotionToken == session.geometryToken && !workBlocksAssemblyGrab
    }

    private func startAssemblyGrabWorker(_ session: AssemblyGrabSession) {
        isSolvingAssembly = true
        assemblyGrabTask = Task { [weak self] in
            // The grab goes on from a position set just before it.
            let solving = self?.assemblyMotionTask
            await solving?.value
            if let self, self.isCurrentAssemblyGrab(session) { self.isSolvingAssembly = true }
            while let self, self.isCurrentAssemblyGrab(session), !Task.isCancelled {
                guard let target = session.pendingTarget else {
                    self.assemblyGrabTask = nil
                    self.isSolvingAssembly = false
                    if session.ended { self.assemblyGrabSession = nil }
                    return
                }
                session.pendingTarget = nil
                let context = session.context, positions = self.assemblyPose?.positions ?? [:]
                let solver = self.assemblyGrabSolver
                let calculation = Task.detached(priority: .userInitiated) { try await solver(context, positions, target) }
                do {
                    let pose = try await withTaskCancellationHandler { try await calculation.value }
                        onCancel: { calculation.cancel() }
                    guard self.isCurrentAssemblyGrab(session), !Task.isCancelled else { return }
                    self.acceptAssemblyPose(pose, revisionID: session.revisionID, grab: session)
                } catch is CancellationError {
                    if self.isCurrentAssemblyGrab(session) { self.cancelAssemblyGrab(ownerID: session.ownerID) }
                    return
                } catch {
                    guard self.isCurrentAssemblyGrab(session), !Task.isCancelled else { return }
                    self.assemblyMotionError = error.localizedDescription
                    // Retain the last valid pose and allow the next cursor
                    // target to recover without abandoning the grab.
                }
            }
        }
    }

    private func acceptAssemblyPose(_ pose: AssemblyPose, revisionID: UUID, fit: Bool = false, restoring: Bool = false,
                                    grab: AssemblyGrabSession? = nil) {
        assemblyMotionError = nil; restoringJointPositions = nil
        requestedJointPositions = pose.positions
        if assemblyPose != pose {
            assemblyPose = pose
            agentStateGeneration &+= 1
            refreshMeasurements()
        }
        if fit, let action = viewportFit(for: revisionID) { viewportCommand = ViewportCommand(action) }
        if let grab { grab.reachedPositions = pose.positions }
        else { recordJointPositions(pose.positions, in: revisionID, restoring: restoring) }
    }

    /// How the viewport frames a version's newly solved saved pose: the view
    /// a demonstration's Stop gave back stays, and a scripted camera stands,
    /// leaving the user's camera for when the demonstration ends.
    private func viewportFit(for revisionID: UUID) -> ViewportCommand.Action? {
        if let back = demonstrationReturnCamera, back.revisionID == revisionID { return back.action }
        if demonstrationDisplay?.demonstration.scripts(.camera) == true || pendingDemonstrationStart != nil { return nil }
        return .fit
    }

    private func recordJointPositions(_ positions: [String: Double], in revisionID: UUID, restoring: Bool = false) {
        guard let index = revisions.firstIndex(where: { $0.id == revisionID }),
              revisions[index].jointPositions != positions else { return }
        if restoring { updateSavedRevision(revisionID, \.jointPositions, from: revisions[index].jointPositions, to: positions) }
        revisions[index].jointPositions = positions
        if restoring { autosaveDerived() } else { scheduleDebouncedAutosave() }
    }

    /// A value LAD worked out again for a version isn't a change to it.
    private func updateSavedRevision<Value: Equatable>(_ id: UUID, _ path: WritableKeyPath<ProjectRevision, Value>,
                                                       from previous: Value, to value: Value) {
        guard previous != value, let index = savedProject?.revisions.firstIndex(where: { $0.id == id }),
              savedProject?.revisions[index][keyPath: path] == previous else { return }
        savedProject?.revisions[index][keyPath: path] = value
    }

    private func loadAssemblyPose() {
        cancelAssemblyGrab()
        assemblyMotionTask?.cancel(); assemblyMotionTask = nil
        assemblyMotionToken = UUID()
        isSolvingAssembly = false; assemblyMotionError = nil; restoringJointPositions = nil; jointPositionEdit = nil
        assemblyPose = mesh?.assemblyPose
        requestedJointPositions = assemblyPose?.positions ?? [:]
        guard let motion = mesh?.assemblyMotion else { return }
        let saved = revisions.first(where: { $0.id == selectedRevisionID })?.jointPositions
        if let saved, saved != assemblyPose?.positions {
            requestAssemblyPose(positions: saved, fit: true, restoring: true)
        } else if assemblyPose == nil {
            requestAssemblyPose(positions: Dictionary(uniqueKeysWithValues: motion.joints.map { ($0.id, $0.position) }),
                                fit: true, restoring: true)
        }
    }

    /// The shown position: a demonstration's while it scripts the pose. Its
    /// solved pose has a follower and a closed mechanism's joints where the
    /// viewport shows them, unlike positions eased between two steps.
    func jointPosition(_ joint: AssemblyJoint) -> Double {
        if demonstrationScriptedAspects.contains(.pose), let shown = demonstrationDisplay?.pose?.positions[joint.id] {
            return shown
        }
        return requestedJointPositions[joint.id] ?? assemblyPose?.positions[joint.id] ?? joint.position
    }

    func setJointPosition(_ id: String, to value: Double) {
        guard !isWorking, !demonstrationScriptedAspects.contains(.pose), value.isFinite, let motion = mesh?.assemblyMotion,
              motion.joints.contains(where: { $0.id == id && $0.type != .fixed }), motion.driver(of: id) == nil else { return }
        cancelAssemblyGrab()
        if jointPositionEdit?.joint == id { jointPositionEdit = nil }
        var positions = requestedJointPositions
        positions[id] = value
        requestAssemblyPose(positions: positions, moving: id)
    }

    /// Moves the joint to the position typed into its field, if there is one.
    func applyJointPositionEdit() {
        guard let edit = jointPositionEdit else { return }
        jointPositionEdit = nil
        if let position = edit.position { setJointPosition(edit.joint, to: position) }
    }

    func resetAssemblyMotion() {
        guard !isWorking, !demonstrationScriptedAspects.contains(.pose), let motion = mesh?.assemblyMotion else { return }
        cancelAssemblyGrab(); jointPositionEdit = nil
        requestAssemblyPose(positions: Dictionary(uniqueKeysWithValues: motion.joints.map { ($0.id, $0.position) }))
    }

    /// Shows the whole pose `positions` describe, or with a `moving` joint,
    /// the one the joints that differ lead to from the pose before.
    /// `restoring` shows the design's saved pose, which isn't a change to it.
    private func requestAssemblyPose(positions: [String: Double], moving: String? = nil, fit: Bool = false, restoring: Bool = false) {
        guard let preview = mesh, let motion = preview.assemblyMotion, let revisionID = selectedRevisionID else { return }
        assemblyMotionTask?.cancel()
        let token = UUID(); assemblyMotionToken = token
        requestedJointPositions = positions
        isSolvingAssembly = true; assemblyMotionError = nil
        if moving == nil { restoringJointPositions = positions }
        let parts = preview.parts ?? partTree, start = restoringJointPositions ?? assemblyPose?.positions ?? [:]
        let calculation = Task.detached(priority: .userInitiated) {
            guard let moving else { return try motion.solve(parts: parts, positions: positions) }
            return try motion.move(parts: parts, from: start, to: positions.filter { start[$0.key] != $0.value }, driving: moving)
        }
        assemblyMotionTask = Task { [weak self] in
            do {
                let pose = try await withTaskCancellationHandler { try await calculation.value }
                    onCancel: { calculation.cancel() }
                guard let self, self.assemblyMotionToken == token, self.selectedRevisionID == revisionID,
                      self.mesh?.stepPath == preview.stepPath, !Task.isCancelled else { return }
                self.isSolvingAssembly = false; self.assemblyMotionTask = nil
                let generation = self.agentStateGeneration
                self.acceptAssemblyPose(pose, revisionID: revisionID, fit: fit, restoring: restoring)
                if restoring { self.agentStateGeneration = generation }
            } catch is CancellationError {
            } catch {
                guard let self, self.assemblyMotionToken == token else { return }
                self.isSolvingAssembly = false; self.assemblyMotionTask = nil; self.restoringJointPositions = nil
                self.requestedJointPositions = self.assemblyPose?.positions ?? [:]
                self.assemblyMotionError = error.localizedDescription
            }
        }
    }

    // MARK: Demonstrations

    /// The design's demonstrations by version, as the conversation lists
    /// them alone.
    var demonstrationCatalog: ProjectDemonstrationCatalog {
        ProjectDemonstrationCatalog(messages: messages, revisions: revisions)
    }

    /// The demonstrations saved with an assistant response, in order.
    func demonstrations(forResponse messageID: UUID) -> [ProjectDemonstration] {
        messages.first { $0.id == messageID && $0.role == "assistant" }?.demonstrations ?? []
    }

    /// The demonstration at `index` among those saved with an assistant response.
    func demonstration(forResponse messageID: UUID, index: Int = 0) -> ProjectDemonstration? {
        let demonstrations = demonstrations(forResponse: messageID)
        return demonstrations.indices.contains(index) ? demonstrations[index] : nil
    }

    /// Whether `showDemonstration` can show one of the response's
    /// demonstrations now: its version's design, not a 3D printing view, is
    /// in the viewport.
    func canShowDemonstration(responseMessageID: UUID, index: Int = 0) -> Bool {
        guard let demonstration = demonstration(forResponse: responseMessageID, index: index) else { return false }
        return !demonstration.steps.isEmpty && displaysDesign(of: demonstration.revisionID)
    }

    private func displaysDesign(of revisionID: UUID) -> Bool {
        selectedRevisionID == revisionID && builtRevisionID == revisionID && mesh != nil && !showsPrintView
    }

    /// Shows one of a response's demonstrations at `time` seconds into its
    /// timeline, replacing any shown one. The viewport takes the scripted
    /// aspects from it and keeps everything else the user's; the user's
    /// selection, hidden parts, pose, section, colors and saved design never
    /// change, and no autosave, thumbnail or undo entry results. The first
    /// step eases in from the user's current camera, section and pose, or
    /// from what a replaced demonstration shows. Returns false when the
    /// demonstration's version is not displayed; switch to it first, as a
    /// request's version chip does. The demonstration ends by itself when its
    /// version leaves the viewport: another version, a 3D printing view, or
    /// a closed design.
    @discardableResult
    func showDemonstration(responseMessageID: UUID, index: Int = 0, at time: Double = 0) -> Bool {
        guard canShowDemonstration(responseMessageID: responseMessageID, index: index),
              let demonstration = demonstration(forResponse: responseMessageID, index: index) else { return false }
        // The viewport keeps holding the user's camera and section from one
        // demonstration to the next, which starts from what is shown.
        let entry = demonstrationDisplay.map(shownDemonstrationEntry) ?? ProjectDemonstrationEntry(
            camera: demonstrationEntryCamera(viewportView?.userCameraRig),
            section: viewportView?.userSectionPlane.map(ProjectRequestSection.init),
            jointPositions: requestedJointPositions)
        if demonstrationDisplay != nil { endDemonstration() }
        demonstrationEntry = entry
        let start = demonstration.moment(at: time)
        demonstrationDisplay = ProjectDemonstrationDisplay(responseMessageID: responseMessageID, index: index,
            demonstration: demonstration, moment: start, frame: demonstration.frame(at: start, entry: demonstrationEntry))
        refreshDemonstrationFrame(remapping: true)
        return true
    }

    /// Moves the shown demonstration to `moment` of its timeline.
    func setDemonstrationMoment(_ moment: ProjectDemonstrationMoment) {
        guard let display = demonstrationDisplay, moment != display.moment else { return }
        demonstrationDisplay?.moment = moment
        refreshDemonstrationFrame(remapping: false)
    }

    /// Ends the shown demonstration, or one waiting for its version. The
    /// viewport returns to the user's own state, moving back to the camera
    /// and section it held. Keeping the view
    /// instead makes the shown camera, section and pose the user's: the pose
    /// is recorded in the version like any pose change, and the caller turns
    /// Section View on or off to match the kept cut.
    func stopDemonstration(keepingView: Bool = false) {
        guard let display = demonstrationDisplay else {
            requestedDemonstrationStart = nil; demonstrationReturn = nil
            return
        }
        if keepingView {
            if display.demonstration.scripts(.camera) || display.demonstration.scripts(.section) {
                viewportView?.adoptDemonstrationView()
            }
            // Work that holds the design still leaves this pose alone: exports
            // write the design as built, and one built again takes it up.
            if let positions = display.frame.jointPositions, mesh?.assemblyMotion != nil,
               let revisionID = selectedRevisionID {
                if let pose = display.pose, display.poseRequest == positions {
                    assemblyMotionTask?.cancel(); assemblyMotionTask = nil
                    assemblyMotionToken = UUID(); isSolvingAssembly = false
                    acceptAssemblyPose(pose, revisionID: revisionID)
                } else {
                    requestAssemblyPose(positions: positions)
                }
            }
        }
        endDemonstration()
    }

    private func endDemonstration() {
        demonstrationClock?.cancel(); demonstrationClock = nil
        requestedDemonstrationStart = nil; demonstrationReturn = nil
        demonstrationPoseTask?.cancel(); demonstrationPoseTask = nil
        demonstrationPoseRequest = nil; demonstrationPoseRequested = nil
        let posed = demonstrationDisplay?.pose != nil
        demonstrationDisplay = nil; demonstrationVersion = nil
        demonstrationEntry = ProjectDemonstrationEntry()
        if posed { refreshMeasurements() }
    }

    /// A rebuilt display of the same version maps the demonstration's parts
    /// and features again; no displayed design ends it.
    private func refreshDemonstrationGeometry() {
        guard demonstrationDisplay != nil else { return }
        guard mesh != nil else { stopDemonstration(); return }
        demonstrationPoseRequested = nil
        demonstrationDisplay?.pose = nil
        refreshDemonstrationFrame(remapping: true)
    }

    /// Evaluates the frame at the shown moment and maps what changed onto the
    /// displayed geometry's solids.
    private func refreshDemonstrationFrame(remapping: Bool) {
        guard var display = demonstrationDisplay else { return }
        let previous = display.frame, nodes = partTree
        if remapping {
            demonstrationVersion = mesh.map {
                ProjectDemonstrationVersion(revisionID: display.demonstration.revisionID, parts: nodes, preview: $0, pose: nil)
            }
        }
        demonstrationVersion?.solidTransforms = measuredSolidTransforms
        let frame = display.demonstration.frame(at: display.moment, entry: demonstrationEntry, version: demonstrationVersion)
        display.frame = frame
        if remapping || frame.hiddenPartIDs != previous.hiddenPartIDs {
            display.hiddenSolids = frame.hiddenPartIDs.map { ProjectDemonstrationTargets.solids(ofParts: $0, in: nodes) }
        }
        if remapping || frame.ghostedPartIDs != previous.ghostedPartIDs {
            display.ghostedSolids = ProjectDemonstrationTargets.solids(ofParts: frame.ghostedPartIDs ?? [], in: nodes)
        }
        if remapping || frame.explodeOffsets != previous.explodeOffsets {
            display.solidOffsets = ProjectDemonstrationTargets.solidOffsets(frame.explodeOffsets, in: nodes)
        }
        if remapping || frame.highlight != previous.highlight || frame.dimensions != previous.dimensions {
            display.highlight = ProjectDemonstrationTargets.highlight(frame.highlight, dimensions: frame.dimensions, nodes: nodes,
                                                                      topology: mesh?.topology, solidCount: mesh?.solids ?? 0)
        }
        demonstrationDisplay = display
        if let positions = frame.jointPositions { requestDemonstrationPose(positions) }
    }

    /// Solves frame poses off the main actor, latest first, without touching
    /// the user's pose.
    private func requestDemonstrationPose(_ positions: [String: Double]) {
        guard positions != demonstrationPoseRequested, mesh?.assemblyMotion != nil else { return }
        demonstrationPoseRequested = positions
        demonstrationPoseRequest = positions
        guard demonstrationPoseTask == nil else { return }
        demonstrationPoseTask = Task { [weak self] in
            while let self, !Task.isCancelled, let positions = self.demonstrationPoseRequest, self.demonstrationDisplay != nil,
                  let preview = self.mesh, let motion = preview.assemblyMotion {
                self.demonstrationPoseRequest = nil
                let parts = preview.parts ?? self.partTree
                let calculation = Task.detached(priority: .userInitiated) { try motion.solve(parts: parts, positions: positions) }
                let pose = try? await withTaskCancellationHandler { try await calculation.value } onCancel: { calculation.cancel() }
                guard !Task.isCancelled else { return }
                guard let pose, self.demonstrationDisplay != nil, self.mesh?.stepPath == preview.stepPath else { continue }
                self.demonstrationDisplay?.pose = pose
                self.demonstrationDisplay?.poseRequest = positions
                // On the way to a step, more than the parts follows the pose.
                if self.demonstrationDisplay?.frame.transitionProgress != 1 { self.refreshDemonstrationFrame(remapping: false) }
                self.refreshMeasurements()
            }
            if !Task.isCancelled { self?.demonstrationPoseTask = nil }
        }
    }

    /// The solids the viewport hides: a demonstration's in place of the
    /// user's while it scripts visibility, never a highlighted part. Nil
    /// while no demonstration shows.
    var viewportDemonstrationHiddenSolids: Set<Int>? {
        guard let display = demonstrationDisplay else { return nil }
        return (display.hiddenSolids ?? hiddenSolids).subtracting(display.highlight.shownSolids)
    }

    var viewportGhostedSolids: Set<Int> { demonstrationDisplay?.ghostedSolids ?? [] }
    var viewportAgentHighlight: CADAgentHighlight { demonstrationDisplay?.highlight ?? CADAgentHighlight() }

    /// Placements the viewport shows: a demonstration's solved pose while it
    /// scripts the pose, otherwise the user's, displaced by its explode.
    var viewportSolidTransforms: [Int: [Double]] {
        ProjectDemonstrationTargets.exploding(measuredSolidTransforms, by: demonstrationDisplay?.solidOffsets ?? [:])
    }

    /// Placements measurements use: the shown pose, a demonstration's
    /// included, never displaced by an explode.
    var measuredSolidTransforms: [Int: [Double]] {
        demonstrationDisplay?.pose?.solidTransforms ?? displayedSolidTransforms
    }

    /// The camera and section a shown demonstration scripts.
    var viewportDemonstrationView: CADViewportDemonstrationView? {
        guard let display = demonstrationDisplay else { return nil }
        let scriptsSection = display.demonstration.scripts(.section)
        return CADViewportDemonstrationView(camera: display.viewportCamera(reducingMotion: reducesMotion),
                                            leftScriptedCamera: display.leftScriptedCamera,
                                            scriptsSection: scriptsSection,
                                            section: scriptsSection ? display.frame.section?.plane : nil)
    }

    // MARK: Demonstration playback

    /// The version and view the user had before a demonstration switched to its own.
    private struct DemonstrationReturn {
        var revisionID: UUID
        var selection: ProjectRequestView?
        var camera: CameraRig?
        /// The cut while Section View was on; nil when it was off.
        var section: CADSectionPlane?
    }

    /// Seconds the camera takes to ease back to a scripted one: the
    /// viewport's short orientation transition. Reduce Motion cuts instead.
    private let demonstrationCameraReturnDuration = 0.32
    private var reducesMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// The latest response, when it carries demonstrations.
    var latestResponseDemonstrationID: UUID? {
        guard let response = messages.last(where: { $0.role == "assistant" && $0.phase != "commentary" }),
              response.demonstrations?.isEmpty == false else { return nil }
        return response.id
    }

    /// Whether one of the response's demonstrations can start now: on its
    /// displayed version, or by switching to its version as a request's
    /// version chip does, which waits while the agent works. 3D printing
    /// views show no demonstrations.
    func canStartDemonstration(responseMessageID: UUID, index: Int = 0) -> Bool {
        guard let demonstration = demonstration(forResponse: responseMessageID, index: index), !demonstration.steps.isEmpty,
              !showsPrintView else { return false }
        if canShowDemonstration(responseMessageID: responseMessageID, index: index) { return true }
        return !isWorking && revisions.contains { $0.id == demonstration.revisionID }
    }

    /// Whether one of the response's demonstrations is shown or about to be.
    func isDemonstrationLive(responseMessageID: UUID, index: Int = 0) -> Bool {
        if let display = demonstrationDisplay, display.responseMessageID == responseMessageID, display.index == index { return true }
        return pendingDemonstrationStart.map { $0.responseMessageID == responseMessageID && $0.index == index } ?? false
    }

    /// Starts one of a response's demonstrations from its beginning,
    /// replacing any shown one, such as a sibling, directly. When its version
    /// is not displayed, it first switches to it like a request's version
    /// chip, and Stop returns to the version and view the user had before
    /// the first of them.
    func startDemonstration(responseMessageID: UUID, index: Int = 0) {
        guard canStartDemonstration(responseMessageID: responseMessageID, index: index),
              let demonstration = demonstration(forResponse: responseMessageID, index: index) else { return }
        if canShowDemonstration(responseMessageID: responseMessageID, index: index) {
            let back = demonstrationReturn
            beginDemonstration(responseMessageID, index: index)
            // Replacing a demonstration shown on another version still returns to the user's.
            if demonstrationDisplay != nil { demonstrationReturn = back }
            return
        }
        let back = demonstrationReturn ?? selectedRevisionID.map { revisionID in
            DemonstrationReturn(revisionID: revisionID, selection: capturedRequestView(),
                                camera: viewportView?.userCameraRig, section: viewportView?.userSectionPlane)
        }
        stopDemonstration()
        // The selected version is not displayed when it could not be built,
        // or its build was stopped: try again.
        if selectedRevisionID == demonstration.revisionID { loadStoredRevision() }
        else { selectRevision(demonstration.revisionID) }
        guard selectedRevisionID == demonstration.revisionID else { return }
        requestedDemonstrationStart = (responseMessageID, index, operationID)
        demonstrationReturn = back
        applyPendingRequestSelection()
    }

    private func beginDemonstration(_ responseMessageID: UUID, index: Int) {
        guard showDemonstration(responseMessageID: responseMessageID, index: index),
              let display = demonstrationDisplay else { return }
        if display.demonstration.steps.count == 1 {
            // A single step eases in over its transition and stays.
            guard display.demonstration.steps[0].transition > 0 else {
                setDemonstrationMoment(display.demonstration.end); return
            }
        }
        demonstrationDisplay?.isPlaying = true
        runDemonstrationClock()
    }

    /// Starts a demonstration once its version is displayed, and gives back
    /// the user's view once Stop has returned to theirs.
    private func applyPendingDemonstration() {
        if let start = requestedDemonstrationStart, !isWorking {
            requestedDemonstrationStart = nil
            if start.operationID == operationID, canShowDemonstration(responseMessageID: start.responseMessageID, index: start.index) {
                let back = demonstrationReturn
                beginDemonstration(start.responseMessageID, index: start.index)
                if demonstrationDisplay != nil { demonstrationReturn = back }
            }
        }
        if let back = pendingDemonstrationViewReturn, displaysDesign(of: back.revisionID) {
            pendingDemonstrationViewReturn = nil
            if let selection = back.selection, selection.hasSelection, selection.revisionID == back.revisionID {
                pendingRequestSelection = selection
            }
            if let camera = back.camera {
                let action = ViewportCommand.Action.view(camera, section: back.section)
                demonstrationReturnCamera = (back.revisionID, action)
                viewportCommand = ViewportCommand(action)
            }
        }
    }

    /// Ends the shown demonstration or one waiting for its version, the
    /// user's Stop. Unless the view is kept, a demonstration that switched
    /// versions returns to the version, selection, camera and section the
    /// user had; while the agent works the version stays, as the version chip
    /// waits too. A build that only the demonstration waited for ends.
    func endDemonstrationPlayback(keepingView: Bool = false) {
        returnFromDemonstration(keepingView: keepingView,
                                endingBuild: pendingDemonstrationStart != nil && queuedRequests.isEmpty)
    }

    /// Whether the user is back on the version they had.
    @discardableResult
    private func returnFromDemonstration(keepingView: Bool = false, endingBuild: Bool) -> Bool {
        let back = demonstrationReturn
        demonstrationReturn = nil
        stopDemonstration(keepingView: keepingView)
        guard !keepingView, let back, endingBuild || !isWorking, back.revisionID != selectedRevisionID,
              revisions.contains(where: { $0.id == back.revisionID }) else { return false }
        selectRevision(back.revisionID)
        guard selectedRevisionID == back.revisionID else { return false }
        pendingDemonstrationViewReturn = back
        returnsToSectionView = back.section != nil
        applyPendingRequestSelection()
        return true
    }

    /// Double-clicking empty space in the viewport: ends a shown
    /// demonstration like Stop. The double-click deselected all unless an
    /// open editor holds the selection, so the user's earlier selection does
    /// not come back with their version.
    func endDemonstrationFromEmptySpace() {
        guard demonstrationDisplay != nil else { return }
        if allowsSelectionChanges { demonstrationReturn?.selection = nil }
        endDemonstrationPlayback()
    }

    /// Plays the shown demonstration on from where it is, from the beginning
    /// once it has ended. A camera the user moved first eases back to the
    /// scripted one.
    func playDemonstration() {
        guard var display = demonstrationDisplay, !display.isPlaying else { return }
        if display.isAtEnd {
            // Play Again starts from what is shown now.
            demonstrationEntry = shownDemonstrationEntry(display)
            display.moment = display.demonstration.moment(at: 0)
            display.cameraReturn = nil
        } else if display.leftScriptedCamera, display.demonstration.scripts(.camera), !reducesMotion,
                  let shown = viewportView?.cameraRig {
            display.cameraReturn = ProjectDemonstrationCameraReturn(from: ProjectDemonstrationCamera(unframed(shown)),
                                                                    duration: demonstrationCameraReturnDuration)
        }
        display.leftScriptedCamera = false
        display.isPlaying = true
        demonstrationDisplay = display
        refreshDemonstrationFrame(remapping: false)
        runDemonstrationClock()
    }

    /// What a shown demonstration's frame shows now, for a timeline to start from.
    private func shownDemonstrationEntry(_ display: ProjectDemonstrationDisplay) -> ProjectDemonstrationEntry {
        ProjectDemonstrationEntry(camera: demonstrationEntryCamera(viewportView?.cameraRig),
            section: viewportDemonstrationView?.scriptsSection == true ? display.frame.section
                : viewportView?.userSectionPlane.map(ProjectRequestSection.init),
            jointPositions: display.frame.jointPositions ?? requestedJointPositions,
            explodeOffsets: display.frame.explodeOffsets ?? [:])
    }

    /// `camera` orbiting about the displayed design. The viewport's still
    /// orbits about the version it showed before when a demonstration starts
    /// by switching to its own.
    private func demonstrationEntryCamera(_ camera: CameraRig?) -> CameraRig? {
        guard var camera = camera.map(unframed), let mesh else { return camera }
        camera.adoptBounds(mesh.bounds(at: assemblyPose))
        return camera
    }

    /// The scripted camera that the viewport shows as `camera`, once it has
    /// moved it back to fit its shape.
    private func unframed(_ camera: CameraRig) -> CameraRig {
        var camera = camera
        camera.distance /= viewportView?.demonstrationFraming ?? 1
        return camera
    }

    func pauseDemonstration() {
        guard demonstrationDisplay?.isPlaying == true else { return }
        demonstrationDisplay?.isPlaying = false
    }

    /// Shows a multi-step demonstration's step as arrived, easing the
    /// camera there from the one shown. Playing continues from it.
    func showDemonstrationStep(_ index: Int) {
        guard var display = demonstrationDisplay, display.demonstration.steps.count > 1 else { return }
        let index = min(max(index, 0), display.demonstration.steps.count - 1)
        if display.demonstration.scripts(.camera), !reducesMotion, let shown = viewportView?.cameraRig {
            display.cameraReturn = ProjectDemonstrationCameraReturn(from: ProjectDemonstrationCamera(unframed(shown)),
                                                                    duration: demonstrationCameraReturnDuration)
        }
        display.leftScriptedCamera = false
        display.moment = display.demonstration.moment(ofStep: index)
        demonstrationDisplay = display
        refreshDemonstrationFrame(remapping: false)
        runDemonstrationClock()
    }

    /// The previous or next step. Going back from a step shown for a moment
    /// returns to its start.
    func stepDemonstration(by offset: Int) {
        guard let display = demonstrationDisplay, display.demonstration.steps.count > 1 else { return }
        let current = display.moment.step
        let settled = display.moment.elapsed >= display.demonstration.steps[current].transition + 0.3
        showDemonstrationStep(offset < 0 && settled ? current : current + offset)
    }

    /// The user moved the camera. A demonstration showing its own camera
    /// pauses there, leaving the camera to the user until Play. A single
    /// step has no Play: it leaves the camera to the user for good, and
    /// everything else still arrives.
    func demonstrationCameraInput() {
        guard let display = demonstrationDisplay, display.demonstration.scripts(.camera) else { return }
        demonstrationDisplay?.leftScriptedCamera = true
        if display.demonstration.steps.count > 1 { pauseDemonstration() }
    }

    /// Keep This View: the shown camera, section and pose become the user's,
    /// and the demonstration ends on its version. Returns whether Section
    /// View shows the kept cut, or nil when the section was not scripted.
    @discardableResult
    func keepDemonstrationView() -> Bool? {
        guard let display = demonstrationDisplay else { return nil }
        let cut = display.demonstration.scripts(.section) ? viewportDemonstrationView?.section != nil : nil
        endDemonstrationPlayback(keepingView: true)
        return cut
    }

    /// Space, Left, Right and Escape in the viewport while a demonstration
    /// shows. Returns whether the key controlled it.
    func handleDemonstrationKey(_ key: ViewportDemonstrationKey) -> Bool {
        guard let display = demonstrationDisplay else { return false }
        let timeline = display.demonstration.steps.count > 1
        switch key {
        case .stop: endDemonstrationPlayback()
        case .playPause: guard timeline else { return false }; toggleDemonstrationPlayback()
        case .previous: guard timeline else { return false }; stepDemonstration(by: -1)
        case .next: guard timeline else { return false }; stepDemonstration(by: 1)
        }
        return true
    }

    /// Keeps the read-only controls' view of the scripted aspects current,
    /// changing them only when they change.
    private func refreshScriptedControls() {
        let aspects = Set(demonstrationDisplay?.demonstration.scriptedAspects ?? [])
        if aspects != demonstrationScriptedAspects { demonstrationScriptedAspects = aspects }
        let hidden = aspects.contains(.visibility) ? viewportDemonstrationHiddenSolids : nil
        if hidden != scriptedHiddenSolids { scriptedHiddenSolids = hidden }
    }

    /// Scrolls to and briefly marks the response the shown demonstration belongs to.
    func revealDemonstrationResponse() {
        guard let display = demonstrationDisplay else { return }
        revealDemonstrationResponse(messageID: display.responseMessageID)
    }

    /// Scrolls to and briefly marks a response that carries demonstrations.
    func revealDemonstrationResponse(messageID: UUID) {
        guard !demonstrations(forResponse: messageID).isEmpty else { return }
        conversationFocus = ConversationFocus(messageID: messageID, reveals: true)
    }

    func toggleDemonstrationPlayback() {
        if demonstrationDisplay?.isPlaying == true { pauseDemonstration() } else { playDemonstration() }
    }

    /// Advances a playing demonstration with the wall clock until it pauses,
    /// reaches its end, or leaves the viewport. It stands still while the
    /// viewport hides a design it still prepares.
    private func runDemonstrationClock() {
        demonstrationClock?.cancel()
        guard let id = demonstrationDisplay?.id else { return }
        demonstrationClock = Task { @MainActor [weak self] in
            var last = ContinuousClock.now
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                let now = ContinuousClock.now
                let elapsed = now - last
                last = now
                guard let self, let display = self.demonstrationDisplay, display.id == id,
                      display.isPlaying || (display.cameraReturn != nil && !display.leftScriptedCamera) else { return }
                if self.viewportView?.isPreparingResources == true { continue }
                let seconds = min(Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18, 0.1)
                self.advanceDemonstration(by: seconds)
            }
        }
    }

    /// Moves a playing demonstration `seconds` along: first any camera ease
    /// back to the script, then the timeline. At the end it holds the last frame.
    func advanceDemonstration(by seconds: Double) {
        guard let display = demonstrationDisplay, seconds > 0 else { return }
        if var cameraReturn = display.cameraReturn {
            // The user's camera input holds the ease where it is.
            guard !display.leftScriptedCamera else { return }
            cameraReturn.elapsed += seconds
            demonstrationDisplay?.cameraReturn = cameraReturn.progress < 1 ? cameraReturn : nil
            return
        }
        guard display.isPlaying else { return }
        let demonstration = display.demonstration
        var moment = demonstration.moment(display.moment, advancedBy: seconds)
        // A single step stays once it arrives.
        if demonstration.steps.count == 1, moment.elapsed >= demonstration.steps[0].transition { moment = demonstration.end }
        setDemonstrationMoment(moment)
        if demonstrationDisplay?.isAtEnd == true { demonstrationDisplay?.isPlaying = false }
    }

    private static func printKey(_ preview: PreviewMesh) -> String { preview.brepPath ?? preview.stepPath }

    /// A final program that reads `lad.print` must also build a valid 3D
    /// printing version with the design's parts before it is accepted.
    private func validatedPrintVersion(of spec: ModelSpec, design: PreviewMesh, reusing reused: PreviewMesh?,
                                       python: String, threads: Int) async throws -> PreviewMesh? {
        guard design.printVersion == true else { return nil }
        let event = "final:print-validation"
        let printing: PreviewMesh
        do {
            if let reused, reused.pendingValidationHash == nil {
                printing = reused
            } else {
                recordTaskEvent(ProjectActivityEvent(id: event, category: "validation",
                    title: "Validate 3D printing version", status: "running"))
                if let reused { printing = try await engine.verified(reused, python: python, threads: threads) }
                else { printing = try await engine.buildPreview(spec, print: true, python: python, threads: threads, checking: true) }
            }
        } catch let failure as EngineBuildFailure {
            recordTaskEvent(ProjectActivityEvent(id: event, category: "validation",
                title: "3D printing version validation failed", status: "failed", output: failure.message))
            throw EngineBuildFailure(kind: failure.kind, message: "The 3D printing version of this design failed. \(failure.message)",
                report: "The 3D printing version of this design failed: " + EngineFailureDiagnostic.conversationText(for: failure),
                agentReport: "The lad.print = True build failed: " + EngineFailureDiagnostic.repairText(for: failure))
        }
        do { try PrintLayout.validateParts(of: printing, matching: design) }
        catch {
            recordTaskEvent(ProjectActivityEvent(id: event, category: "validation",
                title: "3D printing version validation failed", status: "failed", output: error.localizedDescription))
            throw error
        }
        recordTaskEvent(ProjectActivityEvent(id: event, category: "validation",
            title: "3D printing version passed CAD validation", status: "completed",
            output: reused == nil ? "\(printing.solids) valid solids; \(printing.faces) faces; volume \(printing.volume) mm³."
                : "Reused the 3D printing version built through LAD tools."))
        return printing
    }

    private func printViewChanged(layoutChanged: Bool) {
        cancelAssemblyGrab()
        // A view still to be given back would replace the user's much later.
        pendingDemonstrationViewReturn = nil
        // Placing or unplacing the parts frames the view again. Switching
        // between the design and its printing version keeps the camera.
        if layoutChanged { fitsPrintViewWhenShown = true }
        preparePrintView()
        if !showsPrintView {
            if fitsPrintViewWhenShown, mesh != nil { viewportCommand = ViewportCommand(.fit) }
            fitsPrintViewWhenShown = false
        }
        refreshMeasurements()
    }

    private func printViewKey(for mesh: PreviewMesh) -> PrintViewKey {
        PrintViewKey(build: Self.printKey(mesh), version: printVersionView, layout: printLayoutView)
    }

    /// Show the current build's printing version and/or its displayed
    /// geometry oriented and packed once for all parts. Changing visibility
    /// never repacks the plate.
    private func preparePrintView() {
        let build = mesh.flatMap { mesh -> (key: PrintViewKey, preview: PreviewMesh, model: ModelSpec)? in
            let key = printViewKey(for: mesh)
            guard let revision = revisions.first(where: { $0.id == selectedRevisionID }),
                  revision.preview.map(Self.printKey) == key.build else { return nil }
            return (key, mesh, revision.model)
        }
        for (key, task) in printPreviewTasks where key != build?.key.build {
            task.cancel(); printPreviewTasks[key] = nil
        }
        guard showsPrintView, let build else {
            printViewTask?.cancel(); printViewTask = nil; printViewToken = UUID()
            if printViewGeometry != nil { printViewGeometry = nil }
            isPreparingPrintView = false
            showFeatureSelection()
            return
        }
        let key = build.key
        if printViewGeometry?.key == key { return }
        printViewTask?.cancel(); printViewTask = nil
        let token = UUID(); printViewToken = token
        let solids = Set(0..<build.preview.solids)
        // Geometry and orientations found earlier this session show at once.
        if let cached = cachedPrintView(key, build: build.preview, solids: solids) {
            showPrintView(cached)
            return
        }
        printViewGeometry = nil
        isPreparingPrintView = true
        guard !isClosed else { return }
        printViewTask = Task { [weak self] in
            var preparingVersion = key.version
            do {
                guard let self else { return }
                var preview = build.preview
                if key.version { preview = try await self.printVersion(of: build.preview, model: build.model) }
                preparingVersion = false
                var transforms: [Int: [Double]] = [:]
                if key.layout {
                    transforms = try await PrintLayout.transforms(for: solids,
                        orientations: self.printOrientations(of: preview, solids: solids))
                }
                guard self.printViewToken == token, !Task.isCancelled else { return }
                self.printViewTask = nil
                self.showPrintView(PrintViewGeometry(key: key, preview: preview, transforms: transforms))
                self.refreshMeasurements()
            } catch is CancellationError {
            } catch {
                guard let self, self.printViewToken == token else { return }
                self.isPreparingPrintView = false; self.printViewTask = nil
                if preparingVersion {
                    self.error = "The 3D printing version could not be prepared. \(error.localizedDescription)"
                    self.printVersionView = false
                } else {
                    self.error = "The 3D printing layout could not be prepared. \(error.localizedDescription)"
                    self.printLayoutView = false
                }
            }
        }
    }

    private func cachedPrintView(_ key: PrintViewKey, build: PreviewMesh, solids: Set<Int>) -> PrintViewGeometry? {
        var preview = build
        if key.version, build.printVersion == true {
            guard let printing = printVersions[key.build] else { return nil }
            preview = printing
        }
        guard key.layout else { return PrintViewGeometry(key: key, preview: preview, transforms: [:]) }
        guard let orientations = printOrientationCache[Self.printKey(preview)],
              solids.isSubset(of: orientations.keys) else { return nil }
        return PrintViewGeometry(key: key, preview: preview,
                                 transforms: PrintLayout.transforms(for: solids, orientations: orientations))
    }

    private func showPrintView(_ geometry: PrintViewGeometry) {
        printViewGeometry = geometry
        isPreparingPrintView = false
        showFeatureSelection()
        applyPendingRequestSelection()
        if fitsPrintViewWhenShown {
            fitsPrintViewWhenShown = false
            viewportCommand = ViewportCommand(.fit)
        }
    }

    /// The build's printing version. A program that never reads `lad.print`
    /// prints its ordinary geometry.
    private func printVersion(of preview: PreviewMesh, model: ModelSpec) async throws -> PreviewMesh {
        guard preview.printVersion == true else { return preview }
        let key = Self.printKey(preview)
        if let cached = printVersions[key] { return cached }
        let task: Task<PreviewMesh, Error>
        if let pending = printPreviewTasks[key] { task = pending }
        else {
            let engine = printEngine, runtime = python, cores = threads, cache = geometryCache
            task = Task { @MainActor in
                if let cached = await Self.cachedGeometry(for: model, print: true, cache: cache, engine: engine,
                                                          python: runtime, threads: cores) {
                    try PrintLayout.validateParts(of: cached, matching: preview)
                    return cached
                }
                try Task.checkCancellation()
                let result = try await engine.buildPreview(model, print: true, python: runtime, threads: cores)
                try PrintLayout.validateParts(of: result, matching: preview)
                cache?.store(result, for: model, print: true, python: runtime)
                return result
            }
            printPreviewTasks[key] = task
        }
        defer { if printPreviewTasks[key] == task { printPreviewTasks[key] = nil } }
        let built = try await task.value
        try Task.checkCancellation()
        if let cached = printVersions[key] { return cached }
        printVersions[key] = built
        prunePrintGeometries()
        return built
    }

    /// Print orientations for at least `solids` of `geometry`, found once
    /// per geometry and part.
    private func printOrientations(of geometry: PreviewMesh, solids: Set<Int>) async throws -> [Int: PrintOrientation] {
        let key = Self.printKey(geometry)
        let known = printOrientationCache[key] ?? [:]
        let missing = solids.subtracting(known.keys)
        guard !missing.isEmpty else { return known }
        let found = try await engine.printOrientations(geometry, solids: missing, python: python, threads: threads)
        try Task.checkCancellation()
        var orientations = printOrientationCache[key] ?? [:]
        orientations.merge(found) { current, _ in current }
        printOrientationCache[key] = orientations
        prunePrintGeometries()
        return orientations
    }

    /// Keep printing versions and orientations only for builds retained by
    /// the session history.
    private func prunePrintGeometries() {
        let builds = Set(revisions.compactMap { $0.preview.map(Self.printKey) })
        printVersions = printVersions.filter { builds.contains($0.key) }
        let geometries = builds.union(printVersions.values.map(Self.printKey))
        printOrientationCache = printOrientationCache.filter { geometries.contains($0.key) }
    }

    private func stopPreparingPrintView() {
        printViewTask?.cancel(); printViewTask = nil; printViewToken = UUID()
        printPreviewTasks.values.forEach { $0.cancel() }
        printPreviewTasks = [:]
    }

    private func resetPrintGeometry() {
        stopPreparingPrintView()
        printVersions = [:]
        printOrientationCache = [:]
        printViewGeometry = nil
        isPreparingPrintView = false
        fitsPrintViewWhenShown = false
    }

    private func refreshMeasurements() {
        cancelMeasurement()
        measurementError = nil
        guard let preview = displayedMesh, hasMeasurementSelection else { measurementReport = nil; return }
        let features = selectedFeatures, solids = selectedSolids
        // Measure the shown pose, a demonstration's included; an explode
        // only displaces parts for display.
        let transforms = measuredSolidTransforms
        let key = MeasurementKey(previewPath: preview.stepPath, brepPath: preview.brepPath, features: features, solids: solids.sorted(),
                                 transforms: AssemblySolidTransform.records(transforms))
        let densities = solidDensities
        func withMass(_ report: CADMeasurementReport) -> CADMeasurementReport {
            CADMeasurements.addingMass(to: report, topology: preview.topology, densities: densities)
        }
        if let cached = measurementCache[key] { measurementReport = withMass(cached); return }
        do { measurementReport = transforms.isEmpty ? withMass(try CADMeasurements.report(preview, features: features, solids: solids)) : nil }
        catch { measurementReport = nil; measurementError = error.localizedDescription; return }
        let needsNativeDistance = features.count + solids.count == 2 &&
            !(solids.isEmpty && features.allSatisfy { $0.kind == .vertex })
        guard needsNativeDistance || !transforms.isEmpty else { return }
        let token = measurementToken, sessionID = projectSessionID
        let runtime = python, cores = threads
        isMeasuring = true
        guard !isClosed else { return }
        measurementTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(120))
                guard let self else { return }
                let report = try await self.engine.measure(preview, features: features, solids: solids, solidTransforms: transforms,
                                                          python: runtime, threads: cores)
                guard self.measurementToken == token, self.projectSessionID == sessionID,
                      self.displayedMesh?.stepPath == preview.stepPath, !Task.isCancelled else { return }
                if self.measurementCache.count >= 128 { self.measurementCache.removeAll() }
                self.measurementCache[key] = report
                self.measurementReport = CADMeasurements.addingMass(to: report, topology: preview.topology, densities: densities)
                self.isMeasuring = false
                self.measurementTask = nil
            } catch is CancellationError {
            } catch {
                guard let self, self.measurementToken == token, self.projectSessionID == sessionID else { return }
                self.measurementError = error.localizedDescription
                self.isMeasuring = false
                self.measurementTask = nil
            }
        }
    }

    /// A context menu on a selected part applies to every selected part.
    private func physicalPartTargets(for nodeID: String) -> [PartNode] {
        let nodes = partTree.flatMap(\.flattened)
        guard let clicked = nodes.first(where: { $0.id == nodeID }) else { return [] }
        let clickedSolids = clicked.allSolidIndices
        let targets = !clickedSolids.isEmpty && clickedSolids.isSubset(of: selectedPartSolids) ? selectedPartSolids : clickedSolids
        return nodes.filter { !$0.solidIndices.isEmpty && !Set($0.solidIndices).isDisjoint(with: targets) }
    }

    func partColor(for nodeID: String) -> PartColor? {
        guard let revision = revisions.first(where: { $0.id == selectedRevisionID }) else { return nil }
        let targets = physicalPartTargets(for: nodeID)
        let colors = Self.completePartColors(in: partTree, stored: revision.partColors ?? [:])
        guard let first = targets.first, let color = colors[first.id],
              targets.allSatisfy({ colors[$0.id] == color }) else { return nil }
        return color
    }

    /// The hue and opacity the context menu's target parts share.
    func partColorSelection(for nodeID: String) -> PartColorSelection {
        guard let revision = revisions.first(where: { $0.id == selectedRevisionID }) else { return PartColorSelection() }
        let colors = Self.completePartColors(in: partTree, stored: revision.partColors ?? [:])
        return PartColorSelection(physicalPartTargets(for: nodeID).compactMap { colors[$0.id] })
    }

    /// Replaces the target parts' complete colors. A nil color selects the
    /// opaque neutral finish.
    func setPartColor(_ color: PartColor?, for nodeID: String) {
        guard color?.isValid != false else { return }
        setPartColor(PartColorChoice(hue: color ?? PartColorState.defaultFinish, opacity: color?.alpha ?? 1), for: nodeID)
    }

    /// Applies a color picker choice to every target part, keeping each part's
    /// current value of a channel the choice leaves unchanged.
    func setPartColor(_ choice: PartColorChoice, for nodeID: String) {
        setPartColor(choice, targets: physicalPartTargets(for: nodeID))
    }

    private func setPartColor(_ choice: PartColorChoice, targets: [PartNode]) {
        guard choice.isValid, let index = revisions.firstIndex(where: { $0.id == selectedRevisionID }) else { return }
        guard !targets.isEmpty else { return }
        let current = Self.completePartColors(in: partTree, stored: revisions[index].partColors ?? [:])
        var colors = revisions[index].partColors ?? [:]
        for node in targets {
            let color = choice.applied(to: current[node.id] ?? PartColorState.defaultFinish)
            colors[node.id] = color == PartColorState.defaultFinish && node.color == nil ? nil : color
        }
        let changed = colors != (revisions[index].partColors ?? [:])
        var recent = recentPartColors
        // Recent colors are hues; the neutral finish always has its own button.
        if let hue = choice.hue?.opaque, hue != PartColorState.defaultFinish {
            recent.removeAll { $0 == hue }
            recent.insert(hue, at: 0)
            recent = Array(recent.prefix(PartColor.maximumRecentCount))
        }
        guard changed || recent != recentPartColors else { return }
        revisions[index].partColors = colors.isEmpty ? nil : colors
        recentPartColors = recent
        autosave()
    }

    /// Opens the color editor for the parts a sidebar row's context menu targets.
    func beginPartColorEdit(for nodeID: String) {
        guard let revisionID = selectedRevisionID else { return }
        let targets = physicalPartTargets(for: nodeID)
        guard !targets.isEmpty else { return }
        partColorPreview = nil
        partColorEditor = PartColorEditor(nodeID: nodeID, revisionID: revisionID, targetIDs: targets.map(\.id),
                                          selection: partColorSelection(for: nodeID))
    }

    func previewPartColor(_ choice: PartColorChoice, editor id: UUID) {
        guard partColorEditor?.id == id, choice.isValid else { return }
        partColorPreview = choice
    }

    func applyPartColorEdit(_ choice: PartColorChoice, editor id: UUID) {
        guard let editor = partColorEditor, editor.id == id else { return }
        endPartColorEdit()
        guard editor.revisionID == selectedRevisionID else { return }
        let ids = Set(editor.targetIDs)
        setPartColor(choice, targets: partTree.flatMap(\.flattened).filter { ids.contains($0.id) && !$0.solidIndices.isEmpty })
    }

    /// Closes the editor without changing any part.
    func endPartColorEdit(_ id: UUID) {
        if partColorEditor?.id == id { endPartColorEdit() }
    }

    private func endPartColorEdit() {
        partColorEditor = nil
        partColorPreview = nil
    }

    /// Every material the context menu's target parts currently have.
    func partMaterial(for nodeID: String) -> PartMaterialAssignment {
        let materials = partMaterials
        var assignment = PartMaterialAssignment()
        for target in physicalPartTargets(for: nodeID) {
            if let material = materials[target.id] { assignment.materials.insert(material) }
            else { assignment.includesUnassigned = true }
        }
        return assignment
    }

    func setPartMaterial(_ material: PartMaterial?, for nodeID: String) {
        guard material?.isValid != false,
              let index = revisions.firstIndex(where: { $0.id == selectedRevisionID }) else { return }
        let targets = physicalPartTargets(for: nodeID)
        guard !targets.isEmpty else { return }
        var materials = revisions[index].partMaterials ?? [:]
        for node in targets { materials[node.id] = material }
        guard materials != (revisions[index].partMaterials ?? [:]) else { return }
        revisions[index].partMaterials = materials.isEmpty ? nil : materials
        refreshMeasurements()
        autosave()
    }

    /// Materials this design defines or the selected version assigns, whether
    /// or not the installation's library also has them.
    var designMaterials: [PartMaterial] {
        var seen = Set<PartMaterial>()
        return (projectMaterials + partMaterials.values.sorted(by: PartMaterial.alphabetical)).filter { seen.insert($0).inserted }
    }

    /// Apply a successful turn's staged material edits to its captured source
    /// revision, as for colors.
    func applyAgentPartMaterialChanges(_ changes: [CADPartMaterialChange], to sourceRevisionID: UUID?,
                                       matching source: ModelSpec?, startedWith snapshot: [String: PartMaterial]) throws {
        guard !changes.isEmpty else { return }
        guard let sourceRevisionID, let source,
              let index = revisions.firstIndex(where: { $0.id == sourceRevisionID }),
              revisions[index].model == source else {
            throw LADError.message("The original design version changed before its materials could be applied.")
        }
        let revision = revisions[index]
        let nodes = revision.partLayout?.nodes ?? revision.parts ?? revision.preview.map(Self.defaultParts(for:)) ?? []
        let materials = try PartMaterialState.applyingAgentChanges(changes, in: nodes, current: revision.partMaterials ?? [:],
                                                                   startedWith: snapshot)
        revisions[index].partMaterials = materials.isEmpty ? nil : materials
        if revision.id == selectedRevisionID { refreshMeasurements() }
    }

    /// Agent-defined materials belong to this design only.
    func addProjectMaterials(_ definitions: [PartMaterial]) {
        let merged = PartMaterialState.merging(definitions, into: projectMaterials)
        if merged != projectMaterials { projectMaterials = merged }
    }

    /// The material state a new agent task starts from.
    var agentMaterialContext: CADPartMaterialContext {
        CADPartMaterialContext(assignments: partMaterials, design: projectMaterials,
                               library: PartMaterialLibrary.shared.materials)
    }

    // MARK: Library

    /// What to do with an added document that has the name of a different
    /// document in its folder, as Finder asks.
    enum LibraryNameConflictChoice { case replace, keepBoth, stop }

    /// Adds the user's files to a library folder, and folders with the files
    /// in them, keeping their arrangement; a folder of the same name takes
    /// the added folder's contents. When an added document has the name of
    /// a different document in its folder, `resolve` asks, as Finder does,
    /// whether to replace that document's contents, keep both, the added one
    /// numbered, or stop and add nothing; its answer can apply to the rest.
    /// The same document again is left alone. The design's overall file limit
    /// bounds what is added. Returns why any file was refused.
    func addLibraryFiles(_ urls: [URL], to folderID: UUID?,
                         resolve: @MainActor (_ name: String, _ remaining: Int) async
                            -> (choice: LibraryNameConflictChoice, applyToAll: Bool) = { _, _ in (.keepBoth, true) }) async -> [String] {
        let session = projectSessionID
        let reading = await Task.detached(priority: .userInitiated) { ProjectLibraryImport.read(urls) }.value
        guard projectSessionID == session else { return [] }
        if let folderID, library.item(folderID)?.isFolder != true { return ["That library folder no longer exists."] }
        // Documents whose names are taken by different documents already
        // in the library, in the order they are added.
        func existingFolder(_ path: [String]) -> UUID?? {
            var parent = folderID
            for name in path {
                guard let child = library.child(named: name, in: parent), child.isFolder else { return .none }
                parent = child.id
            }
            return .some(parent)
        }
        let conflicts = reading.documents.indices.filter { index in
            let incoming = reading.documents[index]
            guard let parent = existingFolder(incoming.folders),
                  let existing = library.child(named: incoming.name, in: parent) else { return false }
            return !existing.isFolder && existing.sha256 != incoming.document.sha256
        }
        var replacing = Set<Int>(), answerForAll: LibraryNameConflictChoice?
        for (offset, index) in conflicts.enumerated() {
            var choice = answerForAll
            if choice == nil {
                let answer = await resolve(reading.documents[index].name, conflicts.count - offset)
                guard projectSessionID == session else { return [] }
                choice = answer.choice
                if answer.applyToAll { answerForAll = answer.choice }
            }
            // Stop adds nothing, but still says what reading refused.
            if choice == .stop { return Self.distinct(reading.refusals) }
            if choice == .replace { replacing.insert(index) }
        }
        if let folderID, library.item(folderID)?.isFolder != true { return ["That library folder no longer exists."] }
        var edited = library, refusals = reading.refusals
        edited.capacity = libraryCapacity()
        let date = Date()
        for folder in reading.folders {
            do { _ = try edited.folder(atPath: folder, in: folderID, creatingFor: .user, at: date) }
            catch { refusals.append(error.localizedDescription) }
        }
        for (index, incoming) in reading.documents.enumerated() {
            do {
                let parent = try edited.folder(atPath: incoming.folders, in: folderID, creatingFor: .user, at: date)
                if let existing = edited.child(named: incoming.name, in: parent), existing.sha256 == incoming.document.sha256 { continue }
                if replacing.contains(index) {
                    try edited.addDocument(incoming.document, in: parent, by: .user, at: date, replacing: true)
                } else {
                    try edited.addDocument(incoming.document.named(edited.availableName(incoming.name, in: parent)),
                                           in: parent, by: .user, at: date)
                }
            } catch { refusals.append(error.localizedDescription) }
        }
        if edited != library {
            setLibrary(edited, addsDocuments: edited.documentCount > library.documentCount || !replacing.isEmpty)
        }
        return Self.distinct(refusals)
    }

    private func responseLibraryDocuments(after earlier: [UUID]) -> [UUID] {
        Self.responseLibraryDocuments(earlier, then: codex.responseLibraryDocuments, in: library)
    }

    /// The library documents a response shows: those an attempt before its
    /// repair added, then the latest attempt's, each once, while still in
    /// the library.
    nonisolated static func responseLibraryDocuments(_ earlier: [UUID], then latest: [UUID], in library: ProjectLibrary) -> [UUID] {
        var seen = Set<UUID>()
        return (earlier + latest).filter { library.item($0)?.isFolder == false && seen.insert($0).inserted }
    }

    /// Each refusal once: a folder's problem is met again by every document in it.
    private static func distinct(_ refusals: [String]) -> [String] {
        var seen = Set<String>()
        return refusals.filter { seen.insert($0).inserted }
    }

    /// The room the design's overall file limit leaves its library documents,
    /// after its other files and those of the next request.
    private func libraryCapacity() -> Int {
        var files = storedFiles(withLibrary: false)
        files.add(reservedFiles)
        return min(ProjectLibrary.maximumTotalBytes, maximumFileBytes - ProjectRoom.requestFileBytes - files.bytes)
    }

    /// Every file the design saves.
    private func storedFiles(withLibrary: Bool = true) -> ProjectStoredFiles {
        var files = ProjectStoredFiles()
        for message in messages { files.add(message.attachments) }
        for request in queuedRequests { files.add(request.attachments) }
        files.add(pendingAttachments)
        files.add(queuedRequestComposerDraft?.attachments)
        for revision in revisions { files.add(revision.model) }
        for task in taskAudits { files.add(task) }
        if withLibrary { for item in library.items { files.add(item) } }
        return files
    }

    private var metadataBytes: Int { projectURL.flatMap(ProjectPackage.metadataBytes) ?? 0 }

    /// What the design holds now, what the running request's result will
    /// bring, and `attachments`.
    private func room(adding attachments: [SourceAttachment] = []) -> ProjectRoom {
        var files = storedFiles()
        files.add(reservedFiles)
        files.add(attachments)
        return room(files: files)
    }

    /// What the design holds with a new version, whose files may be among
    /// those reserved.
    private func room(adding version: ModelSpec) -> ProjectRoom {
        var files = storedFiles()
        files.add(version)
        return room(files: files)
    }

    private func room(files: ProjectStoredFiles) -> ProjectRoom {
        ProjectRoom(revisions: revisions.count, messages: messages.count, tasks: taskAudits.count,
                    events: taskAudits.reduce(0) { $0 + $1.events.count }, fileBytes: files.bytes,
                    metadataBytes: metadataBytes, libraryBytes: library.totalBytes, maximumFileBytes: maximumFileBytes)
    }

    /// Sets aside room for files the running request's result will bring, and
    /// gives back that of others. One the design holds by then counts once.
    private func reserveFiles(_ added: [String: Int], insteadOf removed: [String]) throws {
        let kept = reservedFiles.filter { !removed.contains($0.key) }
        if !added.isEmpty {
            var files = storedFiles()
            files.add(kept)
            let before = room(files: files)
            files.add(added)
            try before.requireReserve(files.bytes - before.fileBytes)
        }
        reservedFiles = kept.merging(added) { $1 }
    }

    /// A response with the images the design has room for. The agent learns
    /// of a full design when it attaches one, so all of them nearly always fit.
    func keepingImages(_ images: [SourceAttachment], of content: String) -> (String, [SourceAttachment]?) {
        guard !images.isEmpty else { return (content, nil) }
        // The conversation holds them from here on, also when the request goes on.
        for image in images { reservedFiles[image.sha256] = nil }
        var files = storedFiles()
        files.add(reservedFiles)
        let kept = images.filter { image in
            var with = files
            with.add([image])
            guard with.bytes == files.bytes || room(files: with).freeFileBytes >= 0 else { return false }
            files = with
            return true
        }
        projectActivity.measureRoom()
        guard kept.count < images.count else { return (content, kept) }
        let noted = content + "\n\nThe design is full, so LAD did not keep \(images.count - kept.count == 1 ? "an image" : "\(images.count - kept.count) images") of this response."
        // The longest response a design saves goes without the note.
        return (noted.utf8.count <= 1_000_000 ? noted : content, kept.isEmpty ? nil : kept)
    }

    @discardableResult
    func createLibraryFolder(named name: String, in folderID: UUID?) throws -> UUID {
        var edited = library
        let id = try edited.addFolder(named: name, in: folderID, by: .user)
        setLibrary(edited)
        return id
    }

    func renameLibraryItem(_ id: UUID, to name: String) throws {
        var edited = library
        try edited.rename(id, to: name)
        if edited != library { setLibrary(edited) }
    }

    func moveLibraryItems(_ ids: [UUID], to folderID: UUID?) throws {
        var edited = library
        try edited.move(ids, to: folderID)
        if edited != library { setLibrary(edited) }
    }

    func removeLibraryItems(_ ids: Set<UUID>) {
        var edited = library
        edited.remove(ids)
        if edited != library { setLibrary(edited) }
    }

    func setLibraryFolderExpanded(_ id: UUID, isExpanded: Bool) {
        guard library.item(id)?.isFolder == true, libraryExpandedFolderIDs.contains(id) != isExpanded else { return }
        if isExpanded { libraryExpandedFolderIDs.insert(id) } else { libraryExpandedFolderIDs.remove(id) }
        autosave()
    }

    /// Opens a document from a read-only copy with the chosen app, or the app
    /// the system opens its kind of file with, once that app checks out.
    /// Programs and scripts are never opened.
    func openLibraryDocument(_ id: UUID, with chosen: URL? = nil) async throws {
        guard let document = library.item(id), let data = document.data, let sha256 = document.sha256 else { return }
        let name = document.name
        let url = try await Task.detached(priority: .userInitiated) {
            try ProjectLibraryOpening.stagedCopy(name: name, data: data, sha256: sha256)
        }.value
        let application = try ProjectLibraryHandler.application(for: url, named: name, choosing: chosen)
        try await openLibraryFile(url, application)
    }

    /// The live library an agent task reads and edits, as long as this
    /// design stays open.
    func libraryConnection() -> ProjectLibraryConnection {
        let session = projectSessionID
        func open(_ state: AppState?) throws -> AppState {
            guard let state, state.projectSessionID == session, state.projectReady else {
                throw LADError.message("The design this task belongs to is no longer open.")
            }
            return state
        }
        return ProjectLibraryConnection(
            library: { [weak self] in try open(self).library },
            update: { [weak self] edited in
                let state = try open(self)
                // Growing documents must fit the design's overall file limit.
                if edited.totalBytes > state.library.totalBytes {
                    let capacity = state.libraryCapacity()
                    guard edited.totalBytes <= capacity else { throw ProjectLibrary.capacityFailure(capacity) }
                }
                state.setLibrary(edited, addsDocuments: edited.documentCount > state.library.documentCount)
            },
            reserveFiles: { [weak self] added, removed in try open(self).reserveFiles(added, insteadOf: removed) })
    }

    /// A document added to the library is worth keeping even before the
    /// design's first request, so it starts saving; other library changes
    /// wait for something that does.
    private func setLibrary(_ edited: ProjectLibrary, addsDocuments: Bool = false) {
        library = edited
        let expanded = libraryExpandedFolderIDs.filter { edited.item($0)?.isFolder == true }
        if expanded.count != libraryExpandedFolderIDs.count { libraryExpandedFolderIDs = expanded }
        if addsDocuments { projectSavingEnabled = true }
        guard projectReady else { return }
        autosave()
    }

    /// Apply only a successful turn's staged display edits to its captured
    /// source revision. Navigating history must not redirect those edits.
    func applyAgentPartColorChanges(_ changes: [CADPartColorChange], to sourceRevisionID: UUID?,
                                   matching source: ModelSpec?, startedWith snapshot: [String: PartColor]) throws {
        guard !changes.isEmpty else { return }
        guard let sourceRevisionID, let source,
              let index = revisions.firstIndex(where: { $0.id == sourceRevisionID }),
              revisions[index].model == source else {
            throw LADError.message("The original design version changed before its colors could be applied.")
        }
        let revision = revisions[index]
        let nodes = revision.partLayout?.nodes ?? revision.parts ?? revision.preview.map(Self.defaultParts(for:)) ?? []
        let colors = try Self.partColors(applying: changes, in: nodes,
                                        current: Self.completePartColors(in: nodes, stored: revision.partColors ?? [:]),
                                        startedWith: snapshot)
        revisions[index].partColors = colors.isEmpty ? nil : colors
    }

    /// A task can replace existing colors; a newer edit made during that
    /// task remains current on the physical parts it changed.
    static func partColors(applying changes: [CADPartColorChange], in nodes: [PartNode],
                           current: [String: PartColor], startedWith snapshot: [String: PartColor]) throws -> [String: PartColor] {
        let retained = retainedPartColors(current, in: nodes) ?? [:]
        let colors = completePartColors(in: nodes, stored: retained)
        var result = try PartColorState.applyingPhysical(changes: changes, to: colors, in: nodes)
        let physicalIDs = Set(nodes.flatMap(\.flattened).filter { !$0.solidIndices.isEmpty }.map(\.id))
        for id in snapshot.keys where physicalIDs.contains(id) && current[id] != snapshot[id] {
            result[id] = current[id] ?? PartColorState.defaultFinish
        }
        return result
    }

    /// Capture every physical part's current color, including the neutral finish.
    /// Stable IDs retain these values when a later build supplies new parts.
    static func completePartColors(in nodes: [PartNode], stored: [String: PartColor]) -> [String: PartColor] {
        let colors = PartColorState.resolved(in: nodes, overrides: stored)
        var result: [String: PartColor] = [:]
        for node in nodes.flatMap(\.flattened) where !node.solidIndices.isEmpty {
            result[node.id] = colors[node.id] ?? PartColorState.defaultFinish
        }
        return result
    }

    /// Stable part identities preserve colors across refinements. Only an
    /// explicit rebuild of the same program may migrate old generic IDs.
    static func retainedPartColors(_ colors: [String: PartColor], in nodes: [PartNode],
                                   remappingGenericFrom previous: [PartNode] = []) -> [String: PartColor]? {
        let parts = nodes.flatMap(\.flattened).filter { !$0.solidIndices.isEmpty }
        let ids = Set(parts.map(\.id))
        var result = colors.filter { ids.contains($0.key) }
        for old in previous.flatMap(\.flattened) where old.solidIndices.count == 1 && old.id == "solid/\(old.solidIndices[0])" {
            guard !ids.contains(old.id), let color = colors[old.id] else { continue }
            let matches = parts.filter { $0.solidIndices == old.solidIndices }
            if matches.count == 1, let id = matches.first?.id, result[id] == nil { result[id] = color }
        }
        return result.isEmpty ? nil : result
    }

    func togglePartVisibility(_ solids: Set<Int>) {
        guard scriptedHiddenSolids == nil else { return }
        let valid = solids.intersection(Set(0..<currentSolidCount))
        guard !valid.isEmpty else { return }
        if hiddenSolids.isDisjoint(with: valid) { hiddenSolids.formUnion(valid) }
        else { hiddenSolids.subtract(valid) }
        deselectParts(hiddenSolids)
        persistPartVisibility()
    }

    /// Selected parts among these leave the selection; the rest of it remains.
    func hideParts(_ solids: Set<Int>) {
        guard scriptedHiddenSolids == nil else { return }
        let hidden = solids.intersection(Set(0..<currentSolidCount)).subtracting(hiddenSolids)
        guard !hidden.isEmpty else { return }
        hiddenSolids.formUnion(hidden)
        if !hidden.isDisjoint(with: selectedPartSolids) { deselectParts(hidden) }
        persistPartVisibility()
    }

    /// Parts this hides leave the selection.
    func setHiddenSolids(_ solids: Set<Int>) {
        guard scriptedHiddenSolids == nil else { return }
        let hidden = solids.intersection(Set(0..<currentSolidCount))
        guard hidden != hiddenSolids else { return }
        let newlyHidden = hidden.subtracting(hiddenSolids)
        hiddenSolids = hidden
        if !newlyHidden.isDisjoint(with: selectedPartSolids) { deselectParts(newlyHidden) }
        persistPartVisibility()
    }

    private func deselectParts(_ solids: Set<Int>) {
        selectedSolids.subtract(solids)
        featureSelectionOrigin?.features.removeAll { solids.contains($0.solidIndex) }
        selectedFeatures.removeAll { solids.contains($0.solidIndex) }
        selectedPartNodeIDs = PartSelection.nodeIDs(for: selectedSolids, keeping: selectedPartNodeIDs, in: partTree)
    }

    func hideSelectedParts() {
        guard scriptedHiddenSolids == nil else { return }
        let visibleSelection = selectedPartSolids.subtracting(hiddenSolids)
        guard !visibleSelection.isEmpty else { return }
        hiddenSolids.formUnion(visibleSelection)
        deselectAll()
        persistPartVisibility()
    }

    /// Hide every visible part outside these parts.
    func hideParts(otherThan solids: Set<Int>) {
        guard !solids.isEmpty else { return }
        hideParts(visibleSolids(excluding: solids))
    }

    func visibleSolids(excluding solids: Set<Int>) -> Set<Int> {
        Set(0..<currentSolidCount).subtracting(solids).subtracting(hiddenSolids)
    }

    func showAllParts() {
        guard scriptedHiddenSolids == nil, !hiddenSolids.isEmpty else { return }
        hiddenSolids = []
        persistPartVisibility()
    }

    private func persistPartVisibility() {
        guard let index = revisions.firstIndex(where: { $0.id == selectedRevisionID }) else { return }
        revisions[index].hiddenSolids = hiddenSolids.sorted()
        autosave()
    }

    func movePartNodes(_ ids: Set<String>, toParent parentID: String?) {
        editPartLayout { try $0.move(ids, toParent: parentID) }
    }

    func partNodeIDsChangingParent(_ ids: Set<String>, toParent parentID: String?) -> Set<String> {
        selectedPartLayout.nodeIDsChangingParent(ids, toParent: parentID)
    }

    func createPartFolder(named name: String, parentID: String? = nil) {
        editPartLayout { _ = try $0.createFolder(named: name, parentID: parentID) }
    }

    func renamePartNode(_ id: String, to name: String) {
        editPartLayout { try $0.rename(id, to: name) }
    }

    func ungroupPartFolder(_ id: String) {
        editPartLayout { try $0.ungroup(id) }
    }

    func isPartFolderExpanded(_ id: String) -> Bool {
        !selectedPartLayout.collapsedNodeIDs.contains(id)
    }

    func setPartFolderExpanded(_ id: String, isExpanded: Bool) {
        guard let node = partTree.flatMap(\.flattened).first(where: { $0.id == id }), node.isGroup,
              isPartFolderExpanded(id) != isExpanded else { return }
        editPartLayout { try $0.setExpanded(isExpanded, for: id) }
    }

    func resetPartHierarchy() {
        guard let index = revisions.firstIndex(where: { $0.id == selectedRevisionID }),
              let defaults = revisions[index].parts ?? revisions[index].preview.map(Self.defaultParts(for:)) else { return }
        let folderIDs = Set(defaults.flatMap(\.flattened).filter(\.isGroup).map(\.id))
        let collapsed = selectedPartLayout.collapsedNodeIDs.filter { folderIDs.contains($0) }
        revisions[index].partLayout = PartLayout(nodes: defaults, collapsedNodeIDs: collapsed)
        selectedPartNodeIDs = PartSelection.nodeIDs(for: selectedSolids, keeping: [], in: defaults)
        autosave()
    }

    private func editPartLayout(_ edit: (inout PartLayout) throws -> Void) {
        guard let index = revisions.firstIndex(where: { $0.id == selectedRevisionID }) else { return }
        do {
            var layout = selectedPartLayout
            try edit(&layout)
            try ProjectStore.validatePartHierarchy(layout.nodes, solidCount: currentSolidCount)
            revisions[index].partLayout = layout
            selectedPartNodeIDs = PartSelection.nodeIDs(for: selectedSolids, keeping: selectedPartNodeIDs, in: layout.nodes)
            autosave()
        } catch { self.error = error.localizedDescription }
    }

    private static func mergedSources(_ existing: [SourceAttachment], _ added: [SourceAttachment]) throws -> [SourceAttachment] {
        try SourceImport.mergeAttachments(existing: existing, added: added)
    }

    func cancel(preservingAssemblyMotion: Bool = false) {
        if demonstrationDisplay == nil { demonstrationReturn = nil }
        if !preservingAssemblyMotion || isGrabbingAssembly { cancelAssemblyGrab() }
        if !preservingAssemblyMotion {
            assemblyMotionTask?.cancel(); assemblyMotionTask = nil
            assemblyMotionToken = UUID(); isSolvingAssembly = false
            requestedJointPositions = assemblyPose?.positions ?? [:]; restoringJointPositions = nil
        }
        queuePaused = true; queueCanAdvance = false
        queuePauseReason = nil
        steeringTask?.cancel(); steeringTask = nil
        isSendingQueuedRequestID = nil
        setSteeringAvailable(false)
        let hadGenerationFeedback = generationFeedback != nil
        finishGenerationFeedback()
        finishTaskAudit(status: "canceled")
        operationID = UUID()
        operation?.cancel(); operation = nil
        codex.cancel(); engine.cancel()
        isWorking = false; activity = "Ready"
        if hadGenerationFeedback { autosave() }
    }

    func selectRevision(_ id: UUID) {
        guard id != selectedRevisionID, let revision = revisions.first(where: { $0.id == id }) else { return }
        cancel(); selectedRevisionID = id
        if !loadStoredRevision() { buildExisting(revision.model) }
        autosave()
    }

    /// The version menu also brings the request that produced the version
    /// into view in the conversation.
    func selectRevisionRevealingRequest(_ id: UUID) {
        guard !isWorking, let revision = revisions.first(where: { $0.id == id }) else { return }
        selectRevision(id)
        if let messageID = revision.userMessageID, messages.contains(where: { $0.id == messageID }) {
            conversationFocus = ConversationFocus(messageID: messageID, reveals: true)
        }
    }

    func canShowRequestRevision(_ message: ChatMessage) -> Bool {
        guard message.role == "user", let id = message.requestRevisionID else { return false }
        return revisions.contains { $0.id == id }
    }

    /// Show the version a request was made on, through the same history
    /// selection as the version menu, with the request's captured selection.
    func showRequestRevision(messageID: UUID) {
        guard !isWorking, let message = messages.first(where: { $0.id == messageID }), canShowRequestRevision(message),
              let revisionID = message.requestRevisionID else { return }
        conversationFocus = ConversationFocus(messageID: messageID, reveals: false)
        selectRevision(revisionID)
        clearSelections()
        guard let selection = message.requestView, selection.hasSelection, selection.revisionID == revisionID else { return }
        if selection.printVersion == true { printVersionView = true }
        pendingRequestSelection = selection
        applyPendingRequestSelection()
    }

    /// Captured native indices belong to the version's design or printing
    /// version geometry. Stable part IDs locate solids a replay enumerated in
    /// another order; features that no longer match their captured kind and
    /// type are not shown.
    private func applyPendingRequestSelection() {
        applyPendingDemonstration()
        guard let selection = pendingRequestSelection else { return }
        let printing = selection.printVersion == true
        guard selectedRevisionID == selection.revisionID, !printing || printVersionView else {
            pendingRequestSelection = nil; return
        }
        guard builtRevisionID == selection.revisionID, let mesh else { return }
        let geometry: FeatureSelectionGeometry
        if printing {
            guard let shown = displayedMesh else { return }
            geometry = FeatureSelectionGeometry(preview: shown, printVersion: true)
        } else {
            geometry = FeatureSelectionGeometry(preview: mesh, printVersion: false)
        }
        pendingRequestSelection = nil

        var owners: [String: [Int]] = [:]
        for node in partTree.flatMap(\.flattened) where !node.solidIndices.isEmpty { owners[node.id] = node.solidIndices }
        func solid(_ index: Int, partID: String?) -> Int? {
            guard let partID, let owned = owners[partID] else { return index }
            if owned.contains(index) { return index }
            return owned.count == 1 ? owned[0] : nil
        }
        selectParts(Set(selection.parts.compactMap { solid($0.solidIndex, partID: $0.partID) }))

        let candidates = selection.features.compactMap { feature -> (id: CADFeatureID, type: String?)? in
            guard let index = solid(feature.id.solidIndex, partID: feature.partID) else { return nil }
            var id = feature.id
            id.solidIndex = index
            return (id, feature.anchor?.geometryType)
        }
        let wanted = Set(candidates.map(\.id))
        var types: [CADFeatureID: String] = [:]
        if let topology = geometry.preview.topology {
            for vertex in topology.vertices where wanted.contains(vertex.id) { types[vertex.id] = "vertex" }
            for edge in topology.edges where wanted.contains(edge.id) { types[edge.id] = edge.type }
            for face in topology.faces where wanted.contains(face.id) { types[face.id] = face.type }
        }
        var seen = Set<CADFeatureID>()
        let features = candidates.filter { candidate in
            guard let type = types[candidate.id], candidate.type.map({ $0 == type }) ?? true else { return false }
            return seen.insert(candidate.id).inserted
        }.map(\.id)
        featureSelectionOrigin = features.isEmpty ? nil : FeatureSelectionOrigin(geometry: geometry, features: features)
        selectedFeaturesGeometry = geometry
        selectedFeatures = features.filter { !hiddenSolids.contains($0.solidIndex) }
        // A design selection shown in the printing version view selects its counterparts there.
        showFeatureSelection()
    }

    func rebuild() { if let current { cancel(); buildExisting(current) } }

    private func buildExisting(_ spec: ModelSpec) {
        let token = UUID(); operationID = token
        let revisionID = selectedRevisionID, runtime = python, cores = threads
        let validatedHash = revisions.first(where: { $0.id == revisionID })?.validatedHash
        let previousLayout = selectedPartLayout, previouslyHidden = hiddenSolids
        isWorking = true; activity = "Building solid geometry…"; error = nil
        operation = Task {
            do {
                let preview = try await engine.buildPreview(spec, python: runtime, threads: cores, validatedHash: validatedHash,
                                                            verifyLater: true)
                guard operationID == token, !Task.isCancelled else { return }
                if let index = revisions.firstIndex(where: { $0.id == revisionID }) {
                    let defaults = Self.defaultParts(for: preview)
                    let oldNodes = revisions[index].partLayout?.nodes ?? revisions[index].parts ?? previousLayout.nodes
                    let migrated = (revisions[index].partLayout ?? previousLayout).remappingGenericParts(to: defaults)
                    let layout = migrated.reconciled(with: defaults)
                    try ProjectStore.validatePartHierarchy(layout.nodes, solidCount: preview.solids)
                    let oldHidden = Set(revisions[index].hiddenSolids ?? previouslyHidden.sorted())
                    let hiddenIDs = Set(migrated.nodes.flatMap(\.flattened).filter {
                        !$0.solidIndices.isEmpty && Set($0.solidIndices).isSubset(of: oldHidden)
                    }.map(\.id))
                    revisions[index].preview = preview
                    revisions[index].validatedHash = preview.validatedHash ?? revisions[index].validatedHash
                    if revisions[index].runtime == nil { revisions[index].runtime = preview.runtime }
                    revisions[index].parts = defaults
                    revisions[index].partLayout = layout
                    revisions[index].partColors = Self.retainedPartColors(revisions[index].partColors ?? [:], in: layout.nodes,
                                                                          remappingGenericFrom: oldNodes)
                    revisions[index].partMaterials = PartMaterialState.retained(revisions[index].partMaterials ?? [:],
                                                                                in: layout.nodes, remappingGenericFrom: oldNodes)
                    hiddenSolids = Set(layout.nodes.flatMap(\.flattened).filter { hiddenIDs.contains($0.id) }.flatMap(\.solidIndices))
                    revisions[index].hiddenSolids = hiddenSolids.sorted()
                }
                mesh = preview; builtRevisionID = revisionID; selectedSolids = []; selectedPartNodeIDs = []
                viewportCommand = ViewportCommand(.fit)
                isWorking = false; activity = "Ready"; operation = nil
                applyPendingRequestSelection()
                autosave()
                storeViewportGeometry(preview, for: spec)
                if let revisionID { verifyReplay(preview, revisionID: revisionID) }
            } catch is CancellationError {
                if operationID == token { isWorking = false; operation = nil }
            } catch {
                guard operationID == token else { return }
                self.error = error.localizedDescription; isWorking = false; activity = "Engine unavailable"; operation = nil
            }
        }
    }

    func saveNewProject(revisionID: UUID? = nil) {
        guard canSaveNew else { return }
        let original = projectSnapshot()
        let snapshot: LADProject
        do { snapshot = try SaveNewProject.snapshot(from: original, revisionID: revisionID) }
        catch { self.error = error.localizedDescription; return }
        let sessionID = projectSessionID, sourceID = projectID, sourceURL = projectURL
        let panel = NSSavePanel()
        panel.identifier = NSUserInterfaceItemIdentifier("LAD.SaveNewProject")
        panel.title = "Save New"
        panel.prompt = "Save New"
        panel.allowedContentTypes = [ProjectPackage.contentType]
        panel.directoryURL = projectURL?.deletingLastPathComponent() ?? ProjectAutosaveStore.defaultDirectory
        panel.nameFieldStringValue = "\(suggestedFilename(suffix: " copy")).lad"
        let options = SaveNewOptionsView(copiesLibrary: saveNewCopiesLibrary)
        panel.accessoryView = options
        let chosen = chooseSaveTarget(in: panel, running: runSaveNewPanel)
        guard projectSessionID == sessionID else { return }
        // The design keeps the choice, whether or not it saves the new one.
        setSaveNewCopiesLibrary(options.copiesLibrary)
        guard let target = chosen else { return }
        var newProject = snapshot
        if options.copiesLibrary { SaveNewProject.copyLibrary(from: original, to: &newProject) }
        newProject.projectName = ProjectAutosaveStore.projectName(ofFileAt: target)
        Task {
            do {
                try checkSaveTarget(target)
                try await autosaveStore.writeCopy(newProject, to: target, preserving: sourceURL, projectID: sourceID)
                onRecentProjectChanged?(target, nil)
                onOpenProject?(target)
            } catch {
                guard projectSessionID == sessionID else { return }
                self.error = "Could not save the new design. \(error.localizedDescription)"
            }
        }
    }

    private func setSaveNewCopiesLibrary(_ copies: Bool) {
        guard copies != saveNewCopiesLibrary else { return }
        saveNewCopiesLibrary = copies
        autosave()
    }

    func saveProject(as newLocation: Bool = false) {
        guard canSaveProject else { return }
        // The regular Save command flushes the open project. Save As
        // still offers an explicit portable copy at a user-selected location.
        if !newLocation {
            if saveConflict != nil {
                presentedSaveConflict = nil
                presentSaveConflict(in: viewportView?.window)
                return
            }
            autosave()
            return
        }
        let panel = NSSavePanel()
        panel.identifier = NSUserInterfaceItemIdentifier("LAD.SaveProject")
        panel.title = "Save LAD design"
        panel.allowedContentTypes = [ProjectPackage.contentType]
        panel.nameFieldStringValue = "\(suggestedFilename()).lad"
        guard let target = chooseSaveTarget(in: panel, running: runSaveAsPanel) else { return }
        do { try checkSaveTarget(target) } catch { self.error = error.localizedDescription; return }
        let snapshot = projectSnapshot(savedTo: target), sessionID = projectSessionID
        // The save status tells of the design's own file, which a copy leaves alone.
        Task {
            do {
                let origin = try await autosaveStore.writeCopy(snapshot, to: target)
                let copy = AgentConversationKey(path: ProjectFileOrigin.canonicalURL(target).path, projectID: snapshot.projectID ?? projectID)
                if copy != permissionDesign.file { permissions.forget(copy) }
                if !snapshot.revisions.isEmpty { onRecentProjectChanged?(target, nil) }
                guard projectSessionID == sessionID, isOwnFile(target) else { return }
                // The user replaced the design's own file, whatever it held.
                savedProject = Self.withoutPreviews(snapshot)
                projectFileOrigin = origin
                clearSaveConflict()
                autosave()
            } catch {
                guard projectSessionID == sessionID else { return }
                self.error = "Could not save “\(target.deletingPathExtension().lastPathComponent)”. \(error.localizedDescription)"
            }
        }
    }

    /// Runs a panel that asks where to save the whole design. Its user can
    /// choose again when the file there can't be replaced.
    func chooseSaveTarget(in panel: NSSavePanel, running run: (NSSavePanel) -> URL?) -> URL? {
        let presentation = SavePanelPresentation(panel: panel) { [weak self] in try self?.checkSaveTarget($0) }
        return withExtendedLifetime(presentation) { run(panel) }
    }

    /// Checked again before writing: a window can open the file meanwhile.
    private func checkSaveTarget(_ url: URL) throws {
        if let refusal = saveTargetRefusal(url) { throw refusal }
    }

    private func openProject(_ url: URL, restoringProjectID: UUID?) {
        isWorking = true; activity = "Opening design…"
        let token = UUID(); operationID = token
        operation = Task {
            do {
                let project: LADProject
                let source: URL
                var warning: String?
                if let restoringProjectID,
                   let restored = try await autosaveStore.restoreRecent(preferredURL: url, projectID: restoringProjectID,
                                                                        fileNumber: recentFileNumber(at: url, projectID: restoringProjectID)) {
                    project = restored.project; source = restored.url
                    warning = Self.warning(restoring: restored, insteadOf: url)
                } else {
                    project = try await Task.detached(priority: .userInitiated) { try ProjectAutosaveStore.readProject(from: url) }.value
                    source = url
                }
                guard operationID == token else { return }
                let shown = error
                loadProject(project, from: source)
                show(shown, warning)
            } catch {
                guard operationID == token else { return }
                continueWithNewProject(activity: "Ready", error: error is ProjectUnavailable ? error.localizedDescription
                    : "Unable to open “\(url.deletingPathExtension().lastPathComponent)”. \(error.localizedDescription)")
            }
        }
    }

    /// Commit an already validated file after the receiving window's old
    /// document has been safely flushed. Opening can never partially replace it.
    func loadProject(_ project: LADProject, from source: URL) {
        loaded = true
        cancel()
        restore(project, from: source)
        autosavedProjectURL = source
        projectURL = source
        isWorking = false
        projectReady = true
        noteRecentProject(at: source)
        if !loadStoredRevision(), let current { buildExisting(current) }
        if givenProjectName == nil || project.projectID == nil || project.codexSettings != codexSettings { autosaveDerived() }
        else { rememberAutosavedProject(source) }
    }

    /// What an export would write. The dialog keeps LAD running, so an agent's
    /// commit, a file from another Mac or a queued request can change it.
    private struct ExportedDesign: Equatable {
        let sessionID: UUID
        let revisionID: UUID?
        let geometry: String?
        var parts: [PartNode] = []
        var colors: [Int: PartColor] = [:]
    }

    /// Asks where to export the design the user chose to, which must still be
    /// the same afterwards.
    private func exportDestination(_ panel: NSSavePanel, of chosen: ExportedDesign, now design: () -> ExportedDesign,
                                   asFolder: @escaping () -> Bool = { false }) -> URL? {
        let presentation = SavePanelPresentation(panel: panel) { try ExportTarget.check($0, asFolder: asFolder()) }
        guard let url = withExtendedLifetime(presentation, { runExportPanel(panel) }), projectSessionID == chosen.sessionID else { return nil }
        if design() != chosen { error = Self.changedDuringExport(url) }
        else if !canExport {
            error = "“\(url.lastPathComponent)” was not exported because LAD started working on the design. Export it again when the work is done."
        } else { return url }
        return nil
    }

    private static func changedDuringExport(_ url: URL) -> String {
        "“\(url.lastPathComponent)” was not exported because the design changed in the meantime. Export it again to save the design as it is now."
    }

    private func designForSTEP() -> ExportedDesign {
        ExportedDesign(sessionID: projectSessionID, revisionID: selectedRevisionID, geometry: mesh?.stepPath,
                       parts: partTree, colors: solidColors)
    }

    private func designForDXF() -> ExportedDesign {
        ExportedDesign(sessionID: projectSessionID, revisionID: selectedRevisionID, geometry: displayedMesh?.stepPath)
    }

    func exportSTEP() {
        guard canExport else { return }
        let design = designForSTEP(), panel = NSSavePanel()
        panel.identifier = NSUserInterfaceItemIdentifier("LAD.ExportSTEP")
        panel.title = "Export design"
        panel.allowedContentTypes = [UTType(filenameExtension: "step") ?? .data]
        panel.nameFieldStringValue = "\(SuggestedFilename.stem(projectDisplayName)).step"
        let options = STEPExportOptionsView(panel: panel, projectName: SuggestedFilename.stem(projectDisplayName), defaults: defaults)
        panel.accessoryView = options
        guard let url = exportDestination(panel, of: design, now: designForSTEP, asFolder: { options.exportIndividualParts }) else { return }
        exportSTEP(to: url, for3DPrinting: options.for3DPrinting,
                   exportIndividualParts: options.exportIndividualParts, replaceExisting: true)
    }

    func exportSelectedPartsSTEP() {
        exportPartsSTEP(selectedPartSolids, title: "Export selected parts", name: SuggestedFilename.stem(projectDisplayName, suffix: " selected parts"))
    }

    /// Export a part or folder by itself, whatever is selected.
    func exportPartsSTEP(in node: PartNode) {
        exportPartsSTEP(node.allSolidIndices, title: "Export parts", name: SuggestedFilename.stem(node.name, fallback: "Part"))
    }

    private func exportPartsSTEP(_ solids: Set<Int>, title panelTitle: String, name: String) {
        let solidCount = currentSolidCount
        let solids = solids.intersection(Set(0..<solidCount))
        guard canExport, !solids.isEmpty else { return }
        let parts = STEPIndividualExport.parts(in: partTree, selected: solids, solidCount: solidCount)
        let design = designForSTEP(), panel = NSSavePanel()
        panel.identifier = NSUserInterfaceItemIdentifier("LAD.ExportSelectedPartsSTEP")
        panel.title = panelTitle
        panel.allowedContentTypes = [UTType(filenameExtension: "step") ?? .data]
        panel.nameFieldStringValue = parts.count == 1 ? parts[0].fileName : "\(name).step"
        let options = STEPExportOptionsView(panel: panel, projectName: SuggestedFilename.stem(projectDisplayName), defaults: defaults)
        panel.accessoryView = options
        guard let url = exportDestination(panel, of: design, now: designForSTEP, asFolder: { options.exportIndividualParts }) else { return }
        exportSTEP(to: url, solidIndices: solids, for3DPrinting: options.for3DPrinting,
                   exportIndividualParts: options.exportIndividualParts, replaceExisting: true)
    }

    /// Export the captured geometry with the current colors, names and folders.
    /// The engine caches session bytes by all of these, selected solids and placement.
    /// For 3D printing, export the printing version with the 3D printing
    /// view's orientations, packing only the exported parts.
    func exportSTEP(to url: URL, solidIndices: Set<Int>? = nil, for3DPrinting: Bool = false,
                    exportIndividualParts: Bool = false, replaceExisting: Bool = false) {
        guard canExport, let preview = posedPreview, let revisionID = selectedRevisionID,
              let revision = revisions.first(where: { $0.id == revisionID }) else { return }
        if let solidIndices, solidIndices.isEmpty || !solidIndices.isSubset(of: Set(0..<preview.solids)) { return }
        let nodes = revision.partLayout?.nodes ?? revision.parts ?? Self.defaultParts(for: preview)
        let colors = Self.completePartColors(in: nodes, stored: revision.partColors ?? [:])
        let exportColors = PartColorState.solidColors(in: nodes, overrides: colors)
        let runtime = python, cores = threads, name = projectDisplayName
        export("STEP", to: url, asFolder: exportIndividualParts) { [self] in
            let output: (files: [Data], parts: [STEPIndividualExport.Part])
            do {
                output = try await stepExportOutput(preview, model: revision.model, solidIndices: solidIndices, name: name, nodes: nodes,
                                                    colors: exportColors, for3DPrinting: for3DPrinting,
                                                    individualParts: exportIndividualParts, python: runtime, threads: cores)
            } catch EngineExportError.nativeArtifactUnavailable {
                // Replay can enumerate solids differently. Bind the
                // captured colors and subset to fresh stable ownership.
                var rebuilt = try await engine.buildPreview(revision.model, python: runtime, threads: cores, validatedHash: revision.validatedHash)
                if let motion = rebuilt.assemblyMotion {
                    rebuilt.assemblyPose = try motion.solve(parts: rebuilt.parts ?? [], positions: preview.assemblyPose?.positions ?? [:])
                }
                try Task.checkCancellation()
                let restored = try Self.restoredPartState(for: revision, preview: rebuilt, selected: solidIndices ?? [])
                let rebuiltNodes = restored.layout?.nodes ?? restored.parts
                let rebuiltColors = PartColorState.solidColors(in: rebuiltNodes, overrides: colors)
                if selectedRevisionID == revisionID, let index = revisions.firstIndex(where: { $0.id == revisionID && $0.model == revision.model }) {
                    try cacheReplayedPreview(rebuilt, at: index)
                }
                output = try await stepExportOutput(rebuilt, model: revision.model,
                                                    solidIndices: solidIndices == nil ? nil : restored.selected,
                                                    name: name, nodes: rebuiltNodes, colors: rebuiltColors,
                                                    for3DPrinting: for3DPrinting,
                                                    individualParts: exportIndividualParts, python: runtime, threads: cores)
            }
            return {
                if exportIndividualParts {
                    try STEPIndividualExport.write(output.files, parts: output.parts, to: url, replaceExisting: replaceExisting)
                } else {
                    try output.files[0].write(to: url, options: .atomic)
                }
            }
        }
    }

    /// Prepares an export, then writes it with what that returns. The export
    /// holds all it writes, so later changes to the design leave it as it is,
    /// and it ends without a word only when the user stops it or closes the design.
    private func export(_ format: String, to url: URL, asFolder: Bool = false,
                        preparing: @escaping @MainActor () async throws -> @Sendable () throws -> Void) {
        do { try ExportTarget.check(url, asFolder: asFolder) }
        catch { self.error = "Export failed. \(error.localizedDescription)"; return }
        let token = UUID(), sessionID = projectSessionID
        operationID = token
        isWorking = true; activity = "Exporting \(format)…"; error = nil
        operation = Task {
            var failure: String?
            do {
                let write = try await preparing()
                try Task.checkCancellation()
                let writing = Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    try write()
                }
                try await withTaskCancellationHandler {
                    try await writing.value
                } onCancel: { writing.cancel() }
            } catch is CancellationError {
                failure = Self.changedDuringExport(url)
            } catch {
                failure = "Export failed. \(error.localizedDescription)"
            }
            guard !Task.isCancelled, projectSessionID == sessionID else { return }
            if let failure { error = failure } else { notice = "\(format) exported · \(url.lastPathComponent)" }
            // Showing another version replaces the operation.
            guard operationID == token else { return }
            activity = failure == nil ? "Ready" : "Export needs attention"; isWorking = false; operation = nil
        }
    }

    private func stepExportOutput(_ preview: PreviewMesh, model: ModelSpec, solidIndices: Set<Int>?, name: String, nodes: [PartNode],
                                  colors: [Int: PartColor], for3DPrinting: Bool, individualParts: Bool,
                                  python: String, threads: Int) async throws -> (files: [Data], parts: [STEPIndividualExport.Part]) {
        var source = preview
        var transforms: [Int: [Double]] = [:]
        let names = STEPItem(design: name, parts: nodes)
        // Exports for 3D printing always use both the printing version and its
        // plate layout, as the two 3D printing views together show them.
        if for3DPrinting {
            let exported = solidIndices ?? Set(0..<preview.solids)
            source = try await printVersion(of: preview, model: model)
            transforms = try await PrintLayout.transforms(for: exported,
                orientations: printOrientations(of: source, solids: exported))
        }
        if individualParts {
            let parts = STEPIndividualExport.parts(in: nodes, selected: solidIndices, solidCount: source.solids)
            let files = try await engine.exportSTEPParts(source, parts: parts.map(\.solidIndices), solidColors: colors,
                                                         solidTransforms: transforms, names: names, python: python, threads: threads)
            return (files, parts)
        }
        let data = try await engine.exportSTEP(source, solidIndices: solidIndices, solidColors: colors,
                                               solidTransforms: transforms, names: names, python: python, threads: threads)
        return ([data], [])
    }

    /// Only flat faces have an exact 2D drawing.
    func canExportFaceDXF(_ face: CADFeatureID) -> Bool {
        canExport && face.kind == .face && displayedMesh?.topology?.face(for: face)?.type == "PLANE"
    }

    func exportFaceDXF(_ face: CADFeatureID) {
        guard canExportFaceDXF(face) else { return }
        let design = designForDXF(), panel = NSSavePanel()
        panel.identifier = NSUserInterfaceItemIdentifier("LAD.ExportFaceDXF")
        panel.title = "Export face as DXF"
        panel.allowedContentTypes = [UTType(filenameExtension: "dxf") ?? .data]
        panel.nameFieldStringValue = FaceDXFExport.fileName(design: projectDisplayName,
                                                            part: FaceDXFExport.partName(for: face.solidIndex, in: partTree))
        // Face indices belong to the displayed geometry; never apply them to a replacement.
        guard let url = exportDestination(panel, of: design, now: designForDXF) else { return }
        exportFaceDXF(face, to: url)
    }

    /// Draw the face from the displayed native geometry.
    func exportFaceDXF(_ face: CADFeatureID, to url: URL) {
        guard canExportFaceDXF(face), let preview = displayedMesh else { return }
        let runtime = python, cores = threads
        export("DXF", to: url) { [self] in
            let data = try await engine.exportFaceDXF(preview, face: face, python: runtime, threads: cores)
            return { try data.write(to: url, options: .atomic) }
        }
    }

    private var autosaveTitle: String { title }
    /// The filename the design's name gives it.
    private var filenameStem: String { projectName ?? ProjectAutosaveStore.filenameStem(title) }

    /// The filename to save the design under, after the name in the header.
    func suggestedFilename(suffix: String = "") -> String {
        SuggestedFilename.stem(projectDisplayName, dropping: [".lad"], suffix: suffix)
    }

    /// Identifies this design's agent conversation on this Mac once it has a file.
    private var agentConversationKey: AgentConversationKey? {
        (autosavedProjectURL ?? projectURL).map {
            AgentConversationKey(path: ProjectFileOrigin.canonicalURL($0).path, projectID: projectID)
        }
    }

    private func followProjectFileForPermissions() {
        if !startsProject { permissions.follow(agentConversationKey, for: permissionDesign) }
    }

    private func rememberAutosavedProject(_ url: URL) {
        guard projectReady else { return }
        if url != lastRememberedProjectURL || (lastNotedRecentURL == nil && onRecentProjectChanged != nil && !revisions.isEmpty) {
            let canonical = ProjectFileOrigin.canonicalURL(url)
            if canonical != lastNotedRecentURL { noteRecentProject(at: canonical) }
            lastRememberedProjectURL = url
        }
        guard isActiveProject else { return }
        if defaults.string(forKey: Self.recentProjectPathKey) != url.path {
            defaults.set(url.path, forKey: Self.recentProjectPathKey)
        }
        if defaults.string(forKey: Self.recentProjectIDKey) != projectID.uuidString {
            defaults.set(projectID.uuidString, forKey: Self.recentProjectIDKey)
        }
        let number = autosaveStore.fileNumber(of: projectID, at: url)
        if (defaults.object(forKey: Self.recentProjectFileNumberKey) as? NSNumber)?.uint64Value != number {
            defaults.set(number.map(NSNumber.init(value:)), forKey: Self.recentProjectFileNumberKey)
        }
    }

    func noteProjectOpened(fallbackURL: URL? = nil) {
        guard projectReady, let url = autosavedProjectURL ?? projectURL ?? fallbackURL else { return }
        noteRecentProject(at: url)
        checkForNewerFile()
    }

    /// Open Recent lists a design once it contains its initial design, whose
    /// title also names a new design's file.
    private func noteRecentProject(at url: URL) {
        guard let onRecentProjectChanged, !revisions.isEmpty else { return }
        let canonical = ProjectFileOrigin.canonicalURL(url)
        let previous = lastNotedRecentURL.flatMap { $0 == canonical ? nil : $0 }
        onRecentProjectChanged(canonical, previous)
        lastNotedRecentURL = canonical
    }

    func setActiveProject(_ active: Bool) {
        isActiveProject = active
        guard active, let url = autosavedProjectURL else { return }
        rememberAutosavedProject(url)
        checkForNewerFile()
        checkForConflictVersions()
    }

    private func restore(_ project: LADProject, from source: URL?) {
        onProjectAgentInvalidated?()
        codex.endConversation()
        cancelProjectThumbnail()
        opening = nil
        projectReady = false
        // Existing files retain normal autosaving, including empty archives.
        projectSavingEnabled = true
        clearSaveConflict()
        conflictVersionPromptTask?.cancel(); conflictVersionPromptTask = nil
        stopCheckingProjectFile()
        holdsDerivedSaves = false; needsStoredRevision = false
        projectFileOrigin = project.fileOrigin
        hasUnsavedChanges = false
        resetQueueWork()
        projectSessionID = UUID()
        projectID = project.projectID ?? UUID()
        autosavedProjectURL = nil
        lastNotedRecentURL = nil
        lastRememberedProjectURL = nil
        measurementCache = [:]
        pendingProjectRename = false
        projectName = project.projectName
        recentPartColors = project.recentPartColors ?? []
        projectMaterials = project.projectMaterials ?? []
        // Reading the design validated its library.
        library = ProjectLibrary(validated: project.library ?? [])
        libraryExpandedFolderIDs = Set(project.libraryExpandedFolderIDs ?? [])
        saveNewCopiesLibrary = project.saveNewCopiesLibrary ?? false
        partsPaneFraction = project.partsPaneFraction
        projectActivity.restore(project.taskAudits ?? [])
        showGrid = project.showGrid ?? true
        resetPrintGeometry()
        projectionMode = project.projectionMode ?? .perspective
        displayMode = project.displayMode ?? .edges
        codexSettings = normalizedCodexSettings(project.codexSettings ?? CodexProjectSettings())
        agentFollowsNewDesignPreference = false
        messages = project.messages; revisions = project.revisions; recentPreviewRevisionIDs = []
        conversationFocus = nil; pendingRequestSelection = nil
        selectedRevisionID = project.selectedRevisionID ?? revisions.last?.id
        mesh = nil; builtRevisionID = nil
        // Set after the previous design's geometry is gone, so it never
        // starts printing work for that design.
        printVersionView = project.printVersionView ?? false
        printLayoutView = project.printLayoutView ?? false
        queuedRequests = project.queuedRequests ?? []
        // Reopening a file restores intent, never starts agent work by itself.
        queuePaused = !queuedRequests.isEmpty
        prompt = project.draftPrompt ?? ""
        pendingAttachments = project.draftAttachments ?? []
        error = nil; notice = nil; saveStatus = nil
        selectedSolids = []; selectedPartNodeIDs = []; hiddenSolids = []
        useSavedThumbnail(project.thumbnailData)
        savedProject = Self.withoutPreviews(projectSnapshot())
        fileNameIsNew = false
        givenProjectName = source.flatMap { autosaveStore.givenName(ofOpening: project, at: $0) }
        if let givenProjectName { projectName = givenProjectName }
    }

    /// Package loading already checks this optional image against its
    /// persisted presentation identity. Keep it during replay; a matching
    /// validation receipt can bind it to the new session's artifact paths.
    private func useSavedThumbnail(_ bytes: Data?) {
        guard let bytes, let revision = revisions.first(where: { $0.id == selectedRevisionID }) else { return }
        projectThumbnailData = bytes
        projectThumbnailImagePresentation = ProjectThumbnailPresentation(revisionID: revision.id,
            generation: projectThumbnailRevisionGeneration, validationHash: revision.validatedHash,
            projection: projectionMode, display: displayMode, hiddenSolids: Set(revision.hiddenSolids ?? []))
    }

    /// Saves what this Mac worked out from the design's saved contents,
    /// rather than a change the user or an agent made. LAD works it out again
    /// when it could not be saved, so the user hears of neither.
    private func autosaveDerived() {
        if !holdsDerivedSaves { autosave(quietly: true) }
    }

    /// `retrying` tells LAD's own further attempts at a failed save from every
    /// other save. The user need not notice these, nor the ones made `quietly`.
    private func autosave(retrying: Bool = false, quietly: Bool = false) {
        guard canSaveProject, !isLoadingNewerFile else { return }
        saveRetryTask?.cancel(); saveRetryTask = nil
        saveRetryDelay = saveRetryDelays.lowerBound
        isRetryingSave = retrying
        // This snapshot includes the latest draft, divider and audit edits.
        // Their pending timers would only request the same save again.
        autosaveDebounceTask?.cancel(); autosaveDebounceTask = nil
        projectActivity.cancelPendingSave()
        hasUnsavedChanges = true
        autosaveSequence += 1
        holdsDerivedSaves = false
        guard saveConflict == nil else { return }
        guard !newerFileWaits, !newerFileShows else { holdsSave = true; return }
        // One autosave is written at a time. However many changes arrive
        // meanwhile, a single follow-up then writes the latest snapshot.
        if autosaveWrite?.session == projectSessionID {
            autosaveWrite?.followUp = true
            if !retrying, !quietly { saveStatus = "Saving…" }
            return
        }
        let snapshot = projectSnapshot(), sequence = autosaveSequence, sessionID = projectSessionID
        let documentID = projectID, name = autosaveTitle, preferredURL = autosavedProjectURL
        let preferExactName = pendingProjectRename
        autosaveWrite = AutosaveWrite(session: sessionID)
        startedSaves += 1
        if !retrying, !quietly { saveStatus = "Saving…" }
        Task {
            do {
                let url = try await autosaveStore.write(project: snapshot, projectID: documentID, title: name,
                                                       sequence: sequence, preferredURL: preferredURL,
                                                       preferExactName: preferExactName)
                if projectSessionID == sessionID {
                    // The file has its name even when the design changed meanwhile.
                    if sequence > savedSequence {
                        if projectURL != url { projectURL = url }
                        autosavedProjectURL = url
                    }
                    noteSaved(snapshot, sequence: sequence)
                }
                if projectSessionID == sessionID, autosaveSequence == sequence {
                    rememberAutosavedProject(url)
                    pendingProjectRename = false
                    hasUnsavedChanges = false
                    saveStatus = nil
                }
            } catch where error is ProjectSaveConflict || error is ProjectFileMissing {
                if projectSessionID == sessionID, autosaveSequence == sequence { refusedSave = error; checkForNewerFile() }
            } catch {
                if projectSessionID == sessionID, autosaveSequence == sequence { recordSaveFailure(error) }
            }
            finishAutosaveWrite(session: sessionID)
        }
    }

    private func finishAutosaveWrite(session: UUID) {
        guard let write = autosaveWrite, write.session == session else { return }
        autosaveWrite = nil
        // Whoever asked for it has set the status.
        if write.followUp, projectSessionID == session { autosave(retrying: isRetryingSave, quietly: true) }
    }

    private func recordSaveFailure(_ failure: Error) {
        // The file has every change, and lacks only what LAD works out again.
        // Without its file, though, only this window has the design.
        if saveConflict == nil, !(failure is ProjectSaveConflict), !(failure is ProjectFileMissing),
           (failure as? ProjectUnavailable)?.isOnDisk != false, !hasChangesSinceSaved() {
            hasUnsavedChanges = false; saveStatus = nil
            return
        }
        saveStatus = "Not saved: \(failure.localizedDescription)"
        if let conflict = failure as? ProjectSaveConflict {
            // LAD's own attempt opens no dialog. The header offers the choice.
            if isRetryingSave { presentedSaveConflict = conflict }
            saveConflict = conflict
            return
        }
        // The file holds this window's version now.
        if failure is ProjectRenameFailure { saveConflict = nil }
        guard saveConflict == nil, hasUnsavedChanges else { return }
        isRetryingSave = false
        if !retriesSave { retriesSave = true }
        scheduleSaveRetry()
    }

    /// The wait before the next attempt doubles from the first to the last of these.
    @ObservationIgnored var saveRetryDelays = Duration.seconds(5)...Duration.seconds(300)
    @ObservationIgnored private(set) var saveRetryDelay = Duration.seconds(5)
    @ObservationIgnored private var saveRetryTask: Task<Void, Never>?
    @ObservationIgnored private var isRetryingSave = false
    /// The design is leaving its last window, or LAD is quitting.
    @ObservationIgnored private var isClosed = false

    private func scheduleSaveRetry() {
        saveRetryTask?.cancel(); saveRetryTask = nil
        guard retriesSave, !isClosed, !isQuitting else { return }
        let delay = saveRetryDelay
        saveRetryTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self else { return }
            retrySave(automatically: true)
            // Every other attempt starts over with the shortest wait.
            saveRetryDelay = min(delay * 2, saveRetryDelays.upperBound)
        }
    }

    private func stopRetryingSave() {
        saveRetryTask?.cancel(); saveRetryTask = nil
        isRetryingSave = false
        if retriesSave { retriesSave = false }
    }

    /// Tries again to save what could not be saved. Every attempt ends saved,
    /// in a conflict or in `recordSaveFailure`, which plans the next one.
    func retrySave(automatically: Bool = false) {
        guard retriesSave, !isClosed, !isQuitting, !isFlushingProject else { return }
        autosave(retrying: automatically)
    }

    /// The design's file holds one version, so nothing is left to choose.
    private func clearSaveConflict() {
        saveConflict = nil
        presentedSaveConflict = nil
        saveConflictPromptTask?.cancel(); saveConflictPromptTask = nil
    }

    /// Shared document views coalesce onto one native conflict sheet.
    func presentSaveConflict(in window: NSWindow?,
        choose: @escaping @MainActor (ProjectSaveConflict, NSWindow) async -> ProjectSaveConflictPrompt.Choice = ProjectSaveConflictPrompt.choose) {
        guard let window, let conflict = unpresentedSaveConflict, saveConflictPromptTask == nil else { return }
        presentedSaveConflict = conflict
        let session = projectSessionID
        saveConflictPromptTask = Task { [weak self] in
            let choice = await choose(conflict, window)
            guard let self, self.projectSessionID == session else { return }
            self.saveConflictPromptTask = nil
            do { try await self.resolveSaveConflict(choice) }
            catch { self.recordSaveFailure(error) }
            self.drainQueueIfPossible()
        }
    }

    func retrySaveConflict(in window: NSWindow?) {
        presentedSaveConflict = nil
        presentSaveConflict(in: window)
    }

    func resolveSaveConflict(_ choice: ProjectSaveConflictPrompt.Choice, closing: Bool = false) async throws {
        guard var conflict = saveConflict, projectReady else { return }
        if case .cancel = choice { presentedSaveConflict = conflict; return }
        // A request sent meanwhile, from another window of the design,
        // finishes on the version it is changing. Then the design asks again.
        if hasRequestInProgress { presentedSaveConflict = nil; return }
        autosaveDebounceTask?.cancel(); autosaveDebounceTask = nil
        let session = projectSessionID
        isResolvingSaveConflict = true
        defer { if projectSessionID == session { isResolvingSaveConflict = false; sendHeldRequest() } }
        startedSaves += 1
        saveStatus = "Saving…"; hasUnsavedChanges = true
        do {
            // The file can have another name since the design asked. A link in
            // its place is what the choice is about, not the item it leads to.
            var file = autosavedProjectURL ?? conflict.file.url
            if let url = await autosaveStore.locateFile(projectID: projectID, origin: projectFileOrigin, at: file, movedTo: movedProjectURL, savedSequence: savedSequence) {
                guard projectSessionID == session else { return }
                followFile(to: url)
                file = url
            }
            conflict.file.url = ProjectFileOrigin.canonicalURL(file)
            switch choice {
            case .cancel: return
            case .overwrite: try await overwriteChangedFile(conflict, at: file)
            case .keepBoth: try await loadNewerFile(at: file, keepingCopy: true, displaying: !closing)
            case .useNewer: try await loadNewerFile(at: file, keepingCopy: false, displaying: !closing)
            }
        } catch {
            if projectSessionID == session { recordSaveFailure(error) }
            throw error
        }
        if closing { try await flushProject() }
    }

    private func overwriteChangedFile(_ conflict: ProjectSaveConflict, at file: URL) async throws {
        let session = projectSessionID
        // The file can have been given a name since the design asked.
        await takeGivenFileName(at: file)
        guard projectSessionID == session else { return }
        autosaveSequence += 1
        let sequence = autosaveSequence
        let snapshot = projectSnapshot()
        let url = try await autosaveStore.write(project: snapshot, projectID: projectID, title: autosaveTitle,
            sequence: sequence, preferredURL: file, preferExactName: pendingProjectRename,
            resolving: conflict)
        guard projectSessionID == session else { return }
        noteSaved(snapshot, sequence: sequence)
        autosavedProjectURL = url
        if projectURL != url { projectURL = url }
        rememberAutosavedProject(url)
        pendingProjectRename = false
        saveConflict = nil
        if autosaveSequence == sequence {
            hasUnsavedChanges = false; saveStatus = nil
        } else { autosave() }
    }

    /// The name someone gave the design's renamed file, unless it was looked
    /// at already, becomes the design's.
    private func takeGivenFileName(at file: URL) async {
        let session = projectSessionID
        guard fileNameIsNew, !pendingProjectRename,
              let changed = try? await Task.detached(priority: .userInitiated, operation: { try ProjectAutosaveStore.readProject(from: file) }).value,
              let givenName = autosaveStore.givenName(of: changed, at: file), projectSessionID == session, !pendingProjectRename else { return }
        projectName = givenName
    }

    /// Shows the newer file in this window. The version shown until now is
    /// first saved beside it as a design of its own, or given up.
    private func loadNewerFile(at url: URL, keepingCopy: Bool, displaying: Bool) async throws {
        let session = projectSessionID, identity = UUID()
        var copy: (url: URL, origin: ProjectFileOrigin)?
        while projectSessionID == session {
            let open = projectSnapshot(), sequence = autosaveSequence
            if keepingCopy {
                copy = try await autosaveStore.saveCopy(open, identity: identity, beside: url, replacing: copy?.url)
                guard projectSessionID == session else { return }
            }
            let file: LADProject
            do { file = try await Self.readWholeProject(at: url) }
            catch {
                guard projectSessionID == session else { return }
                let reason = "“\(url.deletingPathExtension().lastPathComponent)” could not be opened."
                let failure = ProjectSaveFailure.describing(error, reading: url)
                guard let copy else { throw LADError.message("\(reason) \(failure.localizedDescription)") }
                // The copy holds everything here, so the window goes on in it.
                projectID = identity
                projectName = ProjectAutosaveStore.projectName(ofFileAt: copy.url)
                fileNameIsNew = false; givenProjectName = nil
                projectFileOrigin = copy.origin
                autosavedProjectURL = copy.url
                projectURL = copy.url
                pendingProjectRename = false
                noteRecentProject(at: copy.url)
                savedProject = Self.withoutPreviews(projectSnapshot())
                saveConflict = nil; saveStatus = nil; hasUnsavedChanges = false
                if autosaveSequence != sequence { autosave() }
                self.error = "\(reason) This window shows your version, saved as “\(copy.url.deletingPathExtension().lastPathComponent)”.\n\n\(failure.localizedDescription)"
                return
            }
            let givenName = autosaveStore.givenName(of: file, at: url)
            guard projectSessionID == session else { return }
            // A change made meanwhile belongs in the copy too.
            guard autosaveSequence == sequence else { continue }
            followFile(to: url)
            show(ProjectReconciliation.load(file, keepingRequestOf: open, base: savedProject), of: file, givenName: givenName, displaying: displaying)
            if let copy {
                notice = "Your version was saved as “\(copy.url.deletingPathExtension().lastPathComponent)”"
                onRecentProjectChanged?(ProjectFileOrigin.canonicalURL(copy.url), nil)
                noteRecentProject(at: url)
            }
            return
        }
    }

    /// A file that is still arriving becomes readable within moments, or not at all for now.
    private static func readWholeProject(at url: URL) async throws -> LADProject {
        for delay in [100, 200, 400, 800] {
            if let project = try? await Task.detached(priority: .userInitiated, operation: { try ProjectAutosaveStore.readProject(from: url) }).value {
                return project
            }
            try await Task.sleep(for: .milliseconds(delay))
        }
        return try await Task.detached(priority: .userInitiated) { try ProjectAutosaveStore.readProject(from: url) }.value
    }

    // MARK: - Newer files

    private static func withoutPreviews(_ project: LADProject) -> LADProject {
        var project = project
        for index in project.revisions.indices where project.revisions[index].preview != nil { project.revisions[index].preview = nil }
        return project
    }

    private func noteSaved(_ snapshot: LADProject, sequence: Int) {
        // An older save can finish after the one that superseded it.
        guard sequence > savedSequence else { return }
        savedSequence = sequence
        savedProject = Self.withoutPreviews(snapshot)
        if snapshot.projectName == projectName { fileNameIsNew = false; givenProjectName = nil }
    }

    /// The design to compare with its file, which has no part in a name only
    /// the file was given.
    private func comparedSnapshot() -> LADProject {
        var project = projectSnapshot()
        if givenProjectName != nil, projectName == givenProjectName { project.projectName = savedProject?.projectName }
        return project
    }

    private func hasChangesSinceSaved() -> Bool {
        pendingProjectRename || savedProject.map { ProjectReconciliation.hasChanges(comparedSnapshot(), since: $0) } ?? true
    }

    private func monitorProjectFile() {
        projectFileMonitor = autosavedProjectURL.map { url in
            ProjectFileMonitor(url: url, onConflictVersions: { [weak self] in
                Task { @MainActor in self?.checkForConflictVersions() }
            }) { [weak self] location in
                Task { @MainActor in
                    guard let self, self.autosavedProjectURL == url else { return }
                    if location != url { self.movedProjectURL = location }
                    self.checkForNewerFile()
                }
            }
        }
    }

    private func stopCheckingProjectFile() {
        projectFileCheck?.cancel(); projectFileCheck = nil
        projectFileCheckRepeats = false
        newerFileWaits = false; newerFileShows = false
        refusedSave = nil; holdsSave = false; heldRequest = nil
    }

    /// Whether the file changed since the last look at it, which this starts
    /// if needed. A look at a file saved here holds nothing up.
    private func mustCheckFile() -> Bool {
        guard autosavedProjectURL != nil, saveConflict == nil,
              newerFileWaits || newerFileShows || autosaveStore.hasUncheckedFile(projectID: projectID) else { return false }
        // A look under way can have read the file before it changed.
        checkForNewerFile()
        return projectFileCheck != nil
    }

    private func sendHeldRequest() {
        guard let held = heldRequest else { return }
        heldRequest = nil
        guard held.newerVersionsLoaded == newerVersionsLoaded, held.text == prompt, saveConflict == nil else { return }
        submit(fileChecked: true)
    }

    /// The queue waits for a newer file to be brought in, and for the user's
    /// choice when it needs one.
    private var awaitsNewerFile: Bool {
        newerFileWaits || isResolvingSaveConflict || saveConflictPromptTask != nil || unpresentedSaveConflict != nil
    }

    /// Work a newer file must not interrupt.
    private var isBusyForNewerFile: Bool {
        isWorking || isGrabbingAssembly || isSolvingAssembly || editingQueuedRequestID != nil ||
            isSendingQueuedRequestID != nil || !preparingQueuedRequestIDs.isEmpty || isReadingPromptAttachments ||
            partColorEditor != nil
    }

    @ObservationIgnored var newerFileArrivalLimit = Duration.seconds(120)
    private static let newerFileArriving = "Changes made elsewhere are still arriving"

    /// Looks for a version of the design another Mac or program saved, and
    /// brings it in.
    func checkForNewerFile() {
        guard canSaveProject, autosavedProjectURL != nil, saveConflict == nil, saveConflictPromptTask == nil,
              !isResolvingSaveConflict, !isFlushingProject, !isQuitting else { return }
        guard projectFileCheck == nil else { projectFileCheckRepeats = true; return }
        let session = projectSessionID
        projectFileCheck = Task { [weak self] in await self?.runProjectFileChecks(session: session) }
    }

    private func runProjectFileChecks(session: UUID) async {
        var delay = Duration.milliseconds(250), waited = Duration.zero
        while !Task.isCancelled, projectSessionID == session {
            projectFileCheckRepeats = false
            do {
                try await bringInNewerFile(displaying: true)
                // Answering a conflict reads the file again.
                guard projectFileCheckRepeats, saveConflict == nil else { break }
                delay = .milliseconds(250); waited = .zero
            } catch {
                guard !Task.isCancelled, projectSessionID == session else { return }
                guard waited < newerFileArrivalLimit, let url = autosavedProjectURL,
                      !(await Task.detached { ProjectAutosaveStore.isUnsupported(url) }.value) else {
                    await giveUpOnNewerFile()
                    break
                }
                guard !Task.isCancelled, projectSessionID == session else { return }
                if waited >= .seconds(1) {
                    if hasUnsavedChanges { saveStatus = "Not saved: \(Self.newerFileArriving)." }
                    if notice == nil { notice = Self.newerFileArriving }
                }
                do { try await Task.sleep(for: delay) } catch { return }
                waited += delay
                delay = min(delay * 2, .seconds(10))
            }
        }
        guard !Task.isCancelled, projectSessionID == session else { return }
        projectFileCheck = nil
        if notice == Self.newerFileArriving { notice = nil }
        if !newerFileWaits {
            let saves = refusedSave != nil || holdsSave
            refusedSave = nil; holdsSave = false
            if saves, hasUnsavedChanges { autosave(retrying: isRetryingSave) }
            sendHeldRequest()
        }
        drainQueueIfPossible(fileChecked: true)
    }

    /// The newer file can't be read. What waits for it goes on once the user
    /// chooses, as when both versions changed.
    private func giveUpOnNewerFile() async {
        let session = projectSessionID
        let conflict = await unreadableFileConflict()
        guard projectSessionID == session, !Task.isCancelled else { return }
        newerFileWaits = false
        let queueWaits = queueCanAdvance && !queuePaused && !queuedRequests.isEmpty
        guard hasUnsavedChanges || heldRequest != nil || queueWaits else { return }
        recordSaveFailure(conflict)
    }

    private func unreadableFileConflict() async -> ProjectSaveConflict {
        await autosaveStore.fileConflict(at: autosavedProjectURL ?? ProjectAutosaveStore.defaultDirectory, projectID: projectID)
    }

    /// Whether there was a newer file. Throws while only part of it has arrived.
    @discardableResult
    private func bringInNewerFile(displaying: Bool) async throws -> Bool {
        guard let url = autosavedProjectURL else { return false }
        let session = projectSessionID
        let state: ProjectAutosaveStore.FileState
        do {
            state = try await autosaveStore.checkFile(projectID: projectID, origin: projectFileOrigin, at: url, movedTo: movedProjectURL,
                                                      savedSequence: savedSequence, readsName: fileNameIsNew)
        } catch {
            // What becomes of an unreadable file is decided where it is now.
            let located = await autosaveStore.locateFile(projectID: projectID, origin: projectFileOrigin, at: url, movedTo: movedProjectURL, savedSequence: savedSequence)
            if let located, projectSessionID == session, !Task.isCancelled { followFile(to: located) }
            throw error
        }
        guard projectSessionID == session, !Task.isCancelled else { return false }
        guard case .newer(let newer) = state else {
            newerFileWaits = false
            // Another try would find the file missing again.
            if displaying, let refusal = refusedSave as? ProjectFileMissing { refusedSave = nil; recordSaveFailure(refusal) }
            return false
        }
        let file = newer.project
        newerFileShows = true
        defer { newerFileShows = false }
        autosaveStore.newerFileWasReported(projectID: projectID)
        followFile(to: newer.url)
        while projectSessionID == session, !Task.isCancelled {
            if displaying, isBusyForNewerFile, !hasRequestInProgress { waitForWorkToEnd(); return true }
            var open = comparedSnapshot(), base = savedProject
            let sequence = autosaveSequence
            if givenProjectName != nil, projectName == givenProjectName, file.projectName == givenProjectName {
                // Another Mac saved the name the file was given.
                open.projectName = givenProjectName; base?.projectName = givenProjectName
            }
            let merge = await Task.detached(priority: .userInitiated) { [open, base] in
                base.flatMap { ProjectReconciliation.merge(file: file, open: open, base: $0) }
            }.value
            guard projectSessionID == session, !Task.isCancelled else { return true }
            guard autosaveSequence == sequence else { continue }
            if displaying, hasRequestInProgress {
                // What changed elsewhere beside the contents doesn't concern the request.
                guard let merge, !merge.loadsContents else {
                    if merge == nil { saveStatus = "Not saved: The design was also changed elsewhere." }
                    waitForWorkToEnd()
                    return true
                }
            } else if displaying, isBusyForNewerFile { continue }
            newerFileWaits = false
            if let merge {
                if newer.isLatest || !fileNameIsNew { show(merge, of: file, givenName: newer.givenName, displaying: displaying) }
                else { show(merge, of: file, givenName: nil, displaying: displaying); fileNameIsNew = true }
            } else if let origin = file.fileOrigin {
                hasUnsavedChanges = true
                recordSaveFailure(ProjectSaveConflict(file: origin, content: file.projectID == projectID ? .newerVersion : .anotherDesign))
            }
            return true
        }
        return true
    }

    /// The design's file has another name now. Saves go on there.
    private func followFile(to url: URL) {
        guard let former = autosavedProjectURL, ProjectFileOrigin.canonicalURL(former) != ProjectFileOrigin.canonicalURL(url) else { return }
        autosavedProjectURL = url
        projectURL = url
        projectFileOrigin?.url = ProjectFileOrigin.canonicalURL(url)
        fileNameIsNew = true
        rememberAutosavedProject(url)
    }

    private func waitForWorkToEnd() {
        newerFileWaits = true
        withObservationTracking { _ = isBusyForNewerFile } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.newerFileWaits else { return }
                if self.isBusyForNewerFile { self.waitForWorkToEnd() } else { self.checkForNewerFile() }
            }
        }
    }

    /// Shows what the design's newer file and this window make together. The
    /// window keeps its camera, section and panes. Without newer contents,
    /// work in progress goes on. `givenName` counts once the file was renamed
    /// while the design is open, unless the design was named otherwise.
    private func show(_ merge: ProjectReconciliation.Merge, of file: LADProject, givenName: String?, displaying: Bool) {
        let project = merge.project
        isLoadingNewerFile = true
        autosaveDebounceTask?.cancel(); autosaveDebounceTask = nil
        // Saves already on their way started from the former file.
        autosaveSequence += 1
        projectFileOrigin = file.fileOrigin
        // A name given here still goes to the file, even its saved one.
        let isRenamed = pendingProjectRename && project.projectName == projectName
        let takesGivenName = !isRenamed && (fileNameIsNew || givenProjectName != nil) && project.projectName == file.projectName
        fileNameIsNew = false
        givenProjectName = takesGivenName ? givenName : nil
        let name = givenProjectName ?? project.projectName
        if projectName != name { projectName = name }
        if let id = file.projectID, id != projectID { projectID = id }
        if let autosavedProjectURL { rememberAutosavedProject(autosavedProjectURL) }
        pendingProjectRename = isRenamed
        if merge.loadsContents {
            // Agents know the former contents.
            onProjectAgentInvalidated?()
            codex.endConversation()
            let queue = project.queuedRequests ?? []
            if queuedRequests != queue {
                queuedRequests = queue
                queuedRequestErrors = [:]; queuePauseReason = nil
                queuePaused = !queue.isEmpty; queueCanAdvance = false
            }
            if let editing = editingQueuedRequestID, !queue.contains(where: { $0.id == editing }) {
                restoreQueuedRequestComposerDraft()
                refreshSteeringAvailability()
            }
            if projectMaterials != project.projectMaterials ?? [] { projectMaterials = project.projectMaterials ?? [] }
            if library.items != project.library ?? [] { library = ProjectLibrary(validated: project.library ?? []) }
            projectActivity.replaceTasks(with: project.taskAudits ?? [])
        } else { projectActivity.updateTasks(from: project.taskAudits ?? []) }
        let settings = normalizedCodexSettings(project.codexSettings ?? CodexProjectSettings())
        if queuedRequestComposerDraft != nil {
            queuedRequestComposerDraft?.prompt = project.draftPrompt ?? ""
            queuedRequestComposerDraft?.attachments = project.draftAttachments ?? []
            queuedRequestComposerDraft?.codexSettings = settings
        } else {
            if prompt != project.draftPrompt ?? "" { prompt = project.draftPrompt ?? "" }
            if pendingAttachments != project.draftAttachments ?? [] { pendingAttachments = project.draftAttachments ?? [] }
            if codexSettings != settings { codexSettings = settings }
        }

        if recentPartColors != project.recentPartColors ?? [] { recentPartColors = project.recentPartColors ?? [] }
        let expanded = Set(project.libraryExpandedFolderIDs ?? [])
        if libraryExpandedFolderIDs != expanded { libraryExpandedFolderIDs = expanded }
        saveNewCopiesLibrary = project.saveNewCopiesLibrary ?? false
        if partsPaneFraction != project.partsPaneFraction { partsPaneFraction = project.partsPaneFraction }

        let shown = revisions.first { $0.id == selectedRevisionID }
        let camera = mesh == nil ? nil : viewportView?.userCameraRig, section = viewportView?.userSectionPlane
        if merge.loadsContents {
            if messages != project.messages { messages = project.messages }
            if let focus = conversationFocus, !messages.contains(where: { $0.id == focus.messageID }) { conversationFocus = nil }
            revisions = keepingPreviews(project.revisions)
            if let display = demonstrationDisplay,
               demonstration(forResponse: display.responseMessageID, index: display.index) != display.demonstration { stopDemonstration() }
        } else { showViewSettings(of: project.revisions) }
        let selected = revisions.first { $0.id == project.selectedRevisionID }
        let reloads = selected?.id != shown?.id || selected?.model != shown?.model
        if selectedRevisionID != selected?.id { selectedRevisionID = selected?.id }
        if !reloads, let selected {
            let hidden = Set(selected.hiddenSolids ?? [])
            if hiddenSolids != hidden {
                hiddenSolids = hidden
                if !hidden.isDisjoint(with: selectedPartSolids) { deselectParts(hidden) }
            }
            if let motion = mesh?.assemblyMotion, selected.jointPositions != shown?.jointPositions {
                requestAssemblyPose(positions: selected.jointPositions ?? Dictionary(uniqueKeysWithValues: motion.joints.map { ($0.id, $0.position) }),
                                    restoring: true)
            }
        }
        if reloads, displaying { mesh = nil; builtRevisionID = nil }
        projectionMode = project.projectionMode ?? .perspective
        displayMode = project.displayMode ?? .edges
        showGrid = project.showGrid ?? true
        printVersionView = project.printVersionView ?? false
        printLayoutView = project.printLayoutView ?? false
        if !merge.needsSave {
            cancelProjectThumbnail()
            useSavedThumbnail(file.thumbnailData)
            scheduleProjectThumbnail()
        }

        var saved = merge.needsSave ? file : Self.withoutPreviews(projectSnapshot())
        saved.projectName = file.projectName
        // A task running elsewhere shows as interrupted, which is no change made here.
        let tasks = Dictionary(taskAudits.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        saved.taskAudits = saved.taskAudits?.map { $0.status == "running" ? tasks[$0.id] ?? $0 : $0 }
        savedProject = saved
        saveConflict = nil; presentedSaveConflict = nil
        saveStatus = nil; hasUnsavedChanges = merge.needsSave || isRenamed || (givenProjectName != nil && !displaying)
        holdsDerivedSaves = true
        isLoadingNewerFile = false
        newerFileShows = false
        if merge.loadsContents {
            newerVersionsLoaded += 1
            notice = "Updated with changes made elsewhere"
        }
        if merge.needsSave || isRenamed, displaying { autosave() }
        guard reloads else { return }
        needsStoredRevision = true
        guard displaying else { return }
        if let camera, let id = selectedRevisionID {
            pendingDemonstrationViewReturn = DemonstrationReturn(revisionID: id, selection: nil, camera: camera, section: section)
            returnsToSectionView = section != nil
        }
        showStoredRevisionIfNeeded()
    }

    /// Displays the version a newer file brought while the design was closing,
    /// or whose build closing it stopped.
    private func showStoredRevisionIfNeeded() {
        guard needsStoredRevision else { return }
        needsStoredRevision = false
        if loadStoredRevision() { applyPendingRequestSelection() }
        else { mesh = nil; builtRevisionID = nil; selectedSolids = []; selectedPartNodeIDs = []; hiddenSolids = [] }
    }

    /// The parts hidden, posed and collapsed elsewhere. Agents' work depends
    /// on the versions, so they change only when these do.
    private func showViewSettings(of incoming: [ProjectRevision]) {
        let incoming = Dictionary(incoming.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var updated = revisions, changed = false
        for index in updated.indices {
            guard let taken = incoming[updated[index].id] else { continue }
            if (updated[index].hiddenSolids ?? []) != (taken.hiddenSolids ?? []) {
                updated[index].hiddenSolids = taken.hiddenSolids; changed = true
            }
            if (updated[index].jointPositions ?? [:]) != (taken.jointPositions ?? [:]) {
                updated[index].jointPositions = taken.jointPositions; changed = true
            }
            if (updated[index].partLayout?.collapsedNodeIDs ?? []) != (taken.partLayout?.collapsedNodeIDs ?? []) {
                if updated[index].partLayout == nil { updated[index].partLayout = taken.partLayout }
                else { updated[index].partLayout?.collapsedNodeIDs = taken.partLayout?.collapsedNodeIDs ?? [] }
                changed = true
            }
        }
        if changed { revisions = updated }
    }

    /// Versions keep the previews this session built for them.
    private func keepingPreviews(_ incoming: [ProjectRevision]) -> [ProjectRevision] {
        let current = Dictionary(revisions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return incoming.map { incoming in
            var revision = incoming
            revision.preview = nil
            guard let shown = current[revision.id], var preview = shown.preview, shown.model == revision.model,
                  let restored = try? Self.restoredPartState(for: revision, preview: preview, selected: []) else { return revision }
            preview.parts = restored.parts
            preview.hasSavedParts = true
            revision.parts = restored.parts
            revision.partLayout = restored.layout
            revision.hiddenSolids = restored.hidden.sorted()
            revision.preview = preview
            return revision
        }
    }

    // MARK: - Conflict versions

    /// Versions of the design iCloud set aside, except those already answered.
    private var conflictVersions: [ProjectConflictVersion] = []
    private var conflictVersionPromptTask: Task<Void, Never>?
    @ObservationIgnored private var conflictVersionCheck: Task<Void, Never>?
    /// LAD asks about a version once. One that was put off, or could not be
    /// kept, is still in iCloud when LAD starts again.
    private static var answeredConflictVersions: Set<ProjectConflictVersion.ID> = []

    /// A version to ask the user about now. A changed file is settled first.
    /// Without a version, the window observes nothing else here.
    var unpresentedConflictVersion: ProjectConflictVersion? {
        guard let version = conflictVersions.first, conflictVersionPromptTask == nil, saveConflictPromptTask == nil,
              unpresentedSaveConflict == nil, projectReady, !isBusyForNewerFile, !isQuitting else { return nil }
        return version
    }

    func checkForConflictVersions() {
        conflictVersionCheck?.cancel(); conflictVersionCheck = nil
        guard let url = autosavedProjectURL else {
            if !conflictVersions.isEmpty { conflictVersions = [] }
            return
        }
        conflictVersionCheck = Task { [weak self, autosaveStore] in
            let found = await autosaveStore.unresolvedConflictVersions(of: url)
            guard let self, !Task.isCancelled else { return }
            let versions = found.filter { !Self.answeredConflictVersions.contains($0.id) }
            if conflictVersions != versions { conflictVersions = versions }
        }
    }

    func presentConflictVersion(in window: NSWindow?,
        choose: @escaping @MainActor (ProjectConflictVersion, String, NSWindow) async -> ProjectConflictVersionPrompt.Choice
            = { await ProjectConflictVersionPrompt.choose($0, ofProjectNamed: $1, in: $2) }) {
        guard let window, let version = unpresentedConflictVersion, let url = autosavedProjectURL else { return }
        let session = projectSessionID
        conflictVersionPromptTask = Task { [weak self] in
            let choice = await choose(version, url.deletingPathExtension().lastPathComponent, window)
            guard let self, projectSessionID == session else { return }
            await settleConflictVersion(version, choice)
            if projectSessionID == session { conflictVersionPromptTask = nil }
        }
    }

    private func settleConflictVersion(_ version: ProjectConflictVersion, _ choice: ProjectConflictVersionPrompt.Choice) async {
        guard let url = autosavedProjectURL else { return }
        let session = projectSessionID
        Self.answeredConflictVersions.insert(version.id)
        // It may have to be downloaded first.
        let saving = "Saving the other version…"
        do {
            switch choice {
            case .cancel: Self.answeredConflictVersions.formUnion(conflictVersions.map(\.id))
            case .discard: try await autosaveStore.discardConflictVersion(version, of: url)
            case .keepBoth:
                notice = saving
                let copy = try await autosaveStore.keepConflictVersion(version, of: url)
                onRecentProjectChanged?(ProjectFileOrigin.canonicalURL(copy), nil)
                guard projectSessionID == session else { return }
                if let autosavedProjectURL { noteRecentProject(at: autosavedProjectURL) }
                notice = "The other version was saved as “\(copy.deletingPathExtension().lastPathComponent)”"
            }
        } catch {
            guard projectSessionID == session else { return }
            if notice == saving { notice = nil }
            self.error = "The other version could not be \(choice == .discard ? "discarded" : "saved as a copy"). LAD asks about it again the next time it starts.\n\n\(error.localizedDescription)"
        }
        conflictVersions.removeAll { Self.answeredConflictVersions.contains($0.id) }
    }

    /// Quitting saves every design, then asks about those it could not save.
    /// A design stays open after all when the user cancels.
    func setQuitting(_ quitting: Bool) {
        isQuitting = quitting
        if !quitting { continueShowing() }
    }

    /// Goes on with a design that was closing.
    func continueShowing() {
        isClosed = false
        // Closing stopped the design's first read.
        if let opening, !isWorking { open(opening) }
        showStoredRevisionIfNeeded()
        if isPreparingPrintView, printViewTask == nil { preparePrintView() }
        if isMeasuring, measurementTask == nil { refreshMeasurements() }
        if let shown = revisions.first(where: { $0.id == builtRevisionID }) { resumeReplayVerification(of: shown) }
        checkForNewerFile()
        retrySave()
    }

    func askAgainAboutSaveConflict() { presentedSaveConflict = nil }

    @discardableResult
    func loadStoredRevision() -> Bool {
        guard let revision = revisions.first(where: { $0.id == selectedRevisionID }) else { return false }
        mesh = nil; builtRevisionID = nil; selectedSolids = []; selectedPartNodeIDs = []
        hiddenSolids = Set(revision.hiddenSolids ?? [])
        if let preview = revision.preview {
            // Session previews retain their native solid artifact for a later
            // export. Returning to a visited revision needs no worker process.
            mesh = preview; builtRevisionID = revision.id
            viewportCommand = ViewportCommand(.fit)
            activity = "Ready"; isWorking = false; operation = nil
            resumeReplayVerification(of: revision)
            return true
        }

        // Generated geometry is reconstructed from the exact saved program. A
        // saved receipt that no longer matches is earned again after display.
        let token = UUID(); operationID = token
        let runtime = python, cores = threads, cache = geometryCache
        isWorking = true; activity = "Preparing preview…"; error = nil
        operation = Task {
            do {
                let cached = await Self.cachedGeometry(for: revision.model, cache: cache, engine: engine,
                                                       python: runtime, threads: cores)
                try Task.checkCancellation()
                let preview: PreviewMesh
                if let cached { preview = cached }
                else { preview = try await engine.buildPreview(revision.model, python: runtime, threads: cores,
                                                               validatedHash: revision.validatedHash, verifyLater: true) }
                guard operationID == token, selectedRevisionID == revision.id, !Task.isCancelled,
                      let index = revisions.firstIndex(where: { $0.id == revision.id }) else { return }
                // Only transient geometry changes here. User edits made while
                // the worker was busy remain authoritative.
                let receipt = revisions[index].validatedHash
                try cacheReplayedPreview(preview, at: index)
                if revisions[index].validatedHash != receipt { autosaveDerived() }
                viewportCommand = ViewportCommand(.fit)
                activity = "Ready"; isWorking = false; operation = nil
                applyPendingRequestSelection()
                if cached == nil { storeViewportGeometry(preview, for: revision.model) }
                verifyReplay(preview, revisionID: revision.id)
            } catch is CancellationError {
                if operationID == token { isWorking = false; activity = "Ready"; operation = nil }
            } catch {
                guard operationID == token else { return }
                // What was reported since it began still stands.
                self.error = [self.error, error.localizedDescription].compactMap { $0 }.joined(separator: "\n\n")
                activity = "Preview needs attention"; isWorking = false; operation = nil
            }
        }
        return true
    }

    /// The cached geometry of a build of `model`, displayed again by `engine`
    /// when another engine displayed it, and then kept. Nil without a cached
    /// solid this engine can display, when the build is replayed instead.
    private static func cachedGeometry(for model: ModelSpec, print: Bool = false, cache: CADGeometryCache?,
                                       engine: EngineService, python: String, threads: Int) async -> PreviewMesh? {
        switch await cache?.entry(for: model, print: print, python: python) {
        case let .display(preview):
            return preview
        case let .solid(solid):
            guard let preview = try? await engine.remesh(solid, spec: model, print: print, python: python, threads: threads)
            else { return nil }
            cache?.store(preview, for: model, print: print, python: python)
            return preview
        case nil:
            return nil
        }
    }

    /// A displayed replay whose saved receipt no longer matched finishes its
    /// exact checks and STEP verification here, then records its receipt. A
    /// failure is reported without removing the displayed design. The checks of
    /// a version displayed earlier give way to these.
    private func verifyReplay(_ preview: PreviewMesh, revisionID: UUID) {
        guard preview.pendingValidationHash != nil, let path = preview.brepPath else { return }
        let runtime = python, cores = threads, session = projectSessionID
        replayVerification?.cancel()
        unverifiedReplays.insert(path)
        replayVerification = Task { [weak self] in
            guard let self else { return }
            do {
                let verified = try await engine.verified(preview, python: runtime, threads: cores)
                unverifiedReplays.remove(path)
                guard projectSessionID == session, let receipt = verified.validatedHash,
                      let index = revisions.firstIndex(where: { $0.id == revisionID }),
                      revisions[index].preview?.brepPath == path else { return }
                verifiedReplayReceipts[path] = receipt
                storeViewportGeometry(verified, for: revisions[index].model)
                var revision = revisions[index]
                revision.preview?.validatedHash = receipt
                revision.preview?.pendingValidationHash = nil
                revision.validatedHash = receipt
                revisions[index] = revision
                autosaveDerived()
            } catch is CancellationError {
            } catch {
                unverifiedReplays.remove(path)
                guard projectSessionID == session, revisions.contains(where: { $0.id == revisionID && $0.preview?.brepPath == path })
                else { return }
                self.error = error.localizedDescription
            }
        }
    }

    /// Checks that gave way to another version or to closing the design start
    /// again when the design shows this version.
    private func resumeReplayVerification(of revision: ProjectRevision) {
        guard let preview = revision.preview, let path = preview.brepPath, unverifiedReplays.contains(path) else { return }
        verifyReplay(preview, revisionID: revision.id)
    }

    /// Keep a newly built, displayed version's geometry for later sessions
    /// once it is validated; a replay still verifying is kept when its
    /// receipt arrives. Geometry loaded from the cache is not stored again.
    private func storeViewportGeometry(_ preview: PreviewMesh, for spec: ModelSpec, print: Bool = false) {
        guard preview.pendingValidationHash == nil, preview.validatedHash != nil else { return }
        geometryCache?.store(preview, for: spec, print: print, python: python)
    }

    private func retainRecentRevisionPreviews(including id: UUID) {
        recentPreviewRevisionIDs.removeAll { $0 == id }
        recentPreviewRevisionIDs.append(id)
        let overflow = recentPreviewRevisionIDs.count - Self.retainedRevisionPreviews
        guard overflow > 0 else { return }
        let evicted = Set(recentPreviewRevisionIDs.prefix(overflow))
        recentPreviewRevisionIDs.removeFirst(overflow)
        guard revisions.contains(where: { $0.preview != nil && evicted.contains($0.id) }) else { return }
        // One assignment publishes the eviction. Releasing the last copy of a
        // preview also releases its build folder.
        var updated = revisions
        for index in updated.indices where updated[index].preview != nil && evicted.contains(updated[index].id) {
            updated[index].preview = nil
        }
        revisions = updated
        prunePrintGeometries()
    }

    private func cacheReplayedPreview(_ generated: PreviewMesh, at index: Int) throws {
        let restored = try Self.restoredPartState(for: revisions[index], preview: generated, selected: selectedSolids)
        var preview = generated
        preview.parts = restored.parts
        preview.hasSavedParts = true
        updateSavedRevision(revisions[index].id, \.hiddenSolids, from: revisions[index].hiddenSolids, to: restored.hidden.sorted())
        revisions[index].parts = restored.parts
        revisions[index].partLayout = restored.layout
        revisions[index].hiddenSolids = restored.hidden.sorted()
        revisions[index].preview = preview
        // A replay still verifying keeps the saved receipt until it earns one.
        revisions[index].validatedHash = preview.validatedHash ?? revisions[index].validatedHash
        if revisions[index].runtime == nil { revisions[index].runtime = preview.runtime }
        mesh = preview; builtRevisionID = revisions[index].id
        hiddenSolids = restored.hidden; selectedSolids = restored.selected
        selectedPartNodeIDs = PartSelection.nodeIDs(for: selectedSolids, keeping: selectedPartNodeIDs, in: partTree)
    }

    /// Kernel versions can enumerate the same named solids in a different
    /// order. Retain user structure and names, replacing only solid ownership.
    static func restoredPartState(for revision: ProjectRevision, preview: PreviewMesh, selected: Set<Int>) throws
        -> (parts: [PartNode], layout: PartLayout?, hidden: Set<Int>, selected: Set<Int>) {
        let generated = Self.defaultParts(for: preview)
        let previous = revision.parts ?? revision.partLayout?.nodes ?? generated
        try ProjectStore.validatePartHierarchy(previous, solidCount: preview.solids)
        try ProjectStore.validatePartHierarchy(generated, solidCount: preview.solids)
        let oldOwners = Dictionary(uniqueKeysWithValues: previous.flatMap(\.flattened).filter { !$0.solidIndices.isEmpty }.map { ($0.id, $0.solidIndices) })
        let newOwners = Dictionary(uniqueKeysWithValues: generated.flatMap(\.flattened).filter { !$0.solidIndices.isEmpty }.map { ($0.id, $0.solidIndices) })
        let generic = oldOwners.allSatisfy { id, indices in indices.count == 1 && id == "solid/\(indices[0])" }
        var mapping: [Int: Int] = [:]
        if generic {
            // Early generic-only histories have no semantic identities; their
            // program order is the sole available ownership reference.
            mapping = Dictionary(uniqueKeysWithValues: (0..<preview.solids).map { ($0, $0) })
        } else {
            guard Set(oldOwners.keys) == Set(newOwners.keys) else {
                throw LADError.message("The saved program rebuilt different part identities. Use Rebuild Design to reconcile the changed geometry.")
            }
            for (identity, oldIndices) in oldOwners {
                guard let newIndices = newOwners[identity], oldIndices.count == newIndices.count else {
                    throw LADError.message("The saved program rebuilt a different number of solids for a part. Use Rebuild Design to reconcile the changed geometry.")
                }
                for (old, new) in zip(oldIndices, newIndices) { mapping[old] = new }
            }
        }
        func remapped(_ nodes: [PartNode]) -> [PartNode] {
            nodes.map { node in
                var updated = node
                updated.solidIndices = node.solidIndices.compactMap { mapping[$0] }
                if let children = node.children { updated.children = remapped(children) }
                return updated
            }
        }
        var layout = revision.partLayout
        if let original = layout { layout?.nodes = remapped(original.nodes) }
        if let layout { try ProjectStore.validatePartHierarchy(layout.nodes, solidCount: preview.solids) }
        return (remapped(previous), layout, Set((revision.hiddenSolids ?? []).compactMap { mapping[$0] }),
                Set(selected.compactMap { mapping[$0] }))
    }

    private static func defaultParts(for preview: PreviewMesh) -> [PartNode] {
        preview.parts ?? (0..<preview.solids).map {
            PartNode(id: "solid/\($0)", name: "Part \($0 + 1)", solidIndices: [$0])
        }
    }

    private func projectSnapshot() -> LADProject {
        // Editing borrows the composer, but its temporary text and control
        // choices must never overwrite the user's suspended unsent request.
        let draft = queuedRequestComposerDraft
        let draftPrompt = draft?.prompt ?? prompt
        let draftAttachments = draft?.attachments ?? pendingAttachments
        return LADProject(messages: messages, revisions: revisions, selectedRevisionID: selectedRevisionID,
                   projectID: projectID, codexSettings: draft?.codexSettings ?? codexSettings, projectName: projectName,
                   showGrid: showGrid,
                   printVersionView: printVersionView ? true : nil, printLayoutView: printLayoutView ? true : nil,
                   projectionMode: projectionMode, displayMode: displayMode,
                   recentPartColors: recentPartColors.isEmpty ? nil : recentPartColors,
                   projectMaterials: projectMaterials.isEmpty ? nil : projectMaterials,
                   library: library.isEmpty ? nil : library.items,
                   libraryExpandedFolderIDs: libraryExpandedFolderIDs.isEmpty ? nil
                       : library.items.compactMap { libraryExpandedFolderIDs.contains($0.id) ? $0.id : nil },
                   saveNewCopiesLibrary: saveNewCopiesLibrary ? true : nil,
                   taskAudits: taskAudits.isEmpty ? nil : taskAudits,
                   queuedRequests: queuedRequests.isEmpty ? nil : queuedRequests,
                   draftPrompt: draftPrompt.isEmpty ? nil : draftPrompt,
                   draftAttachments: draftAttachments.isEmpty ? nil : draftAttachments,
                   queuePaused: queuedRequests.isEmpty ? nil : queuePaused,
                   partsPaneFraction: partsPaneFraction, fileOrigin: projectFileOrigin,
                   thumbnailData: currentProjectThumbnailPresentation() == projectThumbnailImagePresentation ? projectThumbnailData : nil)
    }

    /// The design for a file the user chose. A filename other than the one the
    /// design would have anyway names the design in it.
    private func projectSnapshot(savedTo url: URL) -> LADProject {
        var project = projectSnapshot()
        let name = ProjectAutosaveStore.projectName(ofFileAt: url)
        // Accepting the header's name keeps a number LAD gave the file from naming the design.
        let isOwnNumber = name == projectDisplayName && projectURL.map { ProjectAutosaveStore.isNamed($0, after: filenameStem) } == true
        if name != filenameStem, !isOwnNumber, !isOwnFile(url) { project.projectName = name }
        return project
    }

    private func isOwnFile(_ url: URL) -> Bool {
        autosavedProjectURL.map(ProjectFileOrigin.canonicalURL) == ProjectFileOrigin.canonicalURL(url)
    }

    /// This descriptor is cheap to compare during an unrelated autosave. Its
    /// generation changes only for the selected recipe or effective colors.
    private func currentProjectThumbnailPresentation() -> ProjectThumbnailPresentation? {
        guard let revision = revisions.first(where: { $0.id == selectedRevisionID }) else { return nil }
        return ProjectThumbnailPresentation(revisionID: revision.id, generation: projectThumbnailRevisionGeneration,
            validationHash: revision.validatedHash, projection: projectionMode, display: displayMode, hiddenSolids: hiddenSolids)
    }

    private static func projectThumbnailNodes(_ revision: ProjectRevision) -> [PartNode] {
        revision.partLayout?.nodes ?? revision.parts ?? revision.preview?.parts ?? []
    }

    private func projectThumbnailRevisionsChanged(from previous: [ProjectRevision]) {
        // An unrendered history selection can still retain the previous
        // version's image. Editing that inactive version must invalidate it.
        if let imageID = projectThumbnailImagePresentation?.revisionID, imageID != selectedRevisionID,
           Self.projectThumbnailRevisionChanged(previous.first(where: { $0.id == imageID }),
                                                revisions.first(where: { $0.id == imageID })) {
            projectThumbnailInput = nil; projectThumbnailData = nil; projectThumbnailImagePresentation = nil
        }
        let old = previous.first(where: { $0.id == selectedRevisionID })
        let new = revisions.first(where: { $0.id == selectedRevisionID })
        guard Self.projectThumbnailRevisionChanged(old, new) else { return }
        projectThumbnailRevisionGeneration &+= 1
        if var image = projectThumbnailImagePresentation, image.revisionID != selectedRevisionID {
            // The inactive-image check above proved this other version's
            // presentation unchanged. A selected version's edits must not
            // invalidate that image when navigation returns to its owner.
            image.generation = projectThumbnailRevisionGeneration
            projectThumbnailImagePresentation = image
        }
        projectThumbnailInputKey = nil; projectThumbnailCachedInput = nil
        scheduleProjectThumbnail()
    }

    private static func projectThumbnailRevisionChanged(_ old: ProjectRevision?, _ new: ProjectRevision?) -> Bool {
        var changed = !sameProjectThumbnailRecipe(old?.model, new?.model) || old?.validatedHash != new?.validatedHash || old?.jointPositions != new?.jointPositions
        if !changed, let old, let new {
            let oldNodes = Self.projectThumbnailNodes(old), newNodes = Self.projectThumbnailNodes(new)
            if oldNodes != newNodes || old.partColors != new.partColors {
                changed = PartColorState.solidColors(in: oldNodes, overrides: old.partColors ?? [:]) !=
                          PartColorState.solidColors(in: newNodes, overrides: new.partColors ?? [:])
            }
        }
        return changed
    }

    private static func sameProjectThumbnailRecipe(_ first: ModelSpec?, _ second: ModelSpec?) -> Bool {
        guard let first, let second else { return first == nil && second == nil }
        let firstInputs = first.inputAssets ?? [], secondInputs = second.inputAssets ?? []
        return first.units == second.units && first.script == second.script && first.sourceSTEP == second.sourceSTEP &&
            firstInputs.count == secondInputs.count && zip(firstInputs, secondInputs).allSatisfy { pair in
                pair.0.id == pair.1.id && pair.0.format == pair.1.format && pair.0.data == pair.1.data
            }
    }

    private func currentProjectThumbnailInput() -> ProjectThumbnail.Input? {
        guard let mesh, let selectedRevisionID, builtRevisionID == selectedRevisionID,
              Self.sameProjectThumbnailRecipe(current, projectThumbnailMeshModel),
              let presentation = currentProjectThumbnailPresentation() else { return nil }
        let receipt = mesh.validatedHash ?? mesh.brepPath.flatMap { verifiedReplayReceipts[$0] }
        guard presentation.validationHash == receipt else { return nil }
        let key = ProjectThumbnailInputKey(presentation: presentation, geometryPath: mesh.stepPath, nativePath: mesh.brepPath)
        if key == projectThumbnailInputKey { return projectThumbnailCachedInput }
        let input = ProjectThumbnail.Input(revisionID: selectedRevisionID, geometryPath: mesh.stepPath,
            nativePath: mesh.brepPath, validationHash: receipt,
            projection: projectionMode, display: displayMode, hiddenSolids: hiddenSolids, solidColors: solidColors)
        projectThumbnailInputKey = key; projectThumbnailCachedInput = input
        projectThumbnailWork.inputResolutions += 1
        return input
    }

    private func cancelProjectThumbnail(clearImage: Bool = true) {
        projectThumbnailToken = UUID()
        projectThumbnailTask?.cancel(); projectThumbnailTask = nil
        if clearImage {
            projectThumbnailInput = nil; projectThumbnailData = nil; projectThumbnailImagePresentation = nil
            projectThumbnailInputKey = nil; projectThumbnailCachedInput = nil
        }
    }

    /// Coalesce presentation edits without delaying typing, geometry acceptance,
    /// or normal saves. Stale captures cannot attach to a replacement design.
    private func scheduleProjectThumbnail() {
        projectThumbnailTask?.cancel()
        let token = UUID(), session = projectSessionID
        projectThumbnailToken = token
        projectThumbnailTask = nil
        guard projectReady, let input = currentProjectThumbnailInput(),
              let presentation = currentProjectThumbnailPresentation() else { return }
        if presentation == projectThumbnailImagePresentation, projectThumbnailData != nil,
           projectThumbnailInput == input || (presentation.validationHash != nil && presentation.validationHash == input.validationHash) {
            if projectThumbnailInput != input { projectThumbnailWork.reusedImages += 1 }
            projectThumbnailInput = input
            return
        }
        projectThumbnailWork.scheduledRenders += 1
        projectThumbnailTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(350))
                guard let self, self.projectSessionID == session, self.projectThumbnailToken == token,
                      self.currentProjectThumbnailPresentation() == presentation,
                      self.currentProjectThumbnailInput() == input, let preview = self.posedPreview else { return }
                self.projectThumbnailWork.renders += 1
                let data = try await self.projectThumbnailRenderer(preview, input)
                guard !Task.isCancelled, self.projectSessionID == session, self.projectThumbnailToken == token,
                      self.currentProjectThumbnailPresentation() == presentation,
                      self.currentProjectThumbnailInput() == input else { return }
                self.projectThumbnailInput = input
                self.projectThumbnailData = data
                self.projectThumbnailImagePresentation = presentation
                self.projectThumbnailTask = nil
                self.autosaveDerived()
            } catch {
                // Finder can fall back to the registered LAD icon. Thumbnail
                // failure must never fail a required save or interrupt CAD work.
                guard let self, self.projectSessionID == session, self.projectThumbnailToken == token else { return }
                self.projectThumbnailTask = nil
            }
        }
    }
}

extension AppState {
    var agentStateToken: String { "\(projectSessionID.uuidString):\(agentStateGeneration)" }

    /// Tells this design from its open copies, which have the same projectID.
    func hasAgentStateToken(_ token: String) -> Bool { token.hasPrefix("\(projectSessionID.uuidString):") }

    var externalAgentFile: ExternalAgentProjectFile? {
        (autosavedProjectURL ?? projectURL).map {
            ExternalAgentProjectFile(projectID: projectID, path: ProjectFileOrigin.canonicalURL($0).path,
                                     number: autosaveStore.fileNumber(of: projectID, at: $0))
        }
    }

    private var versionContext: ProjectVersionContext {
        // A design without versions gets its name from the first one.
        ProjectVersionContext(revisions: revisions, selectedRevisionID: selectedRevisionID,
                              designName: revisions.isEmpty ? projectName : projectDisplayName)
    }

    func agentSnapshot() -> ProjectAgentSnapshot {
        ProjectAgentSnapshot(projectID: projectID, editingID: projectSessionID, stateToken: agentStateToken,
            current: current, preview: builtRevisionID == selectedRevisionID ? posedPreview : nil,
            versions: versionContext,
            partLayout: selectedPartLayout, partColors: revisions.first(where: { $0.id == selectedRevisionID })?.partColors ?? [:],
            materials: agentMaterialContext, hiddenSolids: hiddenSolids, solidColors: solidColors)
    }

    func beginExternalAgentAudit(id: UUID, client: ProjectExternalAgentIdentity, request: String,
                                 model: String? = nil, effort: String? = nil) throws {
        guard projectReady else {
            throw LADError.message("The design is unavailable for another agent task.")
        }
        let room = self.room()
        try room.requireTask()
        try room.requireFiles(for: "another agent task", leaving: ProjectRoom.resultFileBytes)
        try projectActivity.beginExternal(id: id, client: client, request: request, model: model, effort: effort)
        projectSavingEnabled = true
        autosave()
    }

    func finishExternalAgentAudit(id: UUID, status: String) {
        guard projectActivity.finishExternal(id: id, status: status) else { return }
        autosave()
    }

    func externalAgentReceipt(clientID: String, key: String) -> ProjectTaskAudit? {
        projectActivity.externalReceipt(clientID: clientID, key: key)
    }

    /// Work of LAD's own, such as preparing a preview, would refuse a commit.
    func finishOwnWork() async {
        var finished: UUID?
        while isWorking, !hasRequestInProgress, let operation, finished != operationID {
            finished = operationID
            await operation.value
        }
    }

    func commitExternalAgent(_ candidate: ProjectAgentCandidate, taskID: UUID, artifactID: String,
                             expectedStateToken: String, key: String, snapshot: ProjectAgentSnapshot) throws -> UUID {
        guard projectReady, projectID == snapshot.projectID,
              projectSessionID == snapshot.editingID, agentStateToken == expectedStateToken,
              expectedStateToken == snapshot.stateToken, !isWorking, !isResolvingSaveConflict else {
            throw ProjectAgentError.conflict("The design changed or is busy. Start a new task against its current state before committing.")
        }
        guard projectActivity.isRunningExternal(id: taskID) else { throw ProjectAgentError.unavailable }
        try ProjectStore.validateModel(candidate.model)
        // The printing views and export reuse the validated printing version, which
        // is kept only if a design version keeps the build it belongs to.
        let build = Self.printKey(candidate.preview)
        let printPreview = printVersions[build] == nil ? candidate.printPreview : nil
        if let printPreview { printVersions[build] = printPreview }
        defer { if printPreview != nil { prunePrintGeometries() } }
        let revisionID: UUID
        if artifactID == "current", let selectedRevisionID, current == candidate.model {
            try applyAgentPartColorChanges(candidate.colorChanges, to: selectedRevisionID,
                matching: current, startedWith: snapshot.partColors)
            try applyAgentPartMaterialChanges(candidate.materials.changes, to: selectedRevisionID,
                matching: current, startedWith: snapshot.materials.assignments)
            revisionID = selectedRevisionID
        } else {
            revisionID = try appendValidatedRevision(candidate.model, preview: candidate.preview,
                previousLayout: selectedPartLayout, previouslyHidden: hiddenPartIDs,
                previousColors: Self.completePartColors(in: partTree, stored: revisions.first(where: { $0.id == selectedRevisionID })?.partColors ?? [:]),
                colorChanges: candidate.colorChanges, startedColors: snapshot.partColors,
                materialChanges: candidate.materials.changes, previousMaterials: partMaterials,
                startedMaterials: snapshot.materials.assignments)
        }
        if let printPreview { storeViewportGeometry(printPreview, for: candidate.model, print: true) }
        addProjectMaterials(candidate.materials.definitions)
        projectActivity.recordExternalCommit(taskID: taskID, revisionID: revisionID, key: key, artifactID: artifactID)
        error = nil
        autosave()
        return revisionID
    }

    /// Await the existing writer without canceling any other design work.
    func flushExternalAgentCommit() async throws {
        defer { showStoredRevisionIfNeeded(); drainQueueIfPossible() }
        try await flushProject()
    }

    var agentPersistenceStatus: [String: Any] {
        var value: [String: Any] = ["status": hasUnsavedChanges ? "pending" : (projectURL == nil ? "memory" : "saved")]
        if let saveStatus, saveStatus.hasPrefix("Not saved:") { value["status"] = "failed"; value["error"] = saveStatus }
        return value
    }
}
