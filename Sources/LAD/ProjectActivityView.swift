import AppKit
import SwiftUI

/// Auxiliary panes need their owning window before CAD geometry is available.
/// The background anchor never takes focus, pointer input, or layout space.
struct ProjectActivityWindowAnchor: NSViewRepresentable {
    var onWindowChanged: (NSWindow?) -> Void

    func makeNSView(context: Context) -> ProjectActivityWindowAnchorView {
        let view = ProjectActivityWindowAnchorView()
        view.onWindowChanged = onWindowChanged
        return view
    }

    func updateNSView(_ view: ProjectActivityWindowAnchorView, context: Context) {
        view.onWindowChanged = onWindowChanged
        onWindowChanged(view.window)
    }
}

final class ProjectActivityWindowAnchorView: NSView {
    var onWindowChanged: ((NSWindow?) -> Void)?
    override var acceptsFirstResponder: Bool { false }
    override var intrinsicContentSize: NSSize { .zero }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowChanged?(window)
    }
}

/// Tool Activity stays outside the document layout.
@MainActor
final class ProjectActivityPanelController: ProjectPanelController {
    init() { super.init(title: "Tool Activity", size: NSSize(width: 720, height: 560), minimumSize: NSSize(width: 480, height: 320)) }

    override func content(state: AppState) -> AnyView { AnyView(ProjectActivityView(state: state)) }
}

/// A design window's nonmodal pane. It is created only after an explicit
/// toggle, belongs to one workspace window, and never restores visible.
@MainActor
class ProjectPanelController: NSObject, ObservableObject, NSWindowDelegate {
    @Published private(set) var isVisible = false
    private(set) var panel: NSPanel?
    private(set) weak var owner: NSWindow?
    var title: String {
        didSet { panel?.title = title }
    }
    private let size: NSSize
    private let minimumSize: NSSize

    init(title: String, size: NSSize, minimumSize: NSSize) {
        self.title = title
        self.size = size
        self.minimumSize = minimumSize
    }

    var hasPanel: Bool { panel != nil }

    /// The pane's content for a design.
    func content(state: AppState) -> AnyView { AnyView(EmptyView()) }

    func toggle(state: AppState, owner window: NSWindow?) {
        if isVisible { hide() } else { show(state: state, owner: window) }
    }

    /// Shows the pane, or brings it to the front when it is showing.
    func show(state: AppState, owner window: NSWindow?) {
        if isVisible, let panel {
            panel.makeKeyAndOrderFront(nil)
            return
        }
        if panel == nil {
            let panel = ProjectUtilityPanel(contentRect: NSRect(origin: .zero, size: size),
                                            styleMask: [.titled, .closable, .resizable],
                                            backing: .buffered, defer: false)
            panel.title = title
            // The content's preferred color scheme does not reach the window
            // from a hosting view that is not its content view.
            panel.appearance = NSAppearance(named: .darkAqua)
            panel.contentMinSize = minimumSize
            panel.isReleasedWhenClosed = false
            panel.isFloatingPanel = true
            panel.hidesOnDeactivate = true
            panel.isMovable = true
            panel.isMovableByWindowBackground = false
            panel.collectionBehavior.insert(.fullScreenAuxiliary)
            panel.isRestorable = false
            panel.delegate = self
            self.panel = panel
        }
        guard let panel else { return }
        let host = NSHostingView(rootView: content(state: state)
            .preferredColorScheme(.dark))
        // AppKit owns this user-resizable panel's frame. Intrinsic SwiftUI
        // sizing must not renegotiate its bounds during title-bar dragging or
        // when long logs and asynchronously decoded images change layout.
        host.sizingOptions = []
        let container = NSView(frame: panel.contentView?.bounds ?? NSRect(origin: .zero, size: panel.contentLayoutRect.size))
        container.autoresizingMask = [.width, .height]
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        // A hosting view used directly as a window's contentView resets native
        // limits even with empty sizingOptions. Keep that bridge one level down.
        container.addSubview(host)
        panel.contentView = container
        panel.contentMinSize = minimumSize
        detachOwner()
        owner = window
        if let window {
            // A floating utility pane needs logical document ownership, not
            // native child-window geometry tracking. Let the window server
            // move it independently during title-bar drags.
            NotificationCenter.default.addObserver(self, selector: #selector(ownerClosed),
                                                   name: NSWindow.willCloseNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(ownerMiniaturizing),
                                                   name: NSWindow.willMiniaturizeNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(ownerRestored),
                                                   name: NSWindow.didDeminiaturizeNotification, object: window)
            let visible = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
            var origin = self.origin(of: panel.frame.size, beside: window)
            if let visible {
                origin.x = max(visible.minX, min(origin.x, visible.maxX - panel.frame.width))
                origin.y = max(visible.minY, min(origin.y, visible.maxY - panel.frame.height))
            }
            panel.setFrameOrigin(origin)
        } else { panel.center() }
        isVisible = true
        panel.makeKeyAndOrderFront(nil)
    }

    /// Where the pane first shows: at the top right of its window.
    func origin(of size: NSSize, beside window: NSWindow) -> NSPoint {
        NSPoint(x: window.frame.maxX - size.width - 20, y: window.frame.maxY - size.height - 70)
    }

    func hide() {
        // A sheet still on the pane ends as canceled, so whatever waits on
        // it, such as a question about an added document, finishes.
        for _ in 0..<8 {
            guard let panel, let sheet = panel.attachedSheet else { break }
            panel.endSheet(sheet, returnCode: .cancel)
        }
        panel?.orderOut(nil)
        panel?.contentView = nil
        detachOwner()
        isVisible = false
    }

    func close() {
        hide()
        panel?.contentView = nil
        panel?.close()
        panel = nil
    }

    func windowWillClose(_ notification: Notification) {
        guard let closed = notification.object as? NSWindow, closed === panel else { return }
        detachOwner()
        isVisible = false
        closed.contentView = nil
        panel = nil
    }

    @objc private func ownerClosed() { close() }

    @objc private func ownerMiniaturizing() { panel?.orderOut(nil) }

    @objc private func ownerRestored() {
        guard isVisible, owner?.isMiniaturized == false else { return }
        panel?.orderFront(nil)
    }

    private func detachOwner() {
        if let owner {
            NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: owner)
            NotificationCenter.default.removeObserver(self, name: NSWindow.willMiniaturizeNotification, object: owner)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didDeminiaturizeNotification, object: owner)
        }
        owner = nil
    }
}

private final class ProjectUtilityPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

struct ProjectActivityView: View {
    let state: AppState
    @ObservedObject private var activity: ProjectActivityStore
    @State private var expandedTasks = Set<UUID>()

    init(state: AppState) {
        self.state = state
        self.activity = state.projectActivity
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Tool Activity").font(.headline)
                    Text(state.projectDisplayName).font(.caption).foregroundStyle(Palette.muted).lineLimit(1)
                }
                Spacer()
                CopyButton(label: "Copy tool activity") { ProjectActivityTranscript.text(for: activity.tasks) }
                    .disabled(activity.tasks.isEmpty)
            }.padding(16)
            Divider()
            if activity.tasks.isEmpty {
                ContentUnavailableView("No tool activity yet", systemImage: "terminal")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(activity.tasks.reversed()) { task in taskView(task) }
                    }.padding(16)
                }
            }
        }
        .frame(minWidth: 480, minHeight: 320)
        .background(Palette.background)
        .onAppear { if let latest = activity.tasks.last { expandedTasks.insert(latest.id) } }
        .onChange(of: activity.tasks.last?.id) { _, id in if let id { expandedTasks.insert(id) } }
        .accessibilityLabel("Tool Activity")
    }

    private func taskView(_ task: ProjectTaskAudit) -> some View {
        DisclosureGroup(isExpanded: Binding(get: { expandedTasks.contains(task.id) }, set: {
            if $0 { expandedTasks.insert(task.id) } else { expandedTasks.remove(task.id) }
        })) {
            VStack(alignment: .leading, spacing: 12) {
                if let prompt = task.request ?? state.messages.first(where: { $0.id == task.userMessageID })?.content {
                    Text(prompt).font(.system(size: 11)).foregroundStyle(Palette.muted)
                        .textSelection(.enabled).padding(.top, 4)
                }
                ForEach(task.events.reversed()) { event in
                    ProjectActivityEventView(event: event, taskID: task.id, images: activity.images)
                }
            }.padding(.leading, 6)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: statusSymbol(task.status)).foregroundStyle(statusColor(task.status))
                VStack(alignment: .leading, spacing: 4) {
                    Text(task.actorDescription)
                        .font(.system(size: 12, weight: .semibold))
                    Text("\(task.startedAt.formatted(date: .abbreviated, time: .shortened)) · \(task.events.count) events")
                        .font(.system(size: 10)).foregroundStyle(Palette.muted)
                }
                Spacer()
                Text(task.status.capitalized).font(.system(size: 10)).foregroundStyle(statusColor(task.status))
                CopyButton(label: "Copy task activity") { ProjectActivityTranscript.text(for: [task]) }
            }
        }
        .tint(Palette.muted)
        .padding(12).background(Palette.panel, in: RoundedRectangle(cornerRadius: 8))
    }

    private func statusSymbol(_ status: String) -> String { ProjectActivityAppearance.symbol(status) }
    private func statusColor(_ status: String) -> Color { ProjectActivityAppearance.color(status) }
}

/// A tool image belongs to its exact task and call, rather than the latest
/// render. Collapsed entries do not create an image decoder or drawing view.
struct ProjectActivityEventView: View {
    var event: ProjectActivityEvent
    var taskID: UUID
    @ObservedObject var images: ProjectActivityImages
    @State private var isExpanded: Bool

    init(event: ProjectActivityEvent, taskID: UUID, images: ProjectActivityImages, initiallyExpanded: Bool = false) {
        self.event = event
        self.taskID = taskID
        self.images = images
        _isExpanded = State(initialValue: initiallyExpanded)
    }

    private var imageKey: ProjectActivityImageKey { ProjectActivityImageKey(taskID: taskID, eventID: event.id) }
    private var hasImageResult: Bool {
        event.status == "completed" && (event.title == "imageView" ||
            (ProjectActivityEvent.savedImageTools.contains(event.title) && event.output?.contains("image_path") == true))
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            if isExpanded { result }
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: ProjectActivityAppearance.symbol(event.status))
                    .foregroundStyle(ProjectActivityAppearance.color(event.status))
                VStack(alignment: .leading, spacing: 3) {
                    Text(event.title).font(.system(size: 11, weight: .medium)).lineLimit(3)
                    HStack(spacing: 6) {
                        Text(event.category.capitalized)
                        Text(event.date, style: .time)
                        if let seconds = event.durationSeconds { Text("\(seconds.formatted(.number.precision(.fractionLength(0...2)))) s") }
                        Text(event.status.capitalized)
                    }.font(.system(size: 9)).foregroundStyle(Palette.muted)
                }
                Spacer(minLength: 0)
                CopyButton(label: "Copy activity item") { ProjectActivityTranscript.text(for: event) }
            }
        }
        .tint(Palette.muted)
        .accessibilityIdentifier("projectActivityEvent-\(taskID.uuidString)-\(event.id)")
    }

    private var result: some View {
            VStack(alignment: .leading, spacing: 10) {
                if let input = event.input, !input.isEmpty { detail("Input", text: input) }
                if let reference = images.reference(for: imageKey, savedImage: event.image) {
                    ProjectActivityImagePreview(reference: reference, images: images)
                } else if hasImageResult {
                    Text("Preview unavailable").font(.caption).foregroundStyle(Palette.muted)
                }
                if let output = event.output, !output.isEmpty { detail("Output", text: output) }
                ForEach(Array((event.files ?? []).enumerated()), id: \.offset) { _, file in
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(file.path).font(.system(size: 9)).foregroundStyle(Palette.muted).textSelection(.enabled)
                            ProjectActivityText(text: String(decoding: file.data, as: UTF8.self)).frame(height: 180)
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                        }.padding(.top, 6)
                    } label: {
                        HStack {
                            Label(file.name, systemImage: "doc.text").font(.system(size: 10))
                            Spacer()
                            CopyButton(label: "Copy \(file.name)") { String(decoding: file.data, as: UTF8.self) }
                        }
                    }
                }
                if event.input?.isEmpty != false && event.output?.isEmpty != false && event.files?.isEmpty != false {
                    Text(event.status.capitalized).font(.caption).foregroundStyle(Palette.muted)
                }
            }.padding(.top, 8)
    }

    private func detail(_ label: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(label).font(.system(size: 10, weight: .semibold)).foregroundStyle(Palette.muted)
                Spacer()
                CopyButton(label: "Copy \(label.lowercased())") { event.readable(text) }
            }
            ProjectActivityText(text: text, event: event).frame(height: 160)
                .clipShape(RoundedRectangle(cornerRadius: 5))
        }
    }

}

private enum ProjectActivityAppearance {
    static func symbol(_ status: String) -> String {
        switch status {
        case "running", "started", "in_progress": return "clock"
        case "completed", "succeeded", "success": return "checkmark.circle"
        case "failed", "error": return "exclamationmark.circle"
        case "canceled", "cancelled": return "stop.circle"
        default: return "circle"
        }
    }

    static func color(_ status: String) -> Color {
        ["failed", "error", "running", "started", "in_progress"].contains(status) ? Palette.accent : Palette.muted
    }
}

/// A native read-only text view keeps long command outputs selectable and
/// searchable without laying out the entire log as SwiftUI view fragments.
private struct ProjectActivityText: NSViewRepresentable {
    var text: String
    /// Set for a call's input or output, which it can make readable.
    var event: ProjectActivityEvent?

    /// Shows a tool's text within the pane's width, and other text, such as a
    /// command's output or a source file, line by line.
    @MainActor
    final class Coordinator {
        private let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        private var shown: String?
        private var layout: Task<Void, Never>?

        deinit { layout?.cancel() }

        func show(_ text: String, of event: ProjectActivityEvent?, in scroll: NSScrollView) {
            guard shown != text else { return }
            shown = text
            layout?.cancel()
            guard let event, event.category == "tool" else { return set(text, hanging: nil, in: scroll) }
            // Long results take too long for the main thread.
            guard text.utf8.count > 100_000 else { return set(readable: event.laidOut(text), text, of: event, in: scroll) }
            layout = Task { [weak self, weak scroll] in
                let readable = await Task.detached(priority: .userInitiated) { event.laidOut(text) }.value
                guard !Task.isCancelled, let self, let scroll else { return }
                set(readable: readable, text, of: event, in: scroll)
            }
        }

        private func set(readable: String?, _ text: String, of event: ProjectActivityEvent, in scroll: NSScrollView) {
            let wraps = event.isLADTool && text.utf8.count <= ProjectActivityToolText.maximumLength
            set(readable ?? text, hanging: readable != nil ? 2 : wraps ? 0 : nil, in: scroll)
        }

        /// Wrapped lines hang by some characters more than they are indented;
        /// nil doesn't wrap them.
        private func set(_ text: String, hanging: Int?, in scroll: NSScrollView) {
            guard let view = scroll.documentView as? NSTextView, let container = view.textContainer else { return }
            let unlimited = CGFloat.greatestFiniteMagnitude
            scroll.hasHorizontalScroller = hanging == nil
            view.isHorizontallyResizable = hanging == nil
            container.widthTracksTextView = hanging != nil
            view.autoresizingMask = hanging == nil ? [] : [.width]
            if hanging == nil { container.size = NSSize(width: unlimited, height: unlimited) }
            else { view.setFrameSize(NSSize(width: scroll.contentSize.width, height: view.frame.height)) }
            view.string = text
            if let hanging { hang(view, by: hanging) }
            view.sizeToFit()
        }

        private func hang(_ view: NSTextView, by characters: Int) {
            guard let storage = view.textStorage else { return }
            let text = storage.string as NSString, column = font.maximumAdvancement.width
            var styles: [Int: NSParagraphStyle] = [:], start = 0
            storage.beginEditing()
            while start < text.length {
                let line = text.lineRange(for: NSRange(location: start, length: 0))
                var indentation = 0
                while indentation < min(line.length, 32), text.character(at: start + indentation) == 32 { indentation += 1 }
                let style = styles[indentation] ?? {
                    let style = NSMutableParagraphStyle()
                    style.headIndent = CGFloat(indentation + characters) * column
                    return style
                }()
                styles[indentation] = style
                storage.addAttribute(.paragraphStyle, value: style, range: line)
                start = NSMaxRange(line)
            }
            storage.endEditing()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 160))
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.usesFindPanel = true
        view.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        view.textColor = .labelColor
        view.backgroundColor = .textBackgroundColor
        view.textContainerInset = NSSize(width: 8, height: 8)
        view.isVerticallyResizable = true
        view.minSize = NSSize(width: 0, height: 160)
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.show(text, of: event, in: scroll)
    }
}

enum ProjectActivityTranscript {
    static func text(for tasks: [ProjectTaskAudit]) -> String {
        tasks.map { task in
            let selection = "\(task.model.flatMap { $0.isEmpty ? nil : $0 } ?? "Default model") · \(task.reasoningEffort.flatMap { $0.isEmpty ? nil : $0 } ?? "Default")"
            let actor = task.externalClient != nil ? task.actorDescription :
                task.agent.flatMap(AgentVendor.init(rawValue:)).map { "\($0.displayName) · \(selection)" } ?? selection
            let heading = "\(task.startedAt.formatted(date: .abbreviated, time: .standard)) · \(actor) · \(task.status)"
            var sections = [heading]
            if let client = task.externalClient {
                sections.append("Client: \(client.name)\(client.version.map { " (\($0))" } ?? "")\nClient ID: \(client.clientID)")
            }
            if let request = task.request { sections.append("Request:\n\(request)") }
            return (sections + task.events.map { text(for: $0) }).joined(separator: "\n\n")
        }.joined(separator: "\n\n────────────────────\n\n")
    }

    static func text(for event: ProjectActivityEvent) -> String {
        var lines = ["\(event.date.formatted(date: .abbreviated, time: .standard)) · \(event.category) · \(event.title) · \(event.status)"]
        if let duration = event.durationSeconds { lines.append("Duration: \(duration) s") }
        if let input = event.input, !input.isEmpty { lines.append("Input:\n\(event.readable(input))") }
        if let output = event.output, !output.isEmpty { lines.append("Output:\n\(event.readable(output))") }
        for file in event.files ?? [] {
            lines.append("File: \(file.name)\nPath: \(file.path)\n\(String(decoding: file.data, as: UTF8.self))")
        }
        return lines.joined(separator: "\n")
    }
}
