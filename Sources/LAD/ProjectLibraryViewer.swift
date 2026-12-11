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

/// One library document's pane.
@MainActor
final class ProjectLibraryViewerController: ProjectPanelController {
    let documentID: UUID
    var onClose: (() -> Void)?
    /// How many panes were open before this one, which it steps away from.
    private let cascade: Int
    private weak var state: AppState?
    private var formatted: (sha256: String, text: NSAttributedString)?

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

    /// The document's text as shown, formatted again only when its contents change.
    func text(of document: ProjectLibraryItem) -> NSAttributedString {
        guard let data = document.data, let sha256 = document.sha256 else { return NSAttributedString() }
        if let formatted, formatted.sha256 == sha256 { return formatted.text }
        let text = ConversationMarkdown.format(Self.string(data), reflowing: true)
        formatted = (sha256, text)
        return text
    }

    /// A document's text: UTF-16 when it starts with a byte order mark,
    /// otherwise UTF-8.
    static func string(_ data: Data) -> String {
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
    let viewer: ProjectLibraryViewerController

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
            ProjectLibraryDocumentText(text: document.map(viewer.text(of:)) ?? NSAttributedString())
        }
        .frame(minWidth: 360, minHeight: 240)
        .background(Palette.background)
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
/// conversation's text does.
struct ProjectLibraryDocumentText: NSViewRepresentable {
    let text: NSAttributedString

    func makeNSView(context: Context) -> NSScrollView {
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
