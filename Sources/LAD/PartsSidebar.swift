import AppKit
import SwiftUI

struct PartsSidebar: View {
    let state: AppState
    @State private var folderParentID: String?
    @State private var editedName = ""
    @State private var showingNameEditor = false
    @State private var renamingNodeID: String?
    @State private var renamingRevisionID: UUID?
    @State private var renameText = ""
    @State private var partDrop = PartDropState()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "cube").foregroundStyle(Palette.muted)
                Text("Parts").font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 0)
                if let mesh = state.mesh {
                    Text(mesh.solids.formatted()).font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Palette.muted)
                        .help("\(mesh.solids) parts")
                }
                Button { newFolder(parentID: nil) } label: {
                    PartGroupIcon(showsAddBadge: true).frame(width: 16, height: 16)
                }
                .buttonStyle(.plain).foregroundStyle(Palette.muted)
                .help("New folder").accessibilityLabel("New folder")
            }
            .padding(.horizontal, 15).padding(.vertical, 19)
            .contentShape(Rectangle())
            .contextMenu {
                PartActionsMenu(state: state, onNewFolder: newFolder, onRename: rename)
            }
            Rectangle().fill(Palette.line).frame(height: 1)
            ScrollView {
                // Each root can contain a complete expanded assembly. Lazy
                // height estimates for these subtrees change during selection
                // updates and move the scroll position.
                VStack(alignment: .leading, spacing: 3) {
                    let collapsed = state.collapsedPartFolderIDs
                    ForEach(state.partTree) { node in
                        PartTreeItem(node: node, state: state, collapsedFolderIDs: collapsed, partDrop: partDrop,
                                     renamingNodeID: $renamingNodeID, renameText: $renameText, onFinishRename: finishRename,
                                     onNewFolder: newFolder, onRename: rename)
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(PartsScrollAnchor(state: state).allowsHitTesting(false))
                .background(PartDropContentAnchor(drop: partDrop))
                .coordinateSpace(name: PartDropState.contentSpace)
            }
            .background { PartDropHighlightView(drop: partDrop, target: .root).padding(3) }
            .contextMenu {
                PartActionsMenu(state: state, onNewFolder: newFolder, onRename: rename)
            }
        }
        // Parts dropped outside every folder, including on the header, move
        // to the top level.
        .background { PartDropDestination(state: state, drop: partDrop) }
        .background(Palette.panel)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Parts")
        .onChange(of: state.selectedRevisionID) { _, _ in finishRename(true) }
        .alert("New Folder", isPresented: $showingNameEditor) {
            TextField("Name", text: $editedName)
            Button("Create") { saveName() }
                .disabled(editedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        }
    }

    private func newFolder(parentID: String?) {
        finishRename(false)
        folderParentID = parentID
        editedName = "New Folder"
        showingNameEditor = true
    }

    private func rename(_ node: PartNode) {
        finishRename(false)
        renamingRevisionID = state.selectedRevisionID
        renameText = node.name
        renamingNodeID = node.id
    }

    private func finishRename(_ cancelled: Bool) {
        guard let id = renamingNodeID else { return }
        renamingNodeID = nil
        let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cancelled, renamingRevisionID == state.selectedRevisionID, !name.isEmpty,
              let node = state.partTree.flatMap(\.flattened).first(where: { $0.id == id }),
              name != node.name else { return }
        state.renamePartNode(id, to: name)
    }

    private func saveName() {
        let name = editedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        state.createPartFolder(named: name, parentID: folderParentID)
    }
}

private struct PartTreeItem: View {
    /// The width macOS gives a folder row's disclosure chevron. A part row
    /// starts after it, so its icon lines up with its sibling folders' icons.
    private static let disclosureWidth: CGFloat = 11.5
    /// How far short of a folder's trailing edge macOS ends its row. The row
    /// extends over it, so folder and part rows end together and their eye
    /// buttons share a column.
    private static let disclosureTrailingInset: CGFloat = 4
    /// How far a folder's contents sit to the right of the folder.
    private static let indent: CGFloat = 8
    /// The center of a folder row's chevron, where its guide line runs.
    private static let guideX: CGFloat = 3
    /// The space after an expanded folder's last row.
    private static let groupGap: CGFloat = 6

    let node: PartNode
    let state: AppState
    /// Read once by the tree rather than once per folder row.
    let collapsedFolderIDs: Set<String>
    let partDrop: PartDropState
    @Binding var renamingNodeID: String?
    @Binding var renameText: String
    let onFinishRename: (Bool) -> Void
    let onNewFolder: (String?) -> Void
    let onRename: (PartNode) -> Void
    /// Every descendant body, computed once per row instead of on each use.
    private let solids: Set<Int>
    @State private var showingMaterialPicker = false
    @State private var materialRevisionID: UUID?
    @State private var materialProjectID: UUID?
    @FocusState private var renameFocused: Bool

    init(node: PartNode, state: AppState, collapsedFolderIDs: Set<String>, partDrop: PartDropState,
         renamingNodeID: Binding<String?>, renameText: Binding<String>, onFinishRename: @escaping (Bool) -> Void,
         onNewFolder: @escaping (String?) -> Void, onRename: @escaping (PartNode) -> Void) {
        self.node = node
        self.state = state
        self.collapsedFolderIDs = collapsedFolderIDs
        self.partDrop = partDrop
        _renamingNodeID = renamingNodeID
        _renameText = renameText
        self.onFinishRename = onFinishRename
        self.onNewFolder = onNewFolder
        self.onRename = onRename
        solids = node.allSolidIndices
    }

    /// A demonstration scripting visibility shows its hidden parts, read-only.
    private var hiddenCount: Int { solids.intersection(state.scriptedHiddenSolids ?? state.hiddenSolids).count }
    private var selection: PartSelectionPresentation {
        PartSelectionPresentation(solidIndices: solids, selectedSolids: state.selectedSolids,
                                  featureSelectedSolids: state.featureSelectedSolids,
                                  explicitlySelected: state.selectedPartNodeIDs.contains(node.id))
    }
    private var isGroup: Bool { node.isGroup }
    private var allHidden: Bool { !solids.isEmpty && hiddenCount == solids.count }
    private var partiallyHidden: Bool { hiddenCount > 0 && hiddenCount < solids.count }

    var body: some View {
        Group {
            if node.isGroup {
                DisclosureGroup(isExpanded: Binding(
                    get: { !collapsedFolderIDs.contains(node.id) },
                    set: { expanded in
                        onFinishRename(false)
                        state.setPartFolderExpanded(node.id, isExpanded: expanded)
                    }
                )) {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(node.children ?? []) { child in
                            PartTreeItem(node: child, state: state, collapsedFolderIDs: collapsedFolderIDs,
                                         partDrop: partDrop, renamingNodeID: $renamingNodeID,
                                         renameText: $renameText, onFinishRename: onFinishRename,
                                         onNewFolder: onNewFolder, onRename: onRename)
                        }
                    }
                    .padding(.leading, Self.indent)
                    // A line down from the folder's chevron spans its contents.
                    .background(alignment: .leading) {
                        Rectangle().fill(Palette.line).frame(width: 1).padding(.leading, Self.guideX - 0.5)
                    }
                    .padding(.top, 3)
                    .padding(.bottom, node.children?.isEmpty == false ? Self.groupGap : 0)
                } label: {
                    row.padding(.trailing, -Self.disclosureTrailingInset)
                }
                .tint(Palette.muted)
                // The folder's complete area, including its parts, receives
                // drops; nested folders are more specific destinations.
                .background { PartDropHighlightView(drop: partDrop, target: .folder(node.id)) }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PartDropState.contentSpace)) } action: {
                    partDrop.folderFrames[node.id] = $0
                }
            } else {
                row.padding(.leading, Self.disclosureWidth)
            }
        }
        .contextMenu {
            PartActionsMenu(state: state, node: node, onNewFolder: onNewFolder, onRename: onRename,
                            onColor: { _ in
                                onFinishRename(false)
                                state.beginPartColorEdit(for: node.id)
                            },
                            onMaterial: { _ in
                                onFinishRename(false)
                                materialRevisionID = state.selectedRevisionID
                                materialProjectID = state.projectEditingID
                                showingMaterialPicker = true
                            })
        }
        .onChange(of: state.selectedRevisionID) { _, _ in closeEditors() }
        .onChange(of: state.projectEditingID) { _, _ in closeEditors() }
        .onChange(of: state.selectedSolids) { _, _ in closeEditors() }
        .onChange(of: state.featureSelectedSolids) { _, _ in closeEditors() }
    }

    /// The color editor closes with its version, and the selection does not
    /// change while it is open.
    private func closeEditors() {
        showingMaterialPicker = false
    }

    private var row: some View {
        HStack(spacing: 2) {
            if isRenaming {
                HStack(spacing: 7) {
                    partIcon
                    TextField("Name", text: $renameText)
                        .font(.system(size: 11, weight: isGroup ? .medium : .regular))
                        .textFieldStyle(.plain)
                        .focused($renameFocused)
                        .accessibilityLabel("Rename \(node.name)")
                        .onSubmit { if isRenaming { onFinishRename(false) } }
                        .onExitCommand { if isRenaming { onFinishRename(true) } }
                        .onChange(of: renameFocused) { _, focused in
                            if !focused, isRenaming { onFinishRename(false) }
                        }
                        .task {
                            await Task.yield()
                            if !Task.isCancelled, isRenaming { renameFocused = true }
                        }
                        .onDisappear { if isRenaming { onFinishRename(false) } }
                    partCount
                }
                .padding(.leading, 5).padding(.vertical, 7)
            } else {
                Button {
                    onFinishRename(false)
                    let modifiers = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
                    state.togglePartNode(node.id, extendingRange: modifiers.contains(.shift))
                } label: {
                    HStack(spacing: 7) {
                        partIcon
                        Text(node.name).font(.system(size: 11, weight: isGroup ? .medium : .regular))
                            .lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(selection.isSelected ? Palette.accent : Color.white.opacity(allHidden ? 0.42 : 0.86))
                        Spacer(minLength: 2)
                        partCount
                    }
                    .padding(.leading, 5).padding(.vertical, 7)
                    .contentShape(Rectangle())
                    // The label owns the draggable area inside the plain button.
                    .onDrag {
                        onFinishRename(false)
                        let ids = state.selectedPartNodeIDs.contains(node.id) ? state.selectedPartNodeIDs : [node.id]
                        return PartTreeDrag.provider(for: PartTreeDrag.Session(
                            projectSessionID: state.projectEditingID, revisionID: state.selectedRevisionID, nodeIDs: ids))
                    }
                }
                .buttonStyle(.plain)
                .help(node.name)
                .accessibilityLabel(node.name)
                .accessibilityAddTraits(selection.isSelected ? .isSelected : [])
                .accessibilityValue(selection.isPartial ? "Partially selected" : selection.isFull ? "Selected" : "")
            }

            Button { onFinishRename(false); state.togglePartVisibility(solids) } label: {
                Image(systemName: allHidden ? "eye.slash" : "eye")
                    .font(.system(size: 11))
                    .foregroundStyle(allHidden ? Palette.muted.opacity(0.6) : Palette.muted)
                    .overlay(alignment: .bottomTrailing) {
                        if partiallyHidden {
                            Image(systemName: "minus.circle.fill").font(.system(size: 7))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(Palette.panel, Palette.accent)
                                .offset(x: 3, y: 3)
                        }
                    }
                    .frame(width: 25, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(solids.isEmpty || state.scriptedHiddenSolids != nil)
            .help(visibilityHelp)
            .accessibilityLabel(hiddenCount > 0 ? "Show \(node.name)" : "Hide \(node.name)")
            .accessibilityValue(allHidden ? "Hidden" : partiallyHidden ? "Some parts hidden" : "Visible")
        }
        .background(selection.isSelected ? Palette.accent.opacity(selection.isFull ? 0.13 : 0.07) : .clear,
                    in: RoundedRectangle(cornerRadius: 5))
        .background {
            PersistentPopoverAnchor(presentation: state.partColorEditor.flatMap { $0.nodeID == node.id ? $0.id : nil },
                                    arrowEdge: .maxX, onClose: { state.endPartColorEdit($0) }) { colorPicker }
        }
        .background {
            Color.clear.popover(isPresented: $showingMaterialPicker, arrowEdge: .trailing) { materialPicker }
        }
    }

    private var materialPicker: some View {
        PartMaterialPicker(assignment: state.partMaterial(for: node.id), designMaterials: state.designMaterials,
                           library: .shared,
                           onApply: { material in
                               if materialRevisionID == state.selectedRevisionID, materialProjectID == state.projectEditingID {
                                   state.setPartMaterial(material, for: node.id)
                               }
                               showingMaterialPicker = false
                           }, onCancel: { showingMaterialPicker = false })
    }

    @ViewBuilder private var colorPicker: some View {
        if let editor = state.partColorEditor {
            PartColorPicker(selection: editor.selection, recentColors: state.recentPartColors,
                            onPreview: { state.previewPartColor($0, editor: editor.id) },
                            onApply: { state.applyPartColorEdit($0, editor: editor.id) },
                            onCancel: { state.endPartColorEdit(editor.id) })
        }
    }

    private var isRenaming: Bool { renamingNodeID == node.id }

    private var partIcon: some View {
        Group {
            if isGroup {
                PartGroupIcon().frame(width: 15, height: 15)
            } else {
                Image(systemName: "cube").font(.system(size: 12))
            }
        }
            .frame(width: 15)
            .foregroundStyle(selection.isSelected ? Palette.accent : Palette.muted)
            .overlay(alignment: .bottomTrailing) {
                if selection.isPartial {
                    Image(systemName: "minus.circle.fill").font(.system(size: 7))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(Palette.panel, Palette.accent)
                        .offset(x: 3, y: 3)
                }
            }
    }

    @ViewBuilder
    private var partCount: some View {
        if isGroup {
            Text(solids.count.formatted()).font(.system(size: 9, design: .monospaced))
                .foregroundStyle(Palette.muted)
        }
    }

    private var visibilityHelp: String {
        if partiallyHidden { return "Show all parts in \(node.name) · \(hiddenCount) of \(solids.count) hidden" }
        return "\(allHidden ? "Show" : "Hide") \(node.name)"
    }
}

private struct PartActionsMenu: View {
    let state: AppState
    var node: PartNode? = nil
    let onNewFolder: (String?) -> Void
    let onRename: (PartNode) -> Void
    var onColor: ((PartNode) -> Void)? = nil
    var onMaterial: ((PartNode) -> Void)? = nil

    var body: some View {
        Section {
            Button("Export STEP…") {
                if let node, rowTarget != nil { state.selectPartNodes([node.id]) }
                state.exportSelectedPartsSTEP()
            }
            // An unselected row exports by selecting itself.
            .disabled(!state.canExport || targetSolids.isEmpty || (rowTarget != nil && !state.allowsSelectionChanges))
        }
        Section {
            if let node, !node.allSolidIndices.isEmpty {
                Button(node.isGroup ? "Hide Folder" : "Hide Part") { state.hideParts(node.allSolidIndices) }
                    .disabled(node.allSolidIndices.isSubset(of: state.hiddenSolids))
            }
            if rowTarget == nil, !state.selectedPartSolids.isEmpty {
                Button("Hide Selected Parts") { state.hideSelectedParts() }
                    .disabled(state.selectedPartSolids.isSubset(of: state.hiddenSolids))
            }
            if !targetSolids.isEmpty {
                Button("Hide Other Parts") { state.hideParts(otherThan: targetSolids) }
                    .disabled(state.visibleSolids(excluding: targetSolids).isEmpty)
            }
            if !state.hiddenSolids.isEmpty {
                Button("Show All Parts") { state.showAllParts() }
            }
        }
        // A demonstration scripting visibility shows its own, read-only.
        .disabled(state.scriptedHiddenSolids != nil)
        if let node, let onColor {
            Section {
                Button("Color…") { onColor(node) }
                    .disabled(node.allSolidIndices.isEmpty)
                if let onMaterial {
                    Button("Material…") { onMaterial(node) }
                        .disabled(node.allSolidIndices.isEmpty)
                }
            }
        }
        Section {
            Menu("Move Selected To") {
                Button("Parts") { state.movePartNodes(state.selectedPartNodeIDs, toParent: nil) }
                ForEach(folderDestinations) { folder in
                    Button(folder.name) { state.movePartNodes(state.selectedPartNodeIDs, toParent: folder.id) }
                }
            }
            .disabled(state.selectedPartNodeIDs.isEmpty)
            Button("New Folder…") { onNewFolder(node?.isGroup == true ? node?.id : nil) }
            if let node {
                Button("Rename") { onRename(node) }
                if node.isGroup {
                    Button(node.children?.isEmpty == true ? "Remove Folder" : "Ungroup") {
                        state.ungroupPartFolder(node.id)
                    }
                }
            }
            if node == nil {
                Button("Reset Hierarchy") { state.resetPartHierarchy() }
                    .disabled(state.mesh == nil)
                    .help("Restore the design’s default folders and part names")
            }
        }
    }

    /// A row outside the selection stands for itself; a row in the
    /// selection stands for the whole selection.
    private var rowTarget: Set<Int>? {
        guard let node, node.allSolidIndices.isDisjoint(with: state.selectedPartSolids) else { return nil }
        return node.allSolidIndices
    }

    private var targetSolids: Set<Int> { rowTarget ?? state.selectedPartSolids }

    private var folderDestinations: [PartFolderDestination] {
        func folders(in nodes: [PartNode], path: [String]) -> [PartFolderDestination] {
            nodes.flatMap { node -> [PartFolderDestination] in
                guard node.isGroup, !state.selectedPartNodeIDs.contains(node.id) else { return [] }
                let names = path + [node.name]
                return [PartFolderDestination(id: node.id, name: names.joined(separator: " / "))]
                    + folders(in: node.children ?? [], path: names)
            }
        }
        return folders(in: state.partTree, path: [])
    }
}

private struct PartFolderDestination: Identifiable {
    let id: String
    let name: String
}
