import AppKit
import SwiftUI

/// The library's Markdown documents open in LAD, each in a pane of its own
/// that follows the document as it changes, and closes when the document is
/// deleted or its design closes.
@MainActor
final class ProjectLibraryViewers {
    private var open = [UUID: ProjectLibraryViewerController]()

    /// Whether LAD shows a document itself rather than in another app.
    static func shows(_ name: String) -> Bool {
        ["md", "markdown"].contains((name as NSString).pathExtension.lowercased())
    }

    /// Shows a document's pane, or brings it to the front.
    func show(_ id: UUID, state: AppState, owner window: NSWindow?) {
        guard let document = state.library.item(id), !document.isFolder else { return }
        let viewer = open[id] ?? {
            let viewer = ProjectLibraryViewerController(documentID: id, name: document.name, cascade: open.count)
            viewer.onClose = { [weak self, weak viewer] in
                if let viewer, self?.open[id] === viewer { self?.open[id] = nil }
            }
            open[id] = viewer
            return viewer
        }()
        viewer.show(state: state, owner: window)
    }

    func viewer(for id: UUID) -> ProjectLibraryViewerController? { open[id] }

    func closeAll() {
        for viewer in Array(open.values) { viewer.close() }
        open = [:]
    }
}

/// One library document's pane. The document is formatted off the main
/// thread. A long document first shows its opening while the rest
/// formats; changed contents show once formatted, the last text until then.
@MainActor
final class ProjectLibraryViewerController: ProjectPanelController {
    let documentID: UUID
    var onClose: (() -> Void)?
    /// The document's text as shown.
    @Published private(set) var text: NSAttributedString?
    /// The pane has waited a moment for its first text.
    @Published private(set) var isWaiting = false
    /// How many panes were open before this one, which it steps away from.
    private let cascade: Int
    private weak var state: AppState?
    /// The contents being formatted or shown, and those shown in full.
    private var requested: String?
    private var shown: String?

    init(documentID: UUID, name: String, cascade: Int) {
        self.documentID = documentID
        self.cascade = cascade
        super.init(title: name, size: NSSize(width: 620, height: 680), minimumSize: NSSize(width: 360, height: 240))
    }

    override func content(state: AppState) -> AnyView {
        self.state = state
        return AnyView(ProjectLibraryViewerView(state: state, viewer: self))
    }

    /// Centered below the window's top, each later pane a step down and right.
    override func origin(of size: NSSize, beside window: NSWindow) -> NSPoint {
        let step = CGFloat(cascade % 8) * 22
        return NSPoint(x: window.frame.midX - size.width / 2 + step, y: window.frame.maxY - size.height - 70 - step)
    }

    override func windowWillClose(_ notification: Notification) {
        let closing = (notification.object as? NSWindow).map { $0 === panel } ?? false
        super.windowWillClose(notification)
        if closing { onClose?() }
    }

    /// Formats the document's contents, unless they are already shown or being formatted.
    func load(_ document: ProjectLibraryItem) {
        guard let data = document.data, let sha256 = document.sha256, sha256 != requested else { return }
        requested = sha256
        let first = text == nil
        Task { [weak self] in
            let formatted = await Task.detached(priority: .userInitiated) {
                Formatted(text: ConversationMarkdown.format(Self.string(data), reflowing: true) { opening in
                    guard first else { return }
                    let opening = Formatted(text: opening)
                    Task { @MainActor [weak self] in self?.show(opening.text, of: sha256, whole: false) }
                })
            }.value
            self?.show(formatted.text, of: sha256, whole: true)
        }
        guard text == nil else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            if let self, self.text == nil, self.requested == sha256 { self.isWaiting = true }
        }
    }

    private func show(_ formatted: NSAttributedString, of sha256: String, whole: Bool) {
        guard requested == sha256, shown != sha256 else { return }
        text = formatted
        isWaiting = false
        if whole { shown = sha256 }
    }

    /// Text formatted off the main thread, which nothing changes after.
    private struct Formatted: @unchecked Sendable {
        let text: NSAttributedString
    }

    /// A document's text: UTF-16 when it starts with a byte order mark,
    /// otherwise UTF-8.
    nonisolated static func string(_ data: Data) -> String {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]), let text = String(data: data, encoding: .utf16) {
            return text
        }
        var text = String(decoding: data, as: UTF8.self)
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        return text
    }

    /// Opens the document in another app: the chosen one, or the one macOS
    /// opens its kind of file with.
    func openElsewhere(with application: URL? = nil) {
        guard let state else { return }
        let id = documentID
        Task { [weak self] in
            do { try await state.openLibraryDocument(id, with: application) }
            catch { self?.present(error) }
        }
    }

    func chooseApplication() {
        ProjectLibraryOpenWith.chooseApplication(in: panel) { [weak self] in self?.openElsewhere(with: $0) }
    }

    private func present(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "The document couldn't be opened."
        alert.informativeText = error.localizedDescription
        if let panel { alert.beginSheetModal(for: panel) } else { alert.runModal() }
    }
}

struct ProjectLibraryViewerView: View {
    let state: AppState
    @ObservedObject var viewer: ProjectLibraryViewerController
    private static let empty = NSAttributedString()

    var body: some View {
        let document = state.library.item(viewer.documentID).flatMap { $0.isFolder ? nil : $0 }
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(document?.name ?? viewer.title).font(.headline).lineLimit(1).truncationMode(.middle)
                    Text(state.projectDisplayName).font(.caption).foregroundStyle(Palette.muted).lineLimit(1)
                }
                Spacer()
                if let document { ProjectLibraryOpenElsewhereButton(name: document.name, viewer: viewer) }
            }.padding(16)
            Divider()
            ProjectLibraryDocumentText(text: viewer.text ?? Self.empty)
                .overlay { if viewer.isWaiting { ProgressView().controlSize(.small) } }
        }
        .frame(minWidth: 360, minHeight: 240)
        .background(Palette.background)
        .onChange(of: document?.sha256, initial: true) { _, _ in
            if let document { viewer.load(document) }
        }
        .onChange(of: document?.name, initial: true) { _, name in
            if let name { viewer.title = name }
            // The pane closes after this update.
            else { Task { @MainActor in viewer.close() } }
        }
    }
}

/// Opens the document in another app: on click, the app macOS opens its kind
/// of file with; from the menu, any app LAD may open it with.
private struct ProjectLibraryOpenElsewhereButton: View {
    let name: String
    let viewer: ProjectLibraryViewerController

    var body: some View {
        let choices = ProjectLibraryOpenWith.choices(forDocumentsNamed: [name])
        let help = choices.lazy.compactMap { choice -> String? in
            if case .application(let application) = choice, application.isDefault { return "Open with \(application.name)" }
            return nil
        }.first ?? "Open With"
        Menu {
            ForEach(Array(choices.enumerated()), id: \.offset) { _, choice in
                switch choice {
                case .application(let application):
                    Button { viewer.openElsewhere(with: application.url) } label: {
                        Label { Text(application.title) } icon: { Image(nsImage: application.icon) }
                    }
                case .separator:
                    Divider()
                case .other:
                    Button("Other…") { viewer.chooseApplication() }
                }
            }
        } label: {
            Image(systemName: "arrow.up.forward.app")
        } primaryAction: {
            viewer.openElsewhere()
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .fixedSize()
        .foregroundStyle(Palette.muted)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// A document's formatted text, which scrolls, and finds and copies as the
/// conversation's text does. AppKit lays out only the text it shows, so a
/// long document shows at once.
struct ProjectLibraryDocumentText: NSViewRepresentable {
    let text: NSAttributedString

    func makeNSView(context: Context) -> NSScrollView { Self.makeScrollView() }

    /// The scrolling text view the pane shows its document in.
    static func makeScrollView() -> NSScrollView {
        let view = ProjectLibraryDocumentTextView()
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainerInset = NSSize(width: 20, height: 16)
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.setAccessibilityLabel("Document")
        let scroll = NSScrollView()
        scroll.documentView = view
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.findBarPosition = .aboveContent
        scroll.appearance = NSAppearance(named: .darkAqua)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        (scroll.documentView as? ProjectLibraryDocumentTextView)?.show(text)
    }
}

/// Command-F, Command-G and Shift-Command-G find in the document, before
/// the app's Find menu, which finds in the conversation.
final class ProjectLibraryDocumentTextView: ConversationTextView {
    override init() {
        super.init()
        textContainer?.replaceLayoutManager(ProjectLibraryDocumentLayoutManager())
    }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        let action: NSTextFinder.Action? = switch (event.charactersIgnoringModifiers?.lowercased(), modifiers) {
        case ("f", .command): .showFindInterface
        case ("g", .command): .nextMatch
        case ("g", [.command, .shift]): .previousMatch
        default: nil
        }
        guard let action else { return super.performKeyEquivalent(with: event) }
        let sender = NSMenuItem()
        sender.tag = action.rawValue
        performTextFinderAction(sender)
        return true
    }
}

/// Lays out only the text a document's pane shows. Laying out a table asks
/// to redraw it, which lays out the next table first, one level deeper for
/// each table, so a document with thousands of tables would overflow the
/// stack; a redraw asked for while one is worked out redraws the whole view
/// instead, which draws only what shows.
final class ProjectLibraryDocumentLayoutManager: ConversationLayoutManager {
    private var invalidating = false

    override init() {
        super.init()
        allowsNonContiguousLayout = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func invalidateDisplay(forCharacterRange range: NSRange) {
        guard !invalidating else {
            for container in textContainers { container.textView?.needsDisplay = true }
            return
        }
        invalidating = true
        defer { invalidating = false }
        super.invalidateDisplay(forCharacterRange: range)
    }
}
