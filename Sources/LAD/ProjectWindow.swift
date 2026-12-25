import AppKit
import Combine
import SwiftUI

struct ProjectWindowRequest: Hashable, Codable {
    var id: UUID
    var fileURL: URL?

    init(id: UUID = UUID(), fileURL: URL? = nil) {
        self.id = id
        self.fileURL = fileURL
    }

    static func initialSource(request: Self?, storedPath: String, storedProjectID: String) -> (url: URL?, projectID: UUID?) {
        let stored = storedPath.isEmpty ? nil : URL(fileURLWithPath: storedPath)
        let source = request?.fileURL ?? stored
        let sameFile = source.map(ProjectFileOrigin.canonicalURL)?.path == stored.map(ProjectFileOrigin.canonicalURL)?.path
        return (source, sameFile ? UUID(uuidString: storedProjectID) : nil)
    }
}

/// A window can change documents while SwiftUI keeps the same window identity.
/// Several windows may display one document, sharing its worker and autosave writer.
/// Views observe the document's own properties; the session publishes only
/// replacement of the document or its source.
@MainActor
final class ProjectWindowSession: ObservableObject {
    @Published var state: AppState
    @Published var sourceURL: URL?

    init(state: AppState? = nil) {
        self.state = state ?? AppState()
    }

    fileprivate var canReceiveInitialProject: Bool {
        state.projectURL == nil && state.revisions.isEmpty && state.messages.isEmpty &&
            !state.hasUnsavedChanges && !state.canSaveProject && !holdsUnsavableEntries
    }

    /// Whether the user entered something that no save keeps: in a new design
    /// before its first request, or in a queued request being edited. As such
    /// a design makes no file for settings alone, they don't count.
    fileprivate var holdsUnsavableEntries: Bool {
        state.editingQueuedRequestID != nil || !state.canSaveProject &&
            (state.projectName != nil || !state.prompt.isEmpty || !state.pendingAttachments.isEmpty ||
                state.isReadingPromptAttachments || !state.queuedRequests.isEmpty || !state.library.holdsOnlyDefaultFolders)
    }
}

/// Owns documents until their last window closes and its final save completes.
/// Native windows remain weak references; document state may have several views.
@MainActor
final class ProjectWindowCoordinator: ObservableObject {
    private struct Entry {
        var session: ProjectWindowSession
        var sourceURL: URL?
        var inheritedAliases: Set<URL> = []
        @MainActor var state: AppState { session.state }
    }

    private final class WindowReference {
        weak var window: NSWindow?
        init(_ window: NSWindow) { self.window = window }
    }

    private struct ClosingSession {
        var state: AppState
        var task: Task<Void, Never>
    }

    private struct PendingRequest {
        var windowID: UUID
        var token: UUID
    }

    private struct Replacement {
        var token: UUID
        var state: AppState
        var task: Task<Void, Never>
    }

    private enum ReplacementTarget {
        case open(AppState, URL)
        case package(LADProject, URL)
    }

    private var entries: [UUID: Entry] = [:]
    private var windows: [UUID: WindowReference] = [:]
    private var pendingURLs: [URL: PendingRequest] = [:]
    private var hasLaunched = false
    private var startsAfterLaunch: [@MainActor () -> Void] = []
    /// Designs from Finder that arrived before LAD had launched.
    private var waitingExternalURLs: [URL] = []
    private var receivedExternalProject = false
    private var unusedInitialWindows: Set<UUID> = []
    private var implicitInitialWindows: Set<UUID> = []
    private var retiringInitialWindows = false
    private var replacements: [UUID: Replacement] = [:]
    // Canceled reads/saves may still be finishing after their window closes.
    private var replacementTasks: [UUID: Replacement] = [:]
    private var focusOrder: [UUID] = []
    private var activeID: UUID?
    private var initialRestoreClaimed = false
    private let defaults: UserDefaults
    /// Whether design windows were open when LAD last stopped running.
    private let windowsWereOpen: Bool
    private var recordedOpenWindows: Bool
    private var closeTasks: [UUID: ClosingSession] = [:]
    private var closingURLs: [URL: UUID] = [:]
    private var reopeningStates: [UUID: AppState] = [:]
    private let closeSession: @MainActor (AppState) async -> Void
    private let saveUnsavedProject: @MainActor (AppState) async -> Bool
    private let readProject: @Sendable (URL) async throws -> LADProject
    private let loadProject: @MainActor (LADProject, URL) -> AppState
    private let loadExistingProject: @MainActor (AppState, LADProject, URL) -> Void
    private let flushProject: @MainActor (AppState) async throws -> Void
    fileprivate let confirmClose: @MainActor (AppState, NSWindow) async -> Bool
    private let confirmOpen: @MainActor (URL, AppState, NSWindow?) async -> Bool
    /// Windows asking whether to stop a request to open a dropped design.
    private var confirmingOpens: Set<UUID> = []
    private var quitTask: Task<Bool, Never>?
    private var isQuitting = false
    private var mountSubscription: AnyCancellable?
    var onReopenProjectWindow: (@MainActor (ProjectWindowRequest) -> Void)?

    /// External tools address shared documents, independently of key-window routing.
    var agentProjects: [AppState] {
        guard !isQuitting else { return [] }
        var seen = Set<ObjectIdentifier>()
        return (uniqueStates() + Array(reopeningStates.values)).filter {
            $0.canRenameProject && seen.insert(ObjectIdentifier($0)).inserted
        }
    }

    /// The one used last first.
    func windows(showing state: AppState) -> [NSWindow] {
        focusOrder.reversed().compactMap { id in entries[id]?.state === state ? windows[id]?.window : nil }
    }

    func createAgentProject() throws -> AppState {
        guard !isQuitting, let opening = onReopenProjectWindow else {
            throw LADError.message("Open a LAD design window before creating another design.")
        }
        let state = AppState()
        state.newProject()
        let request = ProjectWindowRequest()
        reopeningStates[request.id] = state
        opening(request)
        return state
    }

    func openAgentProject(at url: URL) throws {
        guard !isQuitting, let opening = onReopenProjectWindow else {
            throw LADError.message("Open a LAD design window before opening another design.")
        }
        openProject(at: url, createWindow: opening)
    }

    static let openWindowsDefaultsKey = "projectWindowsOpen"

    init(defaults: UserDefaults = .standard,
         closeSession: @escaping @MainActor (AppState) async -> Void = { await $0.prepareToQuit() },
         saveUnsavedProject: @escaping @MainActor (AppState) async -> Bool = { await ProjectQuitSave.save($0) },
         readProject: @escaping @Sendable (URL) async throws -> LADProject = { url in
             try await Task.detached { try ProjectAutosaveStore.readProject(from: url) }.value
         },
         loadProject: @escaping @MainActor (LADProject, URL) -> AppState = { project, url in
             let state = AppState()
             state.loadProject(project, from: url)
             return state
         },
         loadExistingProject: @escaping @MainActor (AppState, LADProject, URL) -> Void = { state, project, url in
             state.loadProject(project, from: url)
         },
         flushProject: @escaping @MainActor (AppState) async throws -> Void = { try await $0.flushForReplacement() },
         confirmClose: @escaping @MainActor (AppState, NSWindow) async -> Bool = ProjectRequestStopConfirmation.confirmClose,
         confirmOpen: @escaping @MainActor (URL, AppState, NSWindow?) async -> Bool = { url, project, window in
             guard let window else { return false }
             return await ProjectRequestStopConfirmation.confirmOpen(url, stopping: project, in: window)
         }) {
        self.closeSession = closeSession
        self.saveUnsavedProject = saveUnsavedProject
        self.readProject = readProject
        self.loadProject = loadProject
        self.loadExistingProject = loadExistingProject
        self.flushProject = flushProject
        self.confirmClose = confirmClose
        self.confirmOpen = confirmOpen
        self.defaults = defaults
        windowsWereOpen = defaults.bool(forKey: Self.openWindowsDefaultsKey)
        recordedOpenWindows = windowsWereOpen
        mountSubscription = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.retryFailedSaves(automatically: true) } }
    }

    /// The first design window at launch decides whether the last design
    /// returns. Only the default window SwiftUI creates when it restored none
    /// does so, and only if designs were open when LAD last quit. Restored
    /// windows keep what they showed, and later windows start new designs.
    func claimInitialRestore(forDefaultWindow isDefaultWindow: Bool) -> Bool {
        guard !initialRestoreClaimed else { return false }
        initialRestoreClaimed = true
        return isDefaultWindow && windowsWereOpen
    }

    /// Quitting leaves its windows open, so this records whether LAD quit with
    /// designs open, including after an abnormal exit.
    private func recordOpenWindows() {
        let open = !entries.isEmpty
        guard open != recordedOpenWindows else { return }
        recordedOpenWindows = open
        defaults.set(open, forKey: Self.openWindowsDefaultsKey)
    }

    /// Starts a window's design, once LAD has launched: only then does a
    /// restored window know what it showed.
    func whenLaunched(_ start: @escaping @MainActor () -> Void) {
        if hasLaunched { start() } else { startsAfterLaunch.append(start) }
    }

    func finishLaunching() {
        hasLaunched = true
        let starts = startsAfterLaunch
        startsAfterLaunch = []
        for start in starts { start() }
        openWaitingProjects()
    }

    /// Claim a document before starting its initial read. Restored windows can
    /// register the same file before either read has completed.
    /// Returns whether this window owns the document's initial start.
    @discardableResult
    func register(_ session: ProjectWindowSession, id: UUID, sourceURL: URL?, isImplicitWindow: Bool = false) -> Bool {
        if isImplicitWindow { implicitInitialWindows.insert(id) }
        else { implicitInitialWindows.remove(id) }
        var aliases = Set<URL>()
        var shouldStart = !hasWindow(for: session.state)
        let source = sourceURL.map(Self.canonicalURL)
        if let retained = reopeningStates.removeValue(forKey: id) {
            session.state = retained
            aliases = adoptClosedState(retained)
            shouldStart = false
        } else if let source,
                  let existingID = entryID(matching: source, excluding: id, includingUnstarted: true),
                  let existing = entries[existingID] {
            session.state = existing.state
            aliases = existing.inheritedAliases
            shouldStart = false
        }
        session.sourceURL = source
        entries[id] = Entry(session: session, sourceURL: source, inheritedAliases: aliases)
        pendingURLs = pendingURLs.filter { $0.value.windowID != id }
        if !focusOrder.contains(id) { focusOrder.append(id) }
        if windows[id]?.window?.isKeyWindow == true || activeID == nil || activeID == id {
            markActive(id)
        } else {
            updateActiveStates()
        }
        recordOpenWindows()
        retireUnusedInitialWindows()
        return shouldStart
    }

    @discardableResult
    func register(_ state: AppState, id: UUID, sourceURL: URL?) -> Bool {
        register(ProjectWindowSession(state: state), id: id, sourceURL: sourceURL)
    }

    /// Returns the window that shows, or will show, the design.
    @discardableResult
    func openProject(at url: URL, createWindow: @escaping (ProjectWindowRequest) -> Void) -> UUID? {
        guard !isQuitting else { return nil }
        let canonical = Self.canonicalURL(url)
        // During a drop, the receiving window owns the pending destination.
        if let pending = pendingURLs[canonical] {
            focus(pending.windowID)
            return pending.windowID
        }
        if let existing = entryID(matching: canonical) {
            entries[existing]?.state.noteProjectOpened(fallbackURL: entries[existing]?.sourceURL)
            focus(existing)
            return existing
        }
        let request = ProjectWindowRequest(fileURL: canonical)
        reserve(canonical, for: request.id, token: request.id)
        if let token = closingURLs[canonical], let closing = closeTasks[token] {
            for (alias, owner) in closingURLs where owner == token { reserve(alias, for: request.id, token: request.id) }
            Task { [self] in
                await closing.task.value
                guard !isQuitting, pendingURLs.values.contains(where: { $0.token == request.id }) else {
                    clearReservations(token: request.id)
                    return
                }
                // An inline rename may finish as the old window closes. Open
                // that saved document, retaining its identity and final bytes.
                let destination = Self.canonicalURL(closing.state.projectURL ?? canonical)
                if let existing = entryID(matching: destination) {
                    clearReservations(token: request.id)
                    entries[existing]?.state.noteProjectOpened(fallbackURL: entries[existing]?.sourceURL)
                    focus(existing)
                    return
                }
                if let other = pendingURLs[destination], other.windowID != request.id {
                    clearReservations(token: request.id)
                    focus(other.windowID)
                    return
                }
                reserve(destination, for: request.id, token: request.id)
                if closing.state.hasUnsavedChanges {
                    closing.state.askAgainAboutSaveConflict()
                    reopeningStates[request.id] = closing.state
                }
                createWindow(ProjectWindowRequest(id: request.id, fileURL: destination))
            }
            return request.id
        }
        createWindow(request)
        return request.id
    }

    /// Why a design can't replace the file at `url`: a window shows another
    /// design from it or is about to, or a closed one still has to save there.
    private func refusal(toSave state: AppState, over url: URL) -> ProjectFileInUse? {
        let canonical = Self.canonicalURL(url), name = url.deletingPathExtension().lastPathComponent
        guard state.projectURL.map(Self.canonicalURL) != canonical else { return nil }
        if entries.values.contains(where: { $0.state !== state && matches(canonical, entry: $0, includingUnstarted: true) }) ||
            pendingURLs[canonical] != nil {
            return ProjectFileInUse(name: name)
        }
        guard let token = closingURLs[canonical], let closing = closeTasks[token], closing.state !== state,
              Self.canonicalURL(closing.state.projectURL ?? canonical) == canonical else { return nil }
        return ProjectFileInUse(name: name, isClosing: true)
    }

    /// Opens designs from Finder, or dropped on the Dock icon, each once.
    func openExternalProjects(at urls: [URL]) {
        guard !isQuitting, !urls.isEmpty else { return }
        receivedExternalProject = true
        initialRestoreClaimed = true
        waitingExternalURLs += urls
        openWaitingProjects()
    }

    private func openWaitingProjects() {
        guard hasLaunched, let createWindow = onReopenProjectWindow else { return }
        let urls = waitingExternalURLs
        waitingExternalURLs = []
        for url in urls {
            if let id = initialWindow(for: Self.canonicalURL(url)), let entry = entries[id] {
                implicitInitialWindows.remove(id)
                // Restoring the last design would end by hiding why this one can't be opened.
                entry.state.stopOpening()
                replaceProject(at: url, in: id)
                focus(id)
            } else {
                openProject(at: url, createWindow: createWindow)
            }
            discardRegisteredInitialWindows()
        }
    }

    /// The untouched window LAD started with, for a design that no window
    /// shows yet. Explicit New Design windows, restored files and drafts
    /// remain separate.
    private func initialWindow(for url: URL) -> UUID? {
        guard pendingURLs[url] == nil, entryID(matching: url) == nil else { return nil }
        return focusOrder.reversed().first { id in
            implicitInitialWindows.contains(id) && !unusedInitialWindows.contains(id) && replacements[id] == nil &&
                entries[id]?.session.canReceiveInitialProject == true
        }
    }

    private func discardRegisteredInitialWindows() {
        for id in Array(implicitInitialWindows) {
            guard let session = entries[id]?.session, replacements[id] == nil else { continue }
            _ = discardUnusedInitialWindow(session, id: id, isImplicitWindow: true)
        }
    }

    /// SwiftUI can finish creating its ordinary launch window after opening
    /// the external file's scene. Retire only this untouched implicit window;
    /// explicit New Design and restored document windows remain independent.
    /// The window a Dock click creates when no other is on screen stays.
    func discardUnusedInitialWindow(_ session: ProjectWindowSession, id: UUID, isImplicitWindow: Bool) -> Bool {
        guard isImplicitWindow, receivedExternalProject, session.canReceiveInitialProject,
              hasOtherWindow(besides: id) else { return false }
        unusedInitialWindows.insert(id)
        windows[id]?.window?.orderOut(nil)
        retireUnusedInitialWindows()
        return true
    }

    /// How many saves in a row a design leaving its window gets while it
    /// keeps changing.
    private static let savesBeforeStaying = 10

    /// Open a dropped design in its receiving window, asking first if that
    /// stops a request in progress. Keep the old document intact until the
    /// incoming package validates and the outgoing save succeeds. One that
    /// holds an unsavable draft or is being worked on stays, and the dropped
    /// design opens in another window.
    func replaceProject(at url: URL, in id: UUID) {
        guard let project = projectStoppedByOpening(url, in: id) else {
            startReplacing(with: url, in: id)
            return
        }
        guard confirmingOpens.insert(id).inserted else { return }
        Task { [self] in
            let confirmed = await confirmOpen(url, project, windows[id]?.window)
            confirmingOpens.remove(id)
            if confirmed { startReplacing(with: url, in: id, stoppingRequest: true) }
        }
    }

    private func startReplacing(with url: URL, in id: UUID, stoppingRequest: Bool = false) {
        guard !isQuitting, let entry = entries[id] else { return }
        let canonical = Self.canonicalURL(url)
        let previous = cancelReplacement(in: id)
        if matches(canonical, entry: entry) {
            entry.state.noteProjectOpened(fallbackURL: entry.sourceURL)
            // Dropping the currently displayed file also cancels a pending
            // switch, but its in-flight save still belongs to this window.
            if let previous {
                let token = UUID()
                let task = Task { [self] in
                    await previous.task.value
                    finishReplacement(token, in: id)
                }
                let replacement = Replacement(token: token, state: entry.state, task: task)
                replacements[id] = replacement
                replacementTasks[token] = replacement
            }
            focus(id)
            return
        }
        let token = UUID(), name = url.deletingPathExtension().lastPathComponent
        reserve(canonical, for: id, token: token)
        let session = entry.session, outgoing = session.state
        let task = Task { [self] in
            // A superseded flush may ignore cancellation while coordinating a
            // disk write. Finish it before another transition can save this state.
            await previous?.task.value
            defer {
                finishReplacement(token, in: id)
                // Saving it to be replaced ended its work, and may have
                // brought in a newer file.
                if hasWindow(for: outgoing) { outgoing.continueShowing() }
            }
            guard replacementIsCurrent(token, in: id, session: session) else { return }
            var target: ReplacementTarget
            do { target = try await replacementTarget(at: canonical, in: id, token: token) }
            catch {
                guard replacementIsCurrent(token, in: id, session: session) else { return }
                outgoing.error = "Unable to open “\(name)”. \(error.localizedDescription)"
                return
            }
            guard replacementIsCurrent(token, in: id, session: session) else { return }

            // Either design can change during a wait. The switch follows in
            // the turn that finds nothing left to wait for.
            var saves = 0, finishedClosings: Set<UUID> = []
            while true {
                if let (closingToken, closing) = closing(of: target), finishedClosings.insert(closingToken).inserted {
                    // Its other window closed meanwhile. Await that save
                    // before sharing the document again.
                    await closing.task.value
                    if case .package(let project, let url) = target {
                        let destination = Self.canonicalURL(closing.state.projectURL ?? url)
                        target = hasLoadedProject(closing.state) ? .open(closing.state, destination) : .package(project, destination)
                    }
                } else {
                    // Its other windows go on with the design.
                    if hasOtherWindow(for: outgoing, excluding: id) { break }
                    let stays = session.holdsUnsavableEntries || outgoing.hasRequestInProgress && !(stoppingRequest && saves == 0)
                    if saves > 0, !stays, !outgoing.needsFlush { break }
                    if stays || saves == Self.savesBeforeStaying {
                        clearReservations(token: token)
                        if let onReopenProjectWindow { openProject(at: source(of: target), createWindow: onReopenProjectWindow) }
                        return
                    }
                    do { try await flushProject(outgoing) }
                    catch {
                        guard replacementIsCurrent(token, in: id, session: session) else { return }
                        outgoing.error = "“\(name)” was not opened because “\(outgoing.projectDisplayName)” in this window could not be saved. \(error.localizedDescription)"
                        return
                    }
                    saves += 1
                }
                guard replacementIsCurrent(token, in: id, session: session) else { return }
            }

            let incoming: AppState, source = source(of: target)
            switch target {
            case .open(let state, _):
                incoming = state
            case .package(let project, _):
                // Two simultaneous drops must converge on a single writer.
                if let existing = entryID(matching: source), let state = entries[existing]?.state {
                    // Another window may still be reading this package. Use
                    // our validated snapshot to finish that same document,
                    // canceling its stale read instead of sharing empty state.
                    if !hasLoadedProject(state) { loadExistingProject(state, project, source) }
                    incoming = state
                } else {
                    incoming = loadProject(project, source)
                }
            }
            var aliases = Set<URL>()
            for other in entries.values where other.state === incoming {
                aliases.formUnion(other.inheritedAliases)
            }
            aliases.formUnion(adoptClosedState(incoming))
            entries[id] = Entry(session: session, sourceURL: source, inheritedAliases: aliases)
            session.sourceURL = source
            session.state = incoming
            moveViewport(of: outgoing)
            if let window = windows[id]?.window { outgoing.permissions.leave(window) }
            if !hasWindow(for: outgoing) {
                outgoing.onProjectAgentInvalidated?()
                outgoing.setActiveProject(false)
            }
            focus(id)
        }
        let replacement = Replacement(token: token, state: outgoing, task: task)
        replacements[id] = replacement
        replacementTasks[token] = replacement
        Task { [self] in
            // A design in iCloud may have to be downloaded first.
            try? await Task.sleep(for: .seconds(1))
            if replacements[id]?.token == token { outgoing.incomingProjectName = name }
        }
    }

    func markActive(_ id: UUID) {
        guard !isQuitting else { return }
        if unusedInitialWindows.contains(id) {
            windows[id]?.window?.orderOut(nil)
            retireUnusedInitialWindows()
            return
        }
        activeID = id
        focusOrder.removeAll { $0 == id }
        focusOrder.append(id)
        updateActiveStates()
        retireUnusedInitialWindows()
    }

    func windowClosed(_ id: UUID) {
        implicitInitialWindows.remove(id)
        unusedInitialWindows.remove(id)
        reopeningStates.removeValue(forKey: id)
        cancelReplacement(in: id)
        windows.removeValue(forKey: id)
        pendingURLs = pendingURLs.filter { $0.value.windowID != id }
        focusOrder.removeAll { $0 == id }
        let entry = entries.removeValue(forKey: id)
        if activeID == id {
            activeID = focusOrder.last(where: { entries[$0] != nil })
        }
        if !isQuitting {
            updateActiveStates()
            recordOpenWindows()
        }
        if let entry { moveViewport(of: entry.state) }
        guard let entry, !hasWindow(for: entry.state) else { return }
        if !isQuitting { entry.state.setActiveProject(false) }
        guard !isQuitting else { return }
        entry.state.onProjectAgentInvalidated?()
        entry.state.cancelForClosing(preservingAssemblyMotion: true)
        let token = UUID()
        var aliases = Set<URL>()
        if let url = entry.state.projectURL { aliases.insert(Self.canonicalURL(url)) }
        else {
            aliases = entry.inheritedAliases
            if let source = entry.sourceURL, !entry.state.canRenameProject { aliases.insert(source) }
        }
        for alias in aliases { closingURLs[alias] = token }
        let replacing = replacementTasks.values.filter { $0.state === entry.state }.map(\.task)
        let task = Task { [self, state = entry.state] in
            for replacement in replacing { await replacement.value }
            await closeSession(state)
            // A closed window must not discard a failed autosave. Keep its
            // state and aliases until quit, or until another window reuses it.
            if !state.hasUnsavedChanges {
                closeTasks.removeValue(forKey: token)
                closingURLs = closingURLs.filter { $0.value != token }
            }
        }
        closeTasks[token] = ClosingSession(state: entry.state, task: task)
    }

    /// Open designs whose requests quitting would stop.
    var projectsWithRequestsInProgress: [AppState] { uniqueStates().filter(\.hasRequestInProgress) }

    /// The design whose request closing this window would stop. Its other
    /// windows keep the request running.
    func projectStoppedByClosing(_ id: UUID) -> AppState? {
        guard !isQuitting, let state = entries[id]?.state, state.hasRequestInProgress,
              !hasOtherWindow(for: state, excluding: id) else { return nil }
        return state
    }

    /// The design whose request opening another design in this window would
    /// stop. Its other windows keep the request running.
    private func projectStoppedByOpening(_ url: URL, in id: UUID) -> AppState? {
        guard let state = projectStoppedByClosing(id), let entry = entries[id],
              !matches(Self.canonicalURL(url), entry: entry) else { return nil }
        return state
    }

    @discardableResult
    func prepareToQuit() async -> Bool {
        if let quitTask { return await quitTask.value }
        isQuitting = true
        let replacing = replacementTasks.values.map(\.task)
        for id in Array(replacements.keys) { cancelReplacement(in: id) }
        let closing = Array(closeTasks.values)
        let sessions = uniqueStates()
        let asked = sessions + closing.map(\.state)
        for state in asked { state.setQuitting(true) }
        for state in sessions { state.cancelForClosing(preservingAssemblyMotion: true) }
        let task = Task { [closeSession, saveUnsavedProject] in
            for replacement in replacing { await replacement.value }
            for closingSession in closing { await closingSession.task.value }
            for state in sessions { await closeSession(state) }
            var seen = Set<ObjectIdentifier>()
            for state in asked where seen.insert(ObjectIdentifier(state)).inserted {
                if state.hasUnsavedChanges, !(await saveUnsavedProject(state)) { return false }
            }
            return true
        }
        quitTask = task
        let shouldQuit = await task.value
        if !shouldQuit {
            quitTask = nil
            isQuitting = false
            // A design that was closed and is saved stays closed.
            for state in asked where hasWindow(for: state) || state.hasUnsavedChanges { state.setQuitting(false) }
            updateActiveStates()
            reopenUnsavedClosedProjects()
        }
        return shouldQuit
    }

    private func reopenUnsavedClosedProjects() {
        // Those the user has saved meanwhile no longer need their files.
        for (token, closing) in closeTasks where !closing.state.hasUnsavedChanges {
            closeTasks.removeValue(forKey: token)
            closingURLs = closingURLs.filter { $0.value != token }
        }
        guard let onReopenProjectWindow else { return }
        for closing in closeTasks.values where closing.state.hasUnsavedChanges && !hasWindow(for: closing.state) {
            guard !reopeningStates.values.contains(where: { $0 === closing.state }) else { continue }
            let request = ProjectWindowRequest(fileURL: closing.state.projectURL)
            reopeningStates[request.id] = closing.state
            onReopenProjectWindow(request)
        }
    }

    /// Other apps, and other Macs through iCloud, may have saved open designs
    /// while LAD was in the background.
    func checkForNewerFiles() {
        guard !isQuitting else { return }
        for state in uniqueStates() { state.checkForNewerFile(); state.checkForConflictVersions() }
    }

    func retryFailedSaves(automatically: Bool = false) {
        for state in uniqueStates() { state.retrySave(automatically: automatically) }
    }

    fileprivate func bind(_ window: NSWindow, id: UUID) {
        windows[id] = WindowReference(window)
        if unusedInitialWindows.contains(id) { window.orderOut(nil) }
        else if window.isKeyWindow { markActive(id) }
        retireUnusedInitialWindows()
    }

    private func retireUnusedInitialWindows() {
        guard !isQuitting, !retiringInitialWindows, !unusedInitialWindows.isEmpty,
              let targetID = focusOrder.reversed().first(where: { id in
                  !unusedInitialWindows.contains(id) && entries[id] != nil && windows[id]?.window?.isVisible == true
              }) else { return }
        // Keep a hidden placeholder alive until the requested file has a
        // visible window, so closing it cannot terminate the application.
        let closing = unusedInitialWindows.compactMap { id -> (UUID, NSWindow)? in
            guard let window = windows[id]?.window else { return nil }
            return (id, window)
        }
        guard !closing.isEmpty else { return }
        retiringInitialWindows = true
        defer { retiringInitialWindows = false }
        for (id, window) in closing {
            unusedInitialWindows.remove(id)
            window.close()
            // bind() may run before the anchor installs its close observer.
            windowClosed(id)
        }
        focus(targetID)
    }

    fileprivate func unbind(_ window: NSWindow?, id: UUID) {
        if windows[id]?.window === window { windows.removeValue(forKey: id) }
    }

    private func replacementTarget(at url: URL, in id: UUID, token: UUID) async throws -> ReplacementTarget {
        if let closingToken = closingURLs[url], let closing = closeTasks[closingToken] {
            for (alias, owner) in closingURLs where owner == closingToken { reserve(alias, for: id, token: token) }
            await closing.task.value
            try Task.checkCancellation()
            let destination = Self.canonicalURL(closing.state.projectURL ?? url)
            reserve(destination, for: id, token: token)
            if hasLoadedProject(closing.state) { return .open(closing.state, destination) }
            // A closing window may have canceled its very first read. It has
            // no validated document to reuse, so validate before saving the receiver.
            return .package(try await read(destination), destination)
        }
        if let existing = entryID(matching: url), let state = entries[existing]?.state {
            // Registration precedes the initial asynchronous read. Its source
            // alias alone does not establish that the package is a valid design.
            if hasLoadedProject(state) { return .open(state, url) }
        }
        return .package(try await read(url), url)
    }

    /// Reads a design unless it is no longer wanted. A download from iCloud
    /// can't be canceled, but nothing has to wait for it.
    private func read(_ url: URL) async throws -> LADProject {
        let (results, result) = AsyncThrowingStream.makeStream(of: LADProject.self)
        Task {
            do { result.yield(try await readProject(url)); result.finish() }
            catch { result.finish(throwing: error) }
        }
        for try await project in results { return project }
        throw CancellationError()
    }

    /// The closing whose save the design to open has to wait for.
    private func closing(of target: ReplacementTarget) -> (UUID, ClosingSession)? {
        switch target {
        case .open(let state, _): return closeTasks.first { $0.value.state === state }.map { ($0.key, $0.value) }
        case .package(_, let url):
            guard entryID(matching: url) == nil, let token = closingURLs[url] else { return nil }
            return closeTasks[token].map { (token, $0) }
        }
    }

    private func source(of target: ReplacementTarget) -> URL {
        switch target {
        case .open(let state, let url): return hasWindow(for: state) ? url : Self.canonicalURL(state.projectURL ?? url)
        case .package(_, let url): return url
        }
    }

    private func replacementIsCurrent(_ token: UUID, in id: UUID, session: ProjectWindowSession) -> Bool {
        !isQuitting && !Task.isCancelled && replacements[id]?.token == token && entries[id]?.session === session
    }

    @discardableResult
    private func cancelReplacement(in id: UUID) -> Replacement? {
        let replacement = replacements.removeValue(forKey: id)
        replacement?.task.cancel()
        replacement?.state.incomingProjectName = nil
        if let replacement { clearReservations(token: replacement.token) }
        return replacement
    }

    private func finishReplacement(_ token: UUID, in id: UUID) {
        if replacements[id]?.token == token { replacements.removeValue(forKey: id)?.state.incomingProjectName = nil }
        replacementTasks.removeValue(forKey: token)
        clearReservations(token: token)
    }

    private func reserve(_ url: URL, for id: UUID, token: UUID) {
        pendingURLs[url] = PendingRequest(windowID: id, token: token)
    }

    private func clearReservations(token: UUID) {
        pendingURLs = pendingURLs.filter { $0.value.token != token }
    }

    private func hasLoadedProject(_ state: AppState) -> Bool { state.projectURL != nil || state.canRenameProject }

    private func adoptClosedState(_ state: AppState) -> Set<URL> {
        var aliases = Set<URL>()
        let tokens = closeTasks.filter { $0.value.state === state }.map(\.key)
        for token in tokens {
            if state.projectURL == nil { aliases.formUnion(closingURLs.filter { $0.value == token }.map(\.key)) }
            closeTasks.removeValue(forKey: token)
            closingURLs = closingURLs.filter { $0.value != token }
        }
        state.continueShowing()
        return aliases
    }

    /// A window stopped showing the design. Agents and dialogs of the design go
    /// on with the viewport of another.
    private func moveViewport(of state: AppState) {
        if let window = windows(showing: state).first { state.useViewport(in: window) }
    }

    private func hasWindow(for state: AppState) -> Bool { entries.values.contains { $0.state === state } }

    private func hasOtherWindow(for state: AppState, excluding id: UUID) -> Bool {
        entries.contains { $0.key != id && $0.value.state === state }
    }

    /// Whether another window shows, or is about to show, a design. One in the
    /// Dock doesn't.
    private func hasOtherWindow(besides id: UUID) -> Bool {
        pendingURLs.values.contains { $0.windowID != id } || entries.keys.contains {
            $0 != id && !unusedInitialWindows.contains($0) && windows[$0]?.window?.isMiniaturized != true
        }
    }

    private func uniqueStates() -> [AppState] {
        var seen = Set<ObjectIdentifier>()
        return entries.values.compactMap { entry in seen.insert(ObjectIdentifier(entry.state)).inserted ? entry.state : nil }
    }

    private func updateActiveStates() {
        let activeState = activeID.flatMap { entries[$0]?.state }
        for state in uniqueStates() {
            state.setActiveProject(state === activeState)
            state.permissionDesign.windows = { [weak self, weak state] in state.flatMap { self?.windows(showing: $0) } ?? [] }
            state.saveTargetRefusal = { [weak self, weak state] url in state.flatMap { self?.refusal(toSave: $0, over: url) } }
        }
    }

    private func focus(_ id: UUID) {
        markActive(id)
        guard let window = windows[id]?.window else { return }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func entryID(matching url: URL, excluding excludedID: UUID? = nil, includingUnstarted: Bool = false) -> UUID? {
        focusOrder.reversed().first { id in
            guard id != excludedID, let entry = entries[id] else { return false }
            return matches(url, entry: entry, includingUnstarted: includingUnstarted)
        }
    }

    private func matches(_ url: URL, entry: Entry, includingUnstarted: Bool = false) -> Bool {
        // Registration precedes start(), so an initial file reservation
        // must also cover the interval before isWorking becomes true.
        // A failed read has started already and remains retryable.
        if includingUnstarted, entry.sourceURL == url, entry.state.projectURL == nil,
           !entry.state.hasStartedProjectSession { return true }
        if let current = entry.state.projectURL { return Self.canonicalURL(current) == url }
        if entry.inheritedAliases.contains(url) { return true }
        guard entry.sourceURL == url else { return false }
        // A former path must be released after a rename, and a file that
        // did not open when its window goes on with a new design.
        return entry.state.projectURL == nil && entry.state.isWorking && !entry.state.canRenameProject
    }

    private static func canonicalURL(_ url: URL) -> URL {
        ProjectFileOrigin.canonicalURL(url)
    }
}

struct ProjectWindowBridge: NSViewRepresentable {
    let id: UUID
    let state: AppState
    let coordinator: ProjectWindowCoordinator

    func makeNSView(context: Context) -> ProjectWindowAnchor {
        let view = ProjectWindowAnchor()
        view.configure(id: id, state: state, coordinator: coordinator)
        return view
    }

    func updateNSView(_ view: ProjectWindowAnchor, context: Context) {
        view.configure(id: id, state: state, coordinator: coordinator)
    }

    static func dismantleNSView(_ view: ProjectWindowAnchor, coordinator: ()) { view.disconnect() }
}

@MainActor
final class ProjectWindowAnchor: NSView {
    private var projectID: UUID?
    private weak var state: AppState?
    private weak var windowCoordinator: ProjectWindowCoordinator?
    private weak var observedWindow: NSWindow?
    private var observers: [NSObjectProtocol] = []
    private var closeConfirmation: ProjectWindowCloseConfirmation?

    func configure(id: UUID, state: AppState, coordinator: ProjectWindowCoordinator) {
        if projectID != id || windowCoordinator !== coordinator { disconnect() }
        projectID = id
        self.state = state
        windowCoordinator = coordinator
        connectWindow()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        connectWindow()
    }

    func disconnect() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        if let closeConfirmation, observedWindow?.delegate === closeConfirmation {
            observedWindow?.delegate = closeConfirmation.original
        }
        closeConfirmation = nil
        if let projectID { windowCoordinator?.unbind(observedWindow, id: projectID) }
        observedWindow = nil
    }

    private func connectWindow() {
        guard let window, let projectID, let state, let windowCoordinator else { return }
        window.title = state.projectDisplayName
        window.representedURL = state.projectURL
        window.isDocumentEdited = state.hasUnsavedChanges
        window.tabbingMode = .disallowed
        defer { confirmClosing(window, id: projectID, coordinator: windowCoordinator) }
        guard observedWindow !== window else { return }
        disconnect()
        observedWindow = window
        windowCoordinator.bind(window, id: projectID)
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak windowCoordinator] _ in
            MainActor.assumeIsolated { windowCoordinator?.markActive(projectID) }
        })
        observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak windowCoordinator] _ in
            MainActor.assumeIsolated { windowCoordinator?.windowClosed(projectID) }
        })
    }

    /// Wraps the window's delegate again if something replaced the wrapper.
    private func confirmClosing(_ window: NSWindow, id: UUID, coordinator: ProjectWindowCoordinator) {
        guard closeConfirmation == nil || window.delegate !== closeConfirmation else { return }
        let confirmation = ProjectWindowCloseConfirmation(original: window.delegate, projectStoppedByClosing: { [weak coordinator] in
            coordinator?.projectStoppedByClosing(id)
        }, confirm: { [weak coordinator] project, window in
            await coordinator?.confirmClose(project, window) ?? false
        })
        closeConfirmation = confirmation
        window.delegate = confirmation
    }
}
