import SwiftUI
import AppKit
import UniformTypeIdentifiers

@main
enum LADMain {
    /// Nothing of LAD's is read or changed before it is known to be the only one.
    @MainActor static func main() {
        if LADInstance.shared.claim() { LADApp.main() } else { LADHandover.run(to: .shared) }
    }
}

struct LADApp: App {
    @NSApplicationDelegateAdaptor(LADAppDelegate.self) private var delegate

    init() {
        CADGeometryCache.viewport = CADGeometryCache()
        AgentSessionCache.shared = AgentSessionCache()
        AgentPermissionController.shared = AgentPermissionController(choices: AgentPermissionChoices(url: AgentPermissionChoices.defaultURL))
        ProjectActivityImageFolder.parent = ProjectActivityImageFolder.applicationSupport
        ProjectPackageAdditions.folder = ProjectPackageAdditions.caches
    }

    var body: some Scene {
        WindowGroup("LAD", id: "project", for: ProjectWindowRequest.self) { $request in
            ProjectWindowRoot(request: $request, coordinator: delegate.projectWindows, recentProjects: delegate.recentProjects)
        }
        .defaultSize(width: 1440, height: 900)
        .windowStyle(.hiddenTitleBar)
        // SwiftUI would hand a window only the first of several files. The
        // app delegate gets them all instead.
        .handlesExternalEvents(matching: [])
        .commands { ProjectCommands(coordinator: delegate.projectWindows, recentProjects: delegate.recentProjects,
                                    helpWindow: delegate.helpWindow) }
        Settings { LADSettingsView().preferredColorScheme(.dark).tint(Palette.accent) }
    }
}

private struct ProjectStateFocusedValueKey: FocusedValueKey {
    typealias Value = AppState
}

private struct ConversationSearchFocusedValueKey: FocusedValueKey {
    typealias Value = ConversationSearchController
}

extension FocusedValues {
    /// The design shown in the key window, for menu commands.
    var projectState: AppState? {
        get { self[ProjectStateFocusedValueKey.self] }
        set { self[ProjectStateFocusedValueKey.self] = newValue }
    }

    /// The key window's own conversation search, for the Find commands.
    var conversationSearch: ConversationSearchController? {
        get { self[ConversationSearchFocusedValueKey.self] }
        set { self[ConversationSearchFocusedValueKey.self] = newValue }
    }
}

@MainActor
private struct ProjectWindowRoot: View {
    @Binding var request: ProjectWindowRequest?
    let coordinator: ProjectWindowCoordinator
    let recentProjects: RecentProjects
    @StateObject private var session = ProjectWindowSession(state: AppState(defaults: .standard))
    @Environment(\.openWindow) private var openWindow
    @SceneStorage("projectWindowID") private var storedWindowID = UUID().uuidString
    @SceneStorage("projectFilePath") private var storedFilePath = ""
    @SceneStorage("projectDocumentID") private var storedDocumentID = ""
    @SceneStorage("projectWindowStarted") private var storedWindowStarted = false
    @State private var started = false
    @State private var fallbackWindowID = UUID()

    private var windowID: UUID { request?.id ?? UUID(uuidString: storedWindowID) ?? fallbackWindowID }
    private var state: AppState { session.state }

    var body: some View {
        WorkspaceView(state: state)
            .id(ObjectIdentifier(state))
            .frame(minWidth: 1080, minHeight: 700)
            .navigationTitle(state.projectDisplayName)
            .preferredColorScheme(.dark)
            .tint(Palette.accent)
            .focusedSceneValue(\.projectState, state)
            .background(ProjectWindowBridge(id: windowID, state: state, coordinator: coordinator))
            .overlay(ProjectFileDropTarget { url in coordinator.replaceProject(at: url, in: windowID) })
            .task { coordinator.whenLaunched { start() } }
            .onChange(of: state.projectURL) { _, _ in
                persistWindowProject()
            }
            .onChange(of: ObjectIdentifier(state)) { _, _ in
                configureOpenHandler()
                persistWindowProject()
            }
            .onChange(of: session.sourceURL) { _, _ in
                persistWindowProject()
            }
    }

    private func start() {
        guard !started else { return }
        started = true
        let restoredWindow = storedWindowStarted
        storedWindowStarted = true
        let initial = ProjectWindowRequest.initialSource(request: request, storedPath: storedFilePath,
                                                         storedProjectID: storedDocumentID)
        let source = initial.url
        if coordinator.discardUnusedInitialWindow(session, id: windowID,
            isImplicitWindow: request == nil && storedFilePath.isEmpty) { return }
        let restoreRecent = coordinator.claimInitialRestore(
            forDefaultWindow: source == nil && request == nil && !restoredWindow)
        let shouldStart = coordinator.register(session, id: windowID,
            sourceURL: source ?? (restoreRecent ? AppState.recentProjectURL(defaults: .standard) : nil),
            isImplicitWindow: request == nil && storedFilePath.isEmpty)
        configureOpenHandler()
        if shouldStart {
            state.start(restoringRecent: restoreRecent, opening: source, restoringProjectID: initial.projectID)
        }
    }

    private func configureOpenHandler() {
        let opening = openWindow
        let router = coordinator
        router.onReopenProjectWindow = { opening(id: "project", value: $0) }
        state.onOpenProject = { [weak router] url in
            router?.openProject(at: url) { opening(id: "project", value: $0) }
        }
        let recent = recentProjects
        state.onRecentProjectChanged = { [weak recent] url, previous in
            recent?.record(url, replacing: previous)
        }
        state.noteProjectOpened(fallbackURL: session.sourceURL)
    }

    private func persistWindowProject() {
        if let url = state.projectURL {
            storedFilePath = url.path
            storedDocumentID = state.projectDocumentID.uuidString
        } else {
            let path = session.sourceURL?.path ?? ""
            if storedFilePath != path { storedDocumentID = "" }
            storedFilePath = path
        }
        // SwiftUI restores this value as well as SceneStorage. Keep it in
        // sync after an inline rename or a file dropped into this window.
        let source = state.projectURL ?? session.sourceURL
        if var current = request, current.fileURL != source {
            current.fileURL = source
            request = current
        }
    }
}

@MainActor
private struct ProjectCommands: Commands {
    let coordinator: ProjectWindowCoordinator
    @ObservedObject var recentProjects: RecentProjects
    let helpWindow: LADHelpWindowController
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.projectState) private var state: AppState?
    @FocusedValue(\.conversationSearch) private var search: ConversationSearchController?
    @FocusedObject private var sectionControl: ViewportSectionControl?

    var body: some Commands {
        // Finder can launch LAD with designs before there is any window.
        let _ = coordinator.onReopenProjectWindow = { openWindow(id: "project", value: $0) }
        CommandGroup(replacing: .newItem) {
            Button("New Design") { openWindow(id: "project", value: ProjectWindowRequest()) }
                .keyboardShortcut("n")
            Button("Open Design…", action: openProject).keyboardShortcut("o")
            Menu("Open Recent") {
                ForEach(recentProjects.urls, id: \.self) { url in
                    Button(recentProjectTitle(url)) {
                        coordinator.openProject(at: url) { openWindow(id: "project", value: $0) }
                    }.help(url.path)
                }
                Divider()
                Button("Clear Menu") { recentProjects.clear() }
            }.disabled(recentProjects.urls.isEmpty)
            Divider()
            Button("Close Window") { NSApp.keyWindow?.performClose(nil) }
                .keyboardShortcut("w")
        }
        CommandGroup(replacing: .saveItem) {
            Button("Save New…") { state?.saveNewProject() }.keyboardShortcut("s")
                .disabled(state?.canSaveNew != true)
            Button("Save Design As…") { state?.saveProject(as: true) }
                .keyboardShortcut("s", modifiers: [.command, .shift]).disabled(state?.canSaveProject != true)
            Divider()
            Button("Export STEP…") { state?.exportSTEP() }
                .keyboardShortcut("e", modifiers: [.command, .shift]).disabled(state?.canExport != true)
        }
        CommandGroup(after: .textEditing) {
            Menu("Find") {
                Button("Find…") { search?.show() }.keyboardShortcut("f")
                    .disabled(search == nil)
                Button("Find Next") { search?.step(forward: true) }.keyboardShortcut("g")
                    .disabled(search?.canStep != true)
                Button("Find Previous") { search?.step(forward: false) }.keyboardShortcut("g", modifiers: [.command, .shift])
                    .disabled(search?.canStep != true)
            }
        }
        CommandGroup(replacing: .help) {
            Button("LAD Help") { helpWindow.showWindow(nil) }
                .keyboardShortcut("?", modifiers: .command)
        }
        CommandMenu("Design") {
            Button("Fit to View") { state?.viewportCommand = ViewportCommand(.fit) }
                .disabled(state == nil)
            Button("Isometric") { state?.viewportCommand = ViewportCommand(.isometric) }
                .keyboardShortcut("0").disabled(state == nil)
            Button("Front") { state?.viewportCommand = ViewportCommand(.front) }
                .keyboardShortcut("1").disabled(state == nil)
            Button("Top") { state?.viewportCommand = ViewportCommand(.top) }
                .keyboardShortcut("2").disabled(state == nil)
            Button("Right") { state?.viewportCommand = ViewportCommand(.right) }
                .keyboardShortcut("3").disabled(state == nil)
            Divider()
            Toggle("Show Grid", isOn: Binding(get: { state?.showGrid ?? true }, set: { state?.showGrid = $0 }))
                .disabled(state?.acceptsInput != true)
            Toggle("Section View", isOn: Binding(get: { sectionControl?.isEnabled ?? false },
                                                  set: { sectionControl?.isEnabled = $0 }))
                .disabled(sectionControl == nil || state?.displayedMesh == nil || state?.printLayoutView == true
                          || state?.demonstrationScriptedAspects.contains(.section) == true)
            Toggle("3D Printing Version", isOn: Binding(get: { state?.printVersionView ?? false },
                                                        set: { state?.printVersionView = $0 }))
                .disabled(state?.acceptsInput != true)
            Toggle("3D Printing Layout", isOn: Binding(get: { state?.printLayoutView ?? false },
                                                       set: { state?.printLayoutView = $0 }))
                .disabled(state?.acceptsInput != true)
            Button("Rebuild Design") { state?.rebuild() }.disabled(state?.isWorking != false)
        }
    }

    private func recentProjectTitle(_ url: URL) -> String {
        let name = url.lastPathComponent
        guard recentProjects.urls.filter({ $0.lastPathComponent == name }).count > 1 else { return name }
        return "\(name) — \(url.deletingLastPathComponent().lastPathComponent)"
    }

    private func openProject() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [ProjectPackage.contentType]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        coordinator.openProject(at: url) { openWindow(id: "project", value: $0) }
    }
}

@MainActor
final class LADAppDelegate: NSObject, NSApplicationDelegate {
    let projectWindows = ProjectWindowCoordinator(defaults: .standard)
    let recentProjects = RecentProjects(initialURL: AppState.recentProjectURL(defaults: .standard))
    let helpWindow = LADHelpWindowController()
    private var isTerminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSWindow.allowsAutomaticWindowTabbing = false
        ExternalAgentServer.shared.configure(coordinator: projectWindows)
        projectWindows.finishLaunching()
        receiveProjects()
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async { AgentVendorChoicePrompt.presentIfNeeded() }
    }
    func application(_ application: NSApplication, open urls: [URL]) { projectWindows.openExternalProjects(at: urls) }
    /// Another LAD was started, which passes on its designs. Without any, this
    /// one does what a click on its Dock icon does.
    private func receiveProjects() {
        LADInstance.shared.receiveProjects { [projectWindows] projects in
            guard projects.isEmpty else { return projectWindows.openExternalProjects(at: projects) }
            _ = try? NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEReopenApplication),
                                            targetDescriptor: .currentProcess(), returnID: AEReturnID(kAutoGenerateReturnID),
                                            transactionID: AETransactionID(kAnyTransactionID)).sendEvent(options: .noReply, timeout: 0)
        }
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        projectWindows.checkForNewerFiles()
        projectWindows.retryFailedSaves()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        LADInstance.shared.stopReceivingProjects()
        Task { @MainActor in
            let shouldQuit = ProjectRequestStopConfirmation.confirmQuit(projectWindows.projectsWithRequestsInProgress)
                ? await projectWindows.prepareToQuit() : false
            if shouldQuit { ExternalAgentServer.shared.stop() }
            else { isTerminating = false; receiveProjects() }
            sender.reply(toApplicationShouldTerminate: shouldQuit)
        }
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) { ExternalAgentServer.shared.stop() }
}

enum Palette {
    static let background = Color(red: 0.071, green: 0.086, blue: 0.106)
    static let panel = Color(red: 0.106, green: 0.118, blue: 0.137)
    static let raised = Color(red: 0.145, green: 0.161, blue: 0.184)
    static let line = Color.white.opacity(0.08)
    static let muted = Color(red: 0.55, green: 0.59, blue: 0.65)
    static let accent = Color(red: 0.96, green: 0.70, blue: 0.36)
}
