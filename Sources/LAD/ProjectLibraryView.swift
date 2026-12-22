import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The design's library pane, beside Tool Activity.
@MainActor
final class ProjectLibraryPanelController: ProjectPanelController {
    private let outline = ProjectLibraryOutlineController()
    /// The documents opened in LAD, which stay open when the pane hides.
    let viewers = ProjectLibraryViewers()

    init() {
        super.init(title: "Library", size: NSSize(width: 640, height: 460), minimumSize: NSSize(width: 460, height: 280))
        outline.onView = { [weak self] id, state in
            guard let self else { return }
            self.viewers.show(id, state: state, owner: self.owner)
        }
    }

    override func close() {
        viewers.closeAll()
        super.close()
    }

    override func content(state: AppState) -> AnyView {
        // A new outline replaces the one hidden with the pane's last content,
        // and a new search the one that ended with it.
        outline.coordinator = nil
        outline.search = ProjectLibrarySearch()
        return AnyView(ProjectLibraryView(state: state, outline: outline))
    }

    /// Shows the pane with a document selected and in view.
    func reveal(_ id: UUID, state: AppState, owner window: NSWindow?) {
        show(state: state, owner: window)
        outline.reveal(id)
    }
}

/// Browses and arranges a design's library. Double-clicking a document opens
/// it: a Markdown document in LAD, others in the app the system opens their
/// kind of file with. Its search field lists the items a name finds.
struct ProjectLibraryView: View {
    let state: AppState
    let outline: ProjectLibraryOutlineController

    var body: some View {
        let search = outline.search
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Library").font(.headline).fixedSize()
                    Text(state.projectDisplayName).font(.caption).foregroundStyle(Palette.muted).lineLimit(1)
                }
                Spacer(minLength: 0)
                ProjectLibrarySearchField(search: search, outline: outline)
                Button { outline.addDocuments() } label: { Image(systemName: "plus") }
                    .buttonStyle(.plain).foregroundStyle(Palette.muted)
                    .help("Add documents").accessibilityLabel("Add Documents")
                Button { outline.newFolder() } label: { Image(systemName: "folder.badge.plus") }
                    .buttonStyle(.plain).foregroundStyle(Palette.muted)
                    .help("New folder").accessibilityLabel("New Folder")
            }.padding(16)
            Divider()
            ProjectLibraryOutline(state: state, library: state.library, expandedFolderIDs: state.libraryExpandedFolderIDs,
                                  query: search.query, controller: outline)
                .overlay {
                    if state.library.isEmpty {
                        ContentUnavailableView("No documents", systemImage: "books.vertical").allowsHitTesting(false)
                    } else if let text = ProjectLibraryOutlineContents.searchText(search.query),
                              !ProjectLibraryOutlineContents.finds(text, in: state.library) {
                        ContentUnavailableView.search(text: text).allowsHitTesting(false)
                    }
                }
        }
        .frame(minWidth: 460, minHeight: 280)
        .background(Palette.background)
        .accessibilityLabel("Library")
    }
}

/// The library pane's search. It is transient, never saved with the design,
/// and ends when the pane hides.
@MainActor @Observable
final class ProjectLibrarySearch {
    var query = ""
    /// Requests to focus the search field, handled once each.
    private(set) var focusRequest = 0

    func focus() { focusRequest &+= 1 }
}

/// The pane's search field, in the look of LAD's other search fields. Return
/// and Down Arrow move to the found items; Escape clears the search, and
/// with nothing to clear returns to the list.
private struct ProjectLibrarySearchField: View {
    @Bindable var search: ProjectLibrarySearch
    let outline: ProjectLibraryOutlineController
    @FocusState private var focused: Bool

    static let width: CGFloat = 200

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(Palette.muted)
            TextField("Search", text: $search.query)
                .textFieldStyle(.plain).font(.system(size: 12))
                .focused($focused)
                .onSubmit { outline.focusList(selectingFound: true) }
                .onKeyPress(.downArrow) {
                    outline.focusList(selectingFound: true)
                    return .handled
                }
                .onExitCommand {
                    if search.query.isEmpty { outline.focusList(selectingFound: false) } else { search.query = "" }
                }
                .accessibilityLabel("Search library")
            if !search.query.isEmpty {
                Button { search.query = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 11))
                }
                .buttonStyle(.plain).foregroundStyle(Palette.muted)
                .help("Clear search").accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .frame(width: Self.width)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Palette.line, lineWidth: 1) }
        .tint(Palette.accent)
        .task(id: search.focusRequest) {
            guard search.focusRequest > 0 else { return }
            await Task.yield()
            if !Task.isCancelled { focused = true }
        }
    }
}

/// The library documents an agent added during a request, at the bottom of
/// its response. Each reveals its document in the library pane.
struct ProjectLibraryResponseDocuments: View {
    let library: ProjectLibrary
    let ids: [UUID]
    /// What the conversation's search found in their names, by document.
    var nameHighlights: [UUID: ConversationSearchHighlights] = [:]
    let onReveal: (UUID) -> Void

    var body: some View {
        let documents = library.documents(ids)
        if !documents.isEmpty {
            VStack(spacing: 4) {
                ForEach(documents) { document in
                    let shape = RoundedRectangle(cornerRadius: 8)
                    Button { onReveal(document.id) } label: {
                        HStack(spacing: 8) {
                            Image(nsImage: ProjectLibraryIcon.image(for: document)).resizable().frame(width: 16, height: 16)
                            ConversationSearchTitle(document.name, highlights: nameHighlights[document.id])
                                .font(.system(size: 12, weight: .medium)).foregroundStyle(Color(white: 0.93))
                                .lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .background(Color.white.opacity(0.03), in: shape)
                        .overlay(shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
                        .contentShape(shape)
                    }
                    .buttonStyle(.plain)
                    .help(library.path(of: document.id) ?? document.name)
                    .accessibilityLabel(document.name)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Library documents")
        }
    }
}

/// The system's icon for a library item's kind of file.
enum ProjectLibraryIcon {
    @MainActor
    static func image(for item: ProjectLibraryItem) -> NSImage {
        let icon = item.isFolder ? NSWorkspace.shared.icon(for: .folder)
            : NSWorkspace.shared.icon(for: UTType(filenameExtension: (item.name as NSString).pathExtension) ?? .data)
        // The system may share its icon images; size a copy.
        let image = icon.copy() as? NSImage ?? icon
        image.size = NSSize(width: 16, height: 16)
        return image
    }
}

/// Connects the pane's header buttons and search field with its outline.
@MainActor
final class ProjectLibraryOutlineController {
    weak var coordinator: ProjectLibraryOutline.Coordinator?
    /// Shows a document LAD opens itself.
    var onView: ((UUID, AppState) -> Void)?
    /// The search of the pane's current showing.
    fileprivate(set) var search = ProjectLibrarySearch()
    /// A document to reveal once the outline lists it.
    private var pendingReveal: UUID?

    func addDocuments() { coordinator?.addDocuments(to: coordinator?.selectedFolder()) }
    func newFolder() { coordinator?.newFolder(in: coordinator?.selectedFolder()) }

    /// Gives the list the keyboard, highlighting the first found item when
    /// `selectingFound` and nothing is highlighted.
    func focusList(selectingFound: Bool) { coordinator?.focusList(selectingFound: selectingFound) }

    func reveal(_ id: UUID) {
        pendingReveal = id
        revealPending()
    }

    /// Reveals a waiting document when the outline has it.
    fileprivate func revealPending() {
        guard let id = pendingReveal, let coordinator, coordinator.lists(id) else { return }
        pendingReveal = nil
        coordinator.reveal(id)
    }
}

/// Return, Enter or Command-Down Arrow opens the highlighted documents, or
/// opens or closes a highlighted folder; Delete deletes. Command-O stays the
/// app's Open Design. Command-F searches the library, before the app's Find
/// menu, which finds in the conversation.
final class ProjectLibraryOutlineView: NSOutlineView {
    var onOpen: (() -> Void)?
    var onDelete: (() -> Void)?
    var onFind: (() -> Void)?
    /// A folder about to close, and whether the open folders inside it close
    /// too, as Option makes them; otherwise they open again with it.
    var onCollapse: ((_ item: Any?, _ withFolders: Bool) -> Void)?

    /// The list, not the search field above it, has the keyboard when its
    /// pane shows again.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.initialFirstResponder = self
    }

    /// Clicking, the keyboard and Option all close folders here.
    override func collapseItem(_ item: Any?, collapseChildren: Bool) {
        onCollapse?(item, collapseChildren)
        super.collapseItem(item, collapseChildren: collapseChildren)
    }

    private func handle(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function])
        let key = event.charactersIgnoringModifiers ?? ""
        if modifiers.isEmpty, key == "\r" || key == "\u{3}" { onOpen?(); return true }
        if modifiers == .command, key == String(UnicodeScalar(NSDownArrowFunctionKey)!) { onOpen?(); return true }
        if modifiers.isEmpty || modifiers == .command,
           key == "\u{7F}" || key == String(UnicodeScalar(NSDeleteFunctionKey)!) { onDelete?(); return true }
        return false
    }

    override func keyDown(with event: NSEvent) {
        if !handle(event) { super.keyDown(with: event) }
    }

    /// Command keys reach the menus before keyDown; the outline answers its
    /// own while it has focus, and Command-F wherever its pane's focus is.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "f", let window, event.window === window,
           let onFind {
            onFind()
            return true
        }
        guard window?.firstResponder === self, event.modifierFlags.contains(.command) else { return super.performKeyEquivalent(with: event) }
        return handle(event) || super.performKeyEquivalent(with: event)
    }
}

/// Selected rows use the parts tree's gold selection.
private final class ProjectLibraryRowView: NSTableRowView {
    override var isEmphasized: Bool { get { false } set {} }

    override func drawSelection(in dirtyRect: NSRect) {
        NSColor(Palette.accent).withAlphaComponent(0.13).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 5, yRadius: 5).fill()
    }
}

struct ProjectLibraryOutline: NSViewRepresentable {
    let state: AppState
    /// Read by the pane's body, so a library change updates the outline.
    let library: ProjectLibrary
    let expandedFolderIDs: Set<UUID>
    /// The search field's text; see `ProjectLibraryOutlineContents`.
    var query = ""
    let controller: ProjectLibraryOutlineController

    static let itemType = NSPasteboard.PasteboardType("studio.lad.library-item")

    func makeCoordinator() -> Coordinator { Coordinator(state: state) }

    func makeNSView(context: Context) -> NSScrollView {
        let outline = ProjectLibraryOutlineView()
        func column(_ id: String, _ title: String, width: CGFloat, minimum: CGFloat) -> NSTableColumn {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.minWidth = minimum
            outline.addTableColumn(column)
            return column
        }
        outline.outlineTableColumn = column("name", "Name", width: 260, minimum: 120)
        _ = column("modifiedAt", "Date Modified", width: 150, minimum: 90)
        _ = column("addedBy", "Added By", width: 74, minimum: 60)
        _ = column("size", "Size", width: 70, minimum: 50)
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.style = .fullWidth
        outline.rowHeight = 22
        outline.allowsMultipleSelection = true
        outline.allowsEmptySelection = true
        outline.autoresizesOutlineColumn = false
        outline.backgroundColor = NSColor(Palette.background)
        outline.registerForDraggedTypes([Self.itemType, .fileURL])
        outline.setDraggingSourceOperationMask(.move, forLocal: true)
        // Other apps receive a copy; the library keeps the item.
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.setAccessibilityLabel("Library documents")
        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.appearance = NSAppearance(named: .darkAqua)
        context.coordinator.attach(outline)
        context.coordinator.controller = controller
        controller.coordinator = context.coordinator
        context.coordinator.show(library, expanded: expandedFolderIDs, query: query)
        controller.revealPending()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.state = state
        context.coordinator.controller = controller
        controller.coordinator = context.coordinator
        context.coordinator.show(library, expanded: expandedFolderIDs, query: query)
        controller.revealPending()
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate, NSTextFieldDelegate {
        /// An outline item: AppKit keeps expansion and selection by identity.
        final class Node: NSObject {
            let id: UUID
            init(_ id: UUID) { self.id = id }
        }

        var state: AppState
        weak var controller: ProjectLibraryOutlineController?
        private weak var outline: ProjectLibraryOutlineView?
        private var library = ProjectLibrary()
        private var items = [UUID: ProjectLibraryItem]()
        /// Every folder's items in name order, and those the outline lists.
        private var allChildren = [UUID?: [ProjectLibraryItem]]()
        private var contents = ProjectLibraryOutlineContents()
        private var nodes = [UUID: Node]()
        /// The folders the design keeps open, including those inside a
        /// closed folder.
        private var expanded = Set<UUID>()
        /// The search field's text, and the folders open during its search,
        /// which the design does not keep.
        private var query = ""
        private var searchExpanded = Set<UUID>()
        /// Reloading collapses and reopens folders without the user.
        private var isReloading = false
        /// The item being renamed, and a change that waits for it.
        private var renamingID: UUID?
        private var waiting: (library: ProjectLibrary, expanded: Set<UUID>, query: String)?

        init(state: AppState) { self.state = state }

        func attach(_ outline: ProjectLibraryOutlineView) {
            self.outline = outline
            outline.dataSource = self
            outline.delegate = self
            outline.target = self
            outline.doubleAction = #selector(openClicked)
            let menu = NSMenu()
            menu.delegate = self
            outline.menu = menu
            outline.onOpen = { [weak self] in self?.openSelection() }
            outline.onDelete = { [weak self] in self?.confirmRemoval(self?.selectedIDs() ?? []) }
            outline.onFind = { [weak self] in self?.controller?.search.focus() }
            outline.onCollapse = { [weak self] item, withFolders in self?.collapsing(item, withFolders: withFolders) }
        }

        // MARK: Contents

        func show(_ library: ProjectLibrary, expanded: Set<UUID>, query: String) {
            guard library != self.library || expanded != self.expanded || query != self.query else { return }
            guard renamingID == nil else { waiting = (library, expanded, query); return }
            let selected = selectedIDs()
            let searchChanged = ProjectLibraryOutlineContents.searchText(query) != ProjectLibraryOutlineContents.searchText(self.query)
            let libraryChanged = library != self.library
            self.library = library
            self.expanded = expanded
            self.query = query
            if libraryChanged {
                items = Dictionary(uniqueKeysWithValues: library.items.map { ($0.id, $0) })
                nodes = nodes.filter { items[$0.key] != nil }
                // Each level lists its folders and documents together in name order, as Finder does.
                allChildren = library.childrenByFolder()
            }
            if libraryChanged || searchChanged {
                let opened = contents.openedFolderIDs
                contents = ProjectLibraryOutlineContents(children: allChildren, query: query)
                // A search opens the folders around what it finds. A library
                // change during it keeps the others as the user left them.
                searchExpanded = searchChanged ? contents.openedFolderIDs
                    : searchExpanded.filter(contents.lists).union(contents.openedFolderIDs.subtracting(opened))
            }
            reload(selected: selected)
        }

        /// Shows the design's library as it is now.
        private func refresh() {
            show(state.library, expanded: state.libraryExpandedFolderIDs, query: controller?.search.query ?? query)
        }

        /// The folders left open: the design's, or during a search its own.
        private var openFolderIDs: Set<UUID> { contents.isSearch ? searchExpanded : expanded }

        private func reload(selected: [UUID]) {
            guard let outline else { return }
            isReloading = true
            outline.reloadData()
            // The outline keeps its items' expansion; the open folders replace it.
            for node in nodes.values where outline.isItemExpanded(node) && !isOpen(node.id) {
                outline.collapseItem(node, collapseChildren: true)
            }
            // Parents first, so each folder is in the outline when expanded.
            for id in openFolderIDs.filter(isOpen).sorted(by: { depth($0) < depth($1) }) {
                outline.expandItem(node(id))
            }
            isReloading = false
            select(selected)
        }

        /// Whether a folder shows open: it is listed, and it and every folder
        /// around it are open.
        private func isOpen(_ id: UUID) -> Bool {
            guard items[id]?.isFolder == true, contents.lists(id), openFolderIDs.contains(id) else { return false }
            return items[id]?.parentID.map(isOpen) ?? true
        }

        func outlineViewItemDidExpand(_ notification: Notification) {
            guard !isReloading, let id = (notification.userInfo?["NSObject"] as? Node)?.id else { return }
            if contents.isSearch {
                searchExpanded.insert(id)
            } else {
                expanded.insert(id)
                state.setLibraryFolderExpanded(id, isExpanded: true)
            }
            // Folders left open inside it open with it.
            for child in contents.children[id] ?? [] where openFolderIDs.contains(child.id) { outline?.expandItem(node(child.id)) }
        }

        /// The outline reports the open folders inside a closing folder as
        /// closing too, though it opens them again with it, so closing is
        /// recorded as it starts.
        private func collapsing(_ item: Any?, withFolders: Bool) {
            guard !isReloading, let node = item as? Node, outline?.isItemExpanded(node) == true else { return }
            let closing = withFolders ? library.subtree(of: node.id) : [node.id]
            guard !contents.isSearch else { searchExpanded.subtract(closing); return }
            for id in closing where expanded.remove(id) != nil {
                state.setLibraryFolderExpanded(id, isExpanded: false)
            }
        }

        private func depth(_ id: UUID) -> Int {
            var depth = 0, next = items[id]?.parentID
            while let current = next { depth += 1; next = items[current]?.parentID }
            return depth
        }

        private func node(_ id: UUID) -> Node {
            if let node = nodes[id] { return node }
            let node = Node(id)
            nodes[id] = node
            return node
        }

        private func entry(_ object: Any?) -> ProjectLibraryItem? { (object as? Node).flatMap { items[$0.id] } }

        private static func contributor(_ contributor: ProjectLibraryContributor) -> String {
            switch contributor {
            case .user: "User"
            case .agent: "Agent"
            case .lad: "LAD"
            }
        }

        // MARK: Selection

        func selectedIDs() -> [UUID] {
            guard let outline else { return [] }
            return outline.selectedRowIndexes.compactMap { (outline.item(atRow: $0) as? Node)?.id }
        }

        /// The items a context menu acts on: the clicked item, with the rest of
        /// the selection when it is selected.
        private func clickedIDs() -> [UUID] {
            guard let outline, outline.clickedRow >= 0, let clicked = outline.item(atRow: outline.clickedRow) as? Node else { return [] }
            return outline.isRowSelected(outline.clickedRow) ? selectedIDs() : [clicked.id]
        }

        /// The folder that new documents and folders go in: the selected
        /// folder, or the selected document's folder.
        func selectedFolder() -> UUID? {
            let selected = selectedIDs()
            guard selected.count == 1, let item = items[selected[0]] else { return nil }
            return item.isFolder ? item.id : item.parentID
        }

        private func select(_ ids: [UUID]) {
            guard let outline else { return }
            let rows = IndexSet(ids.compactMap { id in
                let row = nodes[id].map { outline.row(forItem: $0) } ?? -1
                return row >= 0 ? row : nil
            })
            outline.selectRowIndexes(rows, byExtendingSelection: false)
            updateSelectionColors()
        }

        func lists(_ id: UUID) -> Bool { items[id] != nil }

        func reveal(_ id: UUID) {
            // A search that hides the item ends, so the outline lists it.
            if items[id] != nil, !contents.lists(id) {
                controller?.search.query = ""
                refresh()
            }
            var ancestors = [UUID](), next = items[id]?.parentID
            while let current = next { ancestors.insert(current, at: 0); next = items[current]?.parentID }
            // The outline loads its rows lazily; a folder it has not loaded
            // yet cannot expand.
            _ = outline?.numberOfRows
            for folder in ancestors { outline?.expandItem(node(folder)) }
            select([id])
            if let row = nodes[id].map({ outline?.row(forItem: $0) ?? -1 }), row >= 0 { outline?.scrollRowToVisible(row) }
            if let outline, let window = outline.window { window.makeFirstResponder(outline) }
        }

        func focusList(selectingFound: Bool) {
            guard let outline else { return }
            if selectingFound, outline.selectedRowIndexes.isEmpty, outline.numberOfRows > 0 {
                // Folders around a found item come before it.
                let row = (0..<outline.numberOfRows).first { row in
                    (outline.item(atRow: row) as? Node).map { contents.foundIDs.contains($0.id) } ?? false
                } ?? 0
                outline.selectRowIndexes([row], byExtendingSelection: false)
                outline.scrollRowToVisible(row)
            }
            outline.window?.makeFirstResponder(outline)
        }

        func outlineViewSelectionDidChange(_ notification: Notification) { updateSelectionColors() }

        private func updateSelectionColors() {
            guard let outline else { return }
            outline.enumerateAvailableRowViews { rowView, row in
                let selected = outline.isRowSelected(row)
                (rowView.view(atColumn: 0) as? NSTableCellView)?.textField?.textColor =
                    selected ? NSColor(Palette.accent) : NSColor.white.withAlphaComponent(0.86)
            }
        }

        // MARK: Data source

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            contents.children[(item as? Node)?.id]?.count ?? 0
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            node(contents.children[(item as? Node)?.id]![index].id)
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { entry(item)?.isFolder == true }

        // MARK: Cells

        func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { ProjectLibraryRowView() }

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let tableColumn, let entry = entry(item) else { return nil }
            let identifier = tableColumn.identifier
            let cell = outlineView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView ?? makeCell(identifier)
            let text = cell.textField!
            switch identifier.rawValue {
            case "name":
                text.stringValue = entry.name
                text.textColor = outlineView.isRowSelected(outlineView.row(forItem: item))
                    ? NSColor(Palette.accent) : NSColor.white.withAlphaComponent(0.86)
                cell.imageView?.image = ProjectLibraryIcon.image(for: entry)
            case "modifiedAt": text.stringValue = entry.modifiedAt.formatted(date: .abbreviated, time: .shortened)
            case "addedBy": text.stringValue = Self.contributor(entry.addedBy)
            default: text.stringValue = entry.isFolder ? "--" : ByteCountFormatter.string(fromByteCount: Int64(entry.byteCount), countStyle: .file)
            }
            return cell
        }

        private func makeCell(_ identifier: NSUserInterfaceItemIdentifier) -> NSTableCellView {
            let cell = NSTableCellView()
            cell.identifier = identifier
            let text = NSTextField(labelWithString: "")
            text.translatesAutoresizingMaskIntoConstraints = false
            text.lineBreakMode = identifier.rawValue == "name" ? .byTruncatingMiddle : .byTruncatingTail
            text.font = .systemFont(ofSize: identifier.rawValue == "name" ? 12 : 11)
            text.textColor = NSColor(Palette.muted)
            cell.addSubview(text)
            cell.textField = text
            var leading = text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2)
            if identifier.rawValue == "name" {
                text.delegate = self
                let image = NSImageView()
                image.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(image)
                cell.imageView = image
                NSLayoutConstraint.activate([
                    image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    image.widthAnchor.constraint(equalToConstant: 16), image.heightAnchor.constraint(equalToConstant: 16)
                ])
                leading = text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 5)
            }
            NSLayoutConstraint.activate([leading, text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                                         text.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
            return cell
        }

        // MARK: Opening

        @objc private func openClicked() {
            guard let outline, outline.clickedRow >= 0, let item = entry(outline.item(atRow: outline.clickedRow)) else { return }
            if item.isFolder {
                let node = node(item.id)
                if outline.isItemExpanded(node) { outline.collapseItem(node) } else { outline.expandItem(node) }
            } else { open([item.id]) }
        }

        /// Opens the highlighted documents, or opens or closes a highlighted folder.
        private func openSelection() {
            let selected = selectedIDs()
            if selected.count == 1, let folder = items[selected[0]], folder.isFolder, let outline {
                let node = node(folder.id)
                if outline.isItemExpanded(node) { outline.collapseItem(node) } else { outline.expandItem(node) }
                return
            }
            open(selected)
        }

        /// Opens documents, each a Markdown document in LAD unless an app is chosen.
        private func open(_ ids: [UUID], with application: URL? = nil) {
            for id in ids where items[id]?.isFolder == false {
                if application == nil, let name = items[id]?.name, ProjectLibraryViewers.shows(name) {
                    controller?.onView?(id, state)
                    continue
                }
                Task { [weak self] in
                    guard let self else { return }
                    do { try await self.state.openLibraryDocument(id, with: application) }
                    catch { self.present(message: "The document couldn't be opened.", detail: error.localizedDescription) }
                }
            }
        }

        private func openWithMenu(_ ids: [UUID]) -> NSMenu {
            let menu = NSMenu()
            for choice in ProjectLibraryOpenWith.choices(forDocumentsNamed: ids.compactMap { items[$0]?.name }) {
                switch choice {
                case .application(let application):
                    let item = ProjectLibraryMenuAction.item(application.title) { [weak self] in self?.open(ids, with: application.url) }
                    item.image = application.icon
                    menu.addItem(item)
                case .separator:
                    menu.addItem(.separator())
                case .other:
                    menu.addItem(ProjectLibraryMenuAction.item("Other…") { [weak self] in
                        guard let self else { return }
                        ProjectLibraryOpenWith.chooseApplication(in: self.outline?.window) { [weak self] in self?.open(ids, with: $0) }
                    })
                }
            }
            return menu
        }

        // MARK: Editing

        func addDocuments(to folderID: UUID?) {
            let panel = NSOpenPanel()
            panel.canChooseFiles = true
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = true
            panel.prompt = "Add"
            panel.allowedContentTypes = ProjectLibraryPolicy.documentExtensions.sorted().compactMap { UTType(filenameExtension: $0) }
            let add = { [weak self, weak panel] (response: NSApplication.ModalResponse) in
                guard response == .OK, let urls = panel?.urls else { return }
                self?.add(urls, to: folderID)
            }
            if let window = outline?.window { panel.beginSheetModal(for: window, completionHandler: add) }
            else { add(panel.runModal()) }
        }

        private func add(_ urls: [URL], to folderID: UUID?) {
            Task { [weak self] in
                guard let self else { return }
                let refusals = await self.state.addLibraryFiles(urls, to: folderID) { [weak self] name, remaining in
                    await self?.askToReplace(name, remaining: remaining) ?? (.stop, true)
                }
                if let folderID { self.outline?.expandItem(self.node(folderID)) }
                guard !refusals.isEmpty else { return }
                let shown = refusals.prefix(8).joined(separator: "\n")
                self.present(message: refusals.count == 1 ? "An item wasn't added to the library." : "\(refusals.count) items weren't added to the library.",
                             detail: refusals.count > 8 ? shown + "\n…" : shown)
            }
        }

        /// Finder's question when an added document has the name of another.
        private func askToReplace(_ name: String, remaining: Int) async -> (choice: AppState.LibraryNameConflictChoice, applyToAll: Bool) {
            let alert = NSAlert()
            alert.messageText = "An item named “\(name)” already exists in this location. Do you want to replace it with the one you’re adding?"
            alert.informativeText = "Replacing it will overwrite its current contents."
            alert.addButton(withTitle: "Replace")
            alert.addButton(withTitle: "Stop").keyEquivalent = "\u{1b}"
            alert.addButton(withTitle: "Keep Both")
            if remaining > 1 {
                alert.showsSuppressionButton = true
                alert.suppressionButton?.title = "Apply to All"
            }
            let response = await withCheckedContinuation { continuation in run(alert) { continuation.resume(returning: $0) } }
            let applyToAll = alert.suppressionButton?.state == .on
            switch response {
            case .alertFirstButtonReturn: return (.replace, applyToAll)
            case .alertThirdButtonReturn: return (.keepBoth, applyToAll)
            default: return (.stop, applyToAll)
            }
        }

        func newFolder(in folderID: UUID?) {
            let alert = NSAlert()
            alert.messageText = "New Folder"
            let field = NSTextField(string: state.library.availableName("New Folder", in: folderID))
            field.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
            field.placeholderString = "Name"
            alert.accessoryView = field
            alert.addButton(withTitle: "Create")
            alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = field
            run(alert) { [weak self] response in
                guard let self, response == .alertFirstButtonReturn else { return }
                let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return }
                do {
                    let id = try self.state.createLibraryFolder(named: name, in: folderID)
                    self.refresh()
                    self.reveal(id)
                } catch { self.present(message: "The folder couldn't be created.", detail: error.localizedDescription) }
            }
        }

        private func beginRename(_ id: UUID) {
            guard let outline, let item = items[id] else { return }
            reveal(id)
            let row = outline.row(forItem: node(id))
            guard row >= 0, let field = (outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView)?.textField else { return }
            renamingID = id
            field.isEditable = true
            field.isSelectable = true
            field.textColor = NSColor.white
            guard outline.window?.makeFirstResponder(field) == true else { endRename(field); return }
            let base = item.isFolder ? item.name : (item.name as NSString).deletingPathExtension
            field.currentEditor()?.selectedRange = NSRange(location: 0, length: (base as NSString).length)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.cancelOperation(_:)), let id = renamingID else { return false }
            // Escape keeps the name.
            (control as? NSTextField)?.stringValue = items[id]?.name ?? ""
            outline?.window?.makeFirstResponder(outline)
            return true
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            let id = renamingID
            endRename(field)
            guard let id, let item = items[id] else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name != item.name else { field.stringValue = item.name; return }
            do {
                try state.renameLibraryItem(id, to: name)
                refresh()
            } catch {
                field.stringValue = item.name
                present(message: "The item couldn't be renamed.", detail: error.localizedDescription)
            }
        }

        private func endRename(_ field: NSTextField) {
            field.isEditable = false
            field.isSelectable = false
            renamingID = nil
            updateSelectionColors()
            if let waiting {
                self.waiting = nil
                show(waiting.library, expanded: waiting.expanded, query: waiting.query)
            }
        }

        private func confirmRemoval(_ ids: [UUID]) {
            let targets = ids.filter { items[$0] != nil }
            guard !targets.isEmpty else { return }
            let alert = NSAlert()
            alert.messageText = targets.count == 1 ? "Delete “\(items[targets[0]]!.name)”?" : "Delete \(targets.count) items?"
            alert.informativeText = "You can’t undo this action."
            alert.addButton(withTitle: "Delete").hasDestructiveAction = true
            alert.addButton(withTitle: "Cancel")
            run(alert) { [weak self] response in
                guard response == .alertFirstButtonReturn else { return }
                self?.state.removeLibraryItems(Set(targets))
            }
        }

        private func present(message: String, detail: String) {
            let alert = NSAlert()
            alert.messageText = message
            alert.informativeText = detail
            run(alert) { _ in }
        }

        private func run(_ alert: NSAlert, completion: @escaping (NSApplication.ModalResponse) -> Void) {
            if let window = outline?.window { alert.beginSheetModal(for: window, completionHandler: completion) }
            else { completion(alert.runModal()) }
        }

        // MARK: Context menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            let targets = clickedIDs()
            let clicked = targets.count == 1 ? items[targets[0]] : nil
            let folder = clicked.map { $0.isFolder ? $0.id : $0.parentID } ?? nil
            func add(_ title: String, _ action: @escaping () -> Void) { menu.addItem(ProjectLibraryMenuAction.item(title, action)) }
            if !targets.isEmpty, targets.allSatisfy({ items[$0]?.isFolder == false }) {
                add("Open") { [weak self] in self?.open(targets) }
                let openWith = NSMenuItem(title: "Open With", action: nil, keyEquivalent: "")
                openWith.submenu = openWithMenu(targets)
                menu.addItem(openWith)
            }
            if let clicked { add("Rename") { [weak self] in self?.beginRename(clicked.id) } }
            if !targets.isEmpty { menu.addItem(.separator()) }
            add("New Folder…") { [weak self] in self?.newFolder(in: folder) }
            add("Add Documents…") { [weak self] in self?.addDocuments(to: folder) }
            if !targets.isEmpty {
                menu.addItem(.separator())
                add("Delete…") { [weak self] in self?.confirmRemoval(targets) }
            }
        }

        // MARK: Drag and drop

        func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
            guard let node = item as? Node, renamingID == nil else { return nil }
            return ProjectLibraryFilePromise(itemID: node.id, in: library)
        }

        private func draggedIDs(_ info: NSDraggingInfo) -> [UUID]? {
            guard (info.draggingSource as? NSOutlineView) === outline else { return nil }
            return info.draggingPasteboard.pasteboardItems?.compactMap {
                $0.string(forType: ProjectLibraryOutline.itemType).flatMap(UUID.init(uuidString:))
            }
        }

        private func droppedFiles(_ info: NSDraggingInfo) -> [URL] {
            info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        }

        /// Items drop into a folder, or onto the top level; dropping on a
        /// document drops into its folder.
        func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?,
                         proposedChildIndex index: Int) -> NSDragOperation {
            var folder = (item as? Node)?.id
            if let id = folder, items[id]?.isFolder == false { folder = items[id]?.parentID }
            outlineView.setDropItem(folder.map(node), dropChildIndex: NSOutlineViewDropOnItemIndex)
            if let ids = draggedIDs(info) {
                guard !ids.isEmpty, ids.contains(where: { items[$0]?.parentID != folder }),
                      !ids.contains(where: { id in folder.map { library.subtree(of: id).contains($0) } ?? false }) else { return [] }
                return .move
            }
            return droppedFiles(info).isEmpty ? [] : .copy
        }

        func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
            let folder = (item as? Node)?.id
            if let ids = draggedIDs(info) {
                do {
                    try state.moveLibraryItems(ids, to: folder)
                    refresh()
                    if let folder { outlineView.expandItem(node(folder)) }
                    select(ids)
                } catch { present(message: "The items couldn't be moved.", detail: error.localizedDescription) }
                return true
            }
            let files = droppedFiles(info)
            guard !files.isEmpty else { return false }
            add(files, to: folder)
            return true
        }
    }
}

/// Open With's choices: the apps LAD may open documents with, the default
/// first, and Other… to choose any app, which LAD checks too.
@MainActor
enum ProjectLibraryOpenWith {
    struct Application {
        let url: URL
        let name: String
        let icon: NSImage
        let isDefault: Bool

        var title: String { isDefault ? "\(name) (default)" : name }
    }

    enum Choice {
        case application(Application)
        case separator
        case other
    }

    static func choices(forDocumentsNamed names: [String]) -> [Choice] {
        let found = ProjectLibraryHandler.applications(forDocumentsNamed: names)
        var choices = [Choice]()
        for url in found.applications {
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            icon.size = NSSize(width: 16, height: 16)
            let isDefault = url == found.defaultApplication
            choices.append(.application(Application(url: url, name: FileManager.default.displayName(atPath: url.path), icon: icon,
                                                    isDefault: isDefault)))
            if isDefault, found.applications.count > 1 { choices.append(.separator) }
        }
        if !found.applications.isEmpty { choices.append(.separator) }
        return choices + [.other]
    }

    /// Asks for any app, on `window` when there is one.
    static func chooseApplication(in window: NSWindow?, then open: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        let chosen = { [weak panel] (response: NSApplication.ModalResponse) in
            guard response == .OK, let application = panel?.url else { return }
            open(application)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: chosen) }
        else { chosen(panel.runModal()) }
    }
}

/// A context menu item's action.
@MainActor
private final class ProjectLibraryMenuAction: NSObject {
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func run() { action() }

    /// A menu item that keeps its action alive.
    static func item(_ title: String, _ action: @escaping () -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(run), keyEquivalent: "")
        let target = ProjectLibraryMenuAction(action)
        item.target = target
        item.representedObject = target
        return item
    }
}
