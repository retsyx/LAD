import AppKit
import Combine
import Foundation

enum AgentPermissionDecisionSource: String, Sendable {
    case policy
    case user
}

struct AgentPermissionDecision: Equatable, Sendable {
    let allowed: Bool
    let source: AgentPermissionDecisionSource
    let rememberedPolicy: AgentPermissionPolicy?
}

enum AgentPermissionPromptResponse: Equatable, Sendable {
    case decision(allowed: Bool, remember: Bool)
    case cancelled
}

@MainActor
final class AgentPermissionPrompt {
    let operation: String
    let reason: String
    /// An additional effect of allowing, stated by the requesting task.
    let consequence: String?
    weak var window: NSWindow?

    init(operation: String, reason: String, consequence: String? = nil, window: NSWindow?) {
        self.operation = operation
        self.reason = reason
        self.consequence = consequence
        self.window = window
    }
}

/// Dismissal must not produce an approval. A late presenter callback is ignored
/// after cancellation, window close, or a change of the design's choice.
@MainActor
final class AgentPermissionPresentation {
    private var onDismiss: (@MainActor () -> Void)?

    init(dismiss: @escaping @MainActor () -> Void) { onDismiss = dismiss }

    func dismiss() {
        let action = onDismiss
        onDismiss = nil
        action?()
    }
}

@MainActor
protocol AgentPermissionPresenting {
    func present(_ prompt: AgentPermissionPrompt,
                 completion: @escaping @MainActor (AgentPermissionPromptResponse) -> Void) -> AgentPermissionPresentation
}

/// What allowing a request turns on for its task until the task ends or the
/// user takes the permission back.
struct AgentPermissionAccess {
    let task: UUID
    let grant: @MainActor () -> Void
    let revoke: @MainActor () -> Void
}

/// The network access the user allowed for one design request. Whoever starts
/// the request ends it. Until then it holds for every agent process the request
/// needs: to correct a response, to go on in a new session or to repair a design.
@MainActor
final class AgentNetworkAccess {
    private let id = UUID()
    /// What the user allowed; empty while the request has no access.
    private(set) var operations: [String] = []
    /// The user took it back, and the agent does not know yet.
    var wasTakenBack = false
    /// For the agent process at work now.
    var onAllowed: ((_ operation: String) -> Void)?
    var onRevoked: (() -> Void)?
    private var controller: AgentPermissionController?
    private var ended = false

    var isOn: Bool { !operations.isEmpty }

    func access(for operation: String, by controller: AgentPermissionController) -> AgentPermissionAccess {
        self.controller = controller
        return AgentPermissionAccess(task: id, grant: { [self] in
            // An answer can come after the request was stopped.
            guard !ended else { controller.endAccess(of: id); return }
            operations.append(operation)
            onAllowed?(operation)
        }, revoke: { [self] in
            guard isOn else { return }
            operations = []
            wasTakenBack = true
            onRevoked?()
        })
    }

    /// The request is over. Nothing turns its access on again.
    func end() {
        ended = true
        operations = []
        onAllowed = nil; onRevoked = nil
        controller?.endAccess(of: id)
        controller = nil
    }
}

/// This gate returns permission metadata only. It never installs software or
/// executes the requested operation. Each design has its own choice, kept on
/// this Mac outside the design (`AgentPermissionChoices`).
@MainActor
final class AgentPermissionController: ObservableObject {
    /// The app gives it this Mac's record at launch. In other hosts, including
    /// tests, choices last only as long as their controller.
    static var shared = AgentPermissionController()

    var choices: AgentPermissionChoices
    /// The open designs, as far as they had a choice or a file.
    let projects = NSHashTable<AgentPermissionProject>.weakObjects()
    /// What allowed requests turned on for the tasks still running, by task.
    private(set) var accesses: [UUID: (project: AgentPermissionProject, access: AgentPermissionAccess)] = [:]
    private let presenter: any AgentPermissionPresenting
    private var pending: [UUID: Request] = [:]
    private var queue: [UUID] = []
    private var activeID: UUID?
    private var presentation: AgentPermissionPresentation?
    /// While LAD is hidden, AppKit reports open windows just like closed ones.
    private let closedWindows = NSHashTable<NSWindow>.weakObjects()

    init(choices: AgentPermissionChoices = AgentPermissionChoices(), presenter: (any AgentPermissionPresenting)? = nil) {
        self.choices = choices
        self.presenter = presenter ?? NativeAgentPermissionPresenter()
        NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose(_:)), name: NSWindow.willCloseNotification, object: nil)
    }

    func request(operation: String, reason: String, consequence: String? = nil, project: AgentPermissionProject,
                 access: AgentPermissionAccess? = nil, window: NSWindow?) async throws -> AgentPermissionDecision {
        try Task.checkCancellation()
        guard !operation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              operation.utf8.count <= 8_192, reason.utf8.count <= 8_192,
              !operation.contains("\0"), !reason.contains("\0") else {
            throw LADError.message("The agent permission request is empty or too long.")
        }
        let id = UUID()
        let cancellation = AgentPermissionCancellation()
        let result = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AgentPermissionDecision, Error>) in
                let request = Request(operation: operation, reason: reason, consequence: consequence, project: project,
                                      access: access, window: window, continuation: continuation, cancellation: cancellation)
                pending[id] = request
                queue.append(id)
                // Another design's open question does not hold up a choice made here.
                answerByChoice()
            }
        } onCancel: { [weak self] in
            cancellation.cancel()
            Task { @MainActor [weak self] in self?.cancel(id) }
        }
        try Task.checkCancellation()
        return result
    }

    /// The task is over, and with it what its requests turned on.
    func endAccess(of task: UUID) {
        guard accesses[task] != nil else { return }
        objectWillChange.send()
        accesses[task] = nil
    }

    func revokeAccess(where isAffected: (AgentPermissionProject) -> Bool) {
        let affected = accesses.values.filter { isAffected($0.project) }
        for (_, access) in affected { accesses[access.task] = nil }
        for (_, access) in affected { access.revoke() }
    }

    /// Answers the waiting requests of designs that do not ask each time.
    func answerByChoice() {
        // Drain a snapshot without presenting another sheet between results.
        for id in queue {
            guard let request = pending[id] else { continue }
            let choice = choice(for: request.project)
            guard choice != .ask else { continue }
            let decision = AgentPermissionDecision(allowed: choice == .alwaysAllow, source: .policy, rememberedPolicy: choice)
            finish(id, result: isCancelledOrOrphaned(request) ? .failure(CancellationError()) : .success(decision), advanceQueue: false)
        }
        advance()
    }

    private func advance() {
        guard activeID == nil else { return }
        while let id = queue.first {
            guard let request = pending[id] else { queue.removeFirst(); continue }
            if isCancelledOrOrphaned(request) {
                finish(id, result: .failure(CancellationError()), advanceQueue: false)
                continue
            }
            activeID = id
            let shown = presenter.present(request.prompt) { [weak self] response in
                self?.receive(response, for: id)
            }
            // Injectable/native presenters can complete synchronously. Never
            // retain their obsolete token or replace a newer queued dialog.
            if activeID == id { presentation = shown }
            else { shown.dismiss() }
            return
        }
    }

    private func receive(_ response: AgentPermissionPromptResponse, for id: UUID) {
        guard activeID == id, let request = pending[id] else { return }
        guard !isCancelledOrOrphaned(request) else { cancel(id); return }
        switch response {
        case .cancelled:
            cancel(id)
        case .decision(let allowed, let remember):
            let remembered: AgentPermissionPolicy? = remember ? (allowed ? .alwaysAllow : .alwaysDeny) : nil
            let decision = AgentPermissionDecision(allowed: allowed, source: .user, rememberedPolicy: remembered)
            finish(id, result: .success(decision), advanceQueue: !remember)
            if let remembered { choose(remembered, for: request.project); advance() }
        }
    }

    private func cancel(_ id: UUID) {
        finish(id, result: .failure(CancellationError()))
    }

    private func isCancelledOrOrphaned(_ request: Request) -> Bool {
        guard !request.cancellation.isCancelled else { return true }
        guard request.hadOwner else { return false }
        guard let owner = request.prompt.window else { return true }
        return closedWindows.contains(owner) && !owner.isVisible && !owner.isMiniaturized
    }

    @objc private func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        closedWindows.add(window)
        leave(window)
    }

    /// The window closes, or goes on with another design. Its questions go to
    /// another window of their design, and end with the last one.
    func leave(_ window: NSWindow) {
        // Settle the window's whole queue before advancing, so a second request
        // cannot briefly present another sheet on the window while it closes.
        for id in queue {
            guard let request = pending[id], request.prompt.window === window else { continue }
            guard let other = request.project.windows?().first(where: { $0 !== window }) else {
                finish(id, result: .failure(CancellationError()), advanceQueue: false)
                continue
            }
            request.prompt.window = other
            if activeID == id { withdraw() }
        }
        advance()
    }

    private func withdraw() {
        let shown = presentation
        activeID = nil
        presentation = nil
        // Remove state before dismissal: AppKit can synchronously report the
        // aborted sheet, and a test presenter may call back during dismissal.
        shown?.dismiss()
    }

    private func finish(_ id: UUID, result: Result<AgentPermissionDecision, Error>, advanceQueue: Bool = true) {
        guard let request = pending.removeValue(forKey: id) else { return }
        queue.removeAll { $0 == id }
        if activeID == id { withdraw() }
        if let access = request.access, case .success(let decision) = result, decision.allowed {
            // A change of the choice from here on finds it and takes it back.
            objectWillChange.send()
            accesses[access.task] = (request.project, access)
            access.grant()
        }
        request.continuation.resume(with: result)
        if advanceQueue { advance() }
    }

    @MainActor
    private final class Request {
        let prompt: AgentPermissionPrompt
        let project: AgentPermissionProject
        let access: AgentPermissionAccess?
        let hadOwner: Bool
        let continuation: CheckedContinuation<AgentPermissionDecision, Error>
        let cancellation: AgentPermissionCancellation

        init(operation: String, reason: String, consequence: String?, project: AgentPermissionProject, access: AgentPermissionAccess?,
             window: NSWindow?, continuation: CheckedContinuation<AgentPermissionDecision, Error>, cancellation: AgentPermissionCancellation) {
            self.project = project
            self.access = access
            prompt = AgentPermissionPrompt(operation: operation, reason: reason, consequence: consequence, window: window)
            hadOwner = window != nil
            self.continuation = continuation
            self.cancellation = cancellation
        }
    }
}

/// Cancellation handlers can run off the main actor. Record cancellation before
/// enqueueing its UI cleanup, so a simultaneous button click cannot grant it.
private final class AgentPermissionCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
    }
}

@MainActor
final class NativeAgentPermissionPresenter: AgentPermissionPresenting {
    var attention = UserAttention()

    func present(_ prompt: AgentPermissionPrompt,
                 completion: @escaping @MainActor (AgentPermissionPromptResponse) -> Void) -> AgentPermissionPresentation {
        let request = attention.request()
        let session = AgentPermissionAlertSession(prompt: prompt) { [attention] response in
            attention.cancel(request)
            if let response { completion(response) }
        }
        session.show()
        return AgentPermissionPresentation { session.dismiss() }
    }
}

/// Takes the keyboard only once its window shows. As the view that has it from
/// the start, macOS would scroll it to its middle, away from the operation.
private final class AgentPermissionTextView: NSTextView {
    override var acceptsFirstResponder: Bool { window?.isVisible == true && super.acceptsFirstResponder }
}

@MainActor
private final class AgentPermissionAlertSession: NSObject {
    private let alert = NSAlert()
    private let prompt: AgentPermissionPrompt
    private var completion: (@MainActor (AgentPermissionPromptResponse?) -> Void)?
    private var closeObserver: NSObjectProtocol?
    private var unhideObserver: NSObjectProtocol?
    private var level: PanelLevel?
    private var finished = false

    /// Completes once, without a response if the request ended by itself.
    init(prompt: AgentPermissionPrompt, completion: @escaping @MainActor (AgentPermissionPromptResponse?) -> Void) {
        self.prompt = prompt
        self.completion = completion
        super.init()
    }

    func show() {
        alert.messageText = "Allow this agent request?"
        alert.informativeText = (["Applies only to the agent’s temporary task workspace."] + [prompt.consequence].compactMap { $0 })
            .joined(separator: " ")
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Deny")
        alert.addButton(withTitle: "Allow")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Remember for this design"
        alert.suppressionButton?.state = .off
        alert.accessoryView = requestView()
        alert.window.title = "Agent Permission"
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
            object: alert.window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.complete(.cancelled) }
            }
        showAlert()
    }

    private func showAlert() {
        if let unhideObserver { NotificationCenter.default.removeObserver(unhideObserver) }
        unhideObserver = nil
        // Any window shown now would bring LAD back, so wait until the user does.
        guard !NSApplication.shared.isHidden else {
            unhideObserver = NotificationCenter.default.addObserver(forName: NSApplication.didUnhideNotification,
                object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.showAlert() }
                }
            return
        }
        if let owner = prompt.window {
            guard owner.isVisible || owner.isMiniaturized else { complete(.cancelled); return }
            if owner.attachedSheet == nil {
                alert.beginSheetModal(for: owner) { [weak self] response in
                    MainActor.assumeIsolated { self?.respond(response) }
                }
            } else {
                // Do not leave an undismissable alert queued behind an unrelated
                // save/open sheet. The controller retains this logical owner.
                showPanel()
            }
        } else {
            // A headless caller may explicitly use an application-level panel.
            // Never borrow NSApp.keyWindow from an unrelated design.
            showPanel()
        }
    }

    private func showPanel() {
        // An alert puts its request, text and buttons in place only when it runs itself.
        alert.layout()
        for button in alert.buttons {
            button.target = self
            button.action = #selector(clicked(_:))
        }
        alert.window.styleMask.insert(.closable)
        alert.window.standardWindowButton(.closeButton)?.isEnabled = true
        level = PanelLevel(alert.window)
        alert.window.center()
        alert.window.makeKeyAndOrderFront(nil)
    }

    private func requestView() -> NSView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 170))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let text = AgentPermissionTextView(frame: scroll.contentView.bounds)
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.drawsBackground = false
        text.font = .systemFont(ofSize: NSFont.systemFontSize)
        text.textContainerInset = NSSize(width: 8, height: 8)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.containerSize = NSSize(width: scroll.contentSize.width, height: .greatestFiniteMagnitude)
        text.textStorage?.setAttributedString(requestText())
        text.setAccessibilityLabel("Agent permission request")
        scroll.documentView = text
        return scroll
    }

    /// The agent's words are set in below LAD's bold headings, so that lines of
    /// a reason cannot pass for another heading, and keep at most one blank
    /// line, so that a gap cannot hide the rest.
    private func requestText() -> NSAttributedString {
        let size = NSFont.systemFontSize
        let indented = NSMutableParagraphStyle()
        indented.firstLineHeadIndent = 12
        indented.headIndent = 12
        let heading: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: size), .foregroundColor: NSColor.textColor]
        let words: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.textColor,
                                                    .paragraphStyle: indented]
        var lines = [Substring]()
        for line in prompt.reason.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let isBlank = line.unicodeScalars.allSatisfy { $0.properties.isWhitespace || $0.properties.isDefaultIgnorableCodePoint || $0 == "\u{2800}" }
            if !isBlank { lines.append(line) } else if lines.last != "" { lines.append("") }
        }
        let text = NSMutableAttributedString()
        for (string, attributes) in [("Operation\n", heading), (prompt.operation + "\n\n", words),
                                     ("Reason\n", heading), (lines.joined(separator: "\n"), words)] {
            text.append(NSAttributedString(string: string, attributes: attributes))
        }
        return text
    }

    @objc private func clicked(_ sender: NSButton) {
        respond(sender === alert.buttons[1] ? .alertSecondButtonReturn : .alertFirstButtonReturn)
    }

    private func respond(_ response: NSApplication.ModalResponse) {
        switch response {
        case .alertFirstButtonReturn:
            complete(.decision(allowed: false, remember: alert.suppressionButton?.state == .on))
        case .alertSecondButtonReturn:
            complete(.decision(allowed: true, remember: alert.suppressionButton?.state == .on))
        default:
            complete(.cancelled)
        }
    }

    func dismiss() { complete(nil) }

    private func complete(_ response: AgentPermissionPromptResponse?) {
        guard !finished else { return }
        finished = true
        for observer in [closeObserver, unhideObserver].compactMap({ $0 }) { NotificationCenter.default.removeObserver(observer) }
        closeObserver = nil
        unhideObserver = nil
        let callback = completion
        completion = nil
        if let owner = alert.window.sheetParent { owner.endSheet(alert.window, returnCode: .abort) }
        alert.window.orderOut(nil)
        callback?(response)
    }
}
