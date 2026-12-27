import SwiftUI

@MainActor
final class ViewportSectionControl: ObservableObject {
    @Published var isEnabled = false
}

@MainActor
private final class WorkspaceViewportReference: ObservableObject {
    let assemblyGrabOwnerID = UUID()
    weak var view: CADSceneView?
    weak var window: NSWindow?
    private weak var cube: ViewportOrientationCube?
    @Published private(set) var gridSpacing: Double?
    @Published private(set) var marksSectionOverlaps = true

    func bindViewport(_ view: CADSceneView) {
        guard self.view !== view else { return }
        self.view?.onCameraOrientationChanged = nil
        self.view?.onGridSpacingChanged = nil
        self.view?.onSectionOverlapsChanged = nil
        self.view = view
        view.onCameraOrientationChanged = { [weak self] right, up, backward in
            self?.cube?.setOrientation(right: right, up: up, backward: backward)
        }
        view.onGridSpacingChanged = { [weak self, weak view] _ in
            // Grid rebuilding can occur during updateNSView. Publish the latest
            // drawn spacing after SwiftUI finishes that update.
            Task { @MainActor [weak self, weak view] in
                guard let self, let view, self.view === view,
                      self.gridSpacing != view.gridSpacing else { return }
                self.gridSpacing = view.gridSpacing
            }
        }
        view.onSectionOverlapsChanged = { [weak self, weak view] in
            Task { @MainActor [weak self, weak view] in
                guard let self, let view, self.view === view,
                      self.marksSectionOverlaps != view.marksSectionOverlaps else { return }
                self.marksSectionOverlaps = view.marksSectionOverlaps
            }
        }
    }

    func bindCube(_ cube: ViewportOrientationCube) {
        guard self.cube !== cube else { return }
        self.cube?.onSelectCorner = nil
        self.cube?.onSelectFace = nil
        self.cube = cube
        cube.onSelectFace = { [weak self] face in self?.view?.selectOrientationCubeFace(face) }
        cube.onSelectCorner = { [weak self] corner in self?.view?.selectOrientationCubeCorner(corner) }
        if let orientation = view?.cameraOrientation {
            cube.setOrientation(right: orientation.right, up: orientation.up, backward: orientation.backward)
        }
    }

    func unbindCube(_ cube: ViewportOrientationCube) {
        guard self.cube === cube else { return }
        cube.onSelectCorner = nil
        cube.onSelectFace = nil
        self.cube = nil
    }
}

/// A segmented picker whose control takes its size itself: the width it is
/// offered, but no less than its labels need and no more than equal segments
/// as wide as its widest. A SwiftUI segmented picker sizes its control by
/// rules that differ between macOS versions and between its first layout and
/// later ones.
private struct SegmentedChoice<Value: Hashable>: NSViewRepresentable {
    @Binding var selection: Value
    let choices: [(label: String, value: Value)]

    final class Coordinator: NSObject {
        var choice: SegmentedChoice
        /// The narrowest and widest the control draws its labels whole.
        var widths: ClosedRange<CGFloat> = 0...0

        init(_ choice: SegmentedChoice) { self.choice = choice }

        @objc func choose(_ control: NSSegmentedControl) {
            guard choice.choices.indices.contains(control.selectedSegment) else { return }
            choice.selection = choice.choices[control.selectedSegment].value
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: choices.map(\.label), trackingMode: .selectOne,
                                         target: context.coordinator, action: #selector(Coordinator.choose(_:)))
        control.segmentDistribution = .fit
        let narrowest = control.intrinsicContentSize.width
        control.segmentDistribution = .fillEqually
        context.coordinator.widths = narrowest...max(narrowest, control.intrinsicContentSize.width)
        // As the window's tint colors a SwiftUI picker's choice.
        control.selectedSegmentBezelColor = NSColor(Palette.accent)
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.choice = self
        control.selectedSegment = choices.firstIndex { $0.value == selection } ?? -1
        control.isEnabled = context.environment.isEnabled
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView control: NSSegmentedControl, context: Context) -> CGSize? {
        let widths = context.coordinator.widths
        return CGSize(width: min(max(proposal.width ?? widths.upperBound, widths.lowerBound), widths.upperBound),
                      height: control.intrinsicContentSize.height)
    }
}

private struct ViewportOrientationCubeControl: NSViewRepresentable {
    let reference: WorkspaceViewportReference

    func makeNSView(context: Context) -> ViewportOrientationCube {
        let cube = ViewportOrientationCube(frame: .zero)
        reference.bindCube(cube)
        return cube
    }

    func updateNSView(_ cube: ViewportOrientationCube, context: Context) { reference.bindCube(cube) }

    func makeCoordinator() -> WorkspaceViewportReference { reference }

    static func dismantleNSView(_ cube: ViewportOrientationCube, coordinator: WorkspaceViewportReference) {
        coordinator.unbindCube(cube)
    }
}

extension EnvironmentValues {
    /// Whether the controls that wait for a design to open look off. Most
    /// designs open at once, so they do only when one takes long.
    @Entry fileprivate(set) var looksOff = false
}

private extension View {
    /// Turns a control off while the window opens a design, which brings its
    /// own value for it.
    func offWhileOpening(_ state: AppState) -> some View { modifier(OffWhileOpening(state: state)) }
}

private struct OffWhileOpening: ViewModifier {
    let state: AppState
    @Environment(\.looksOff) private var looksOff

    func body(content: Content) -> some View {
        content.allowsHitTesting(state.acceptsInput).disabled(looksOff)
    }
}

/// Each pane is its own view, so Observation re-renders only the pane whose
/// state changed: typing updates the composer, streamed messages the
/// conversation, and selection the viewer.
struct WorkspaceView: View {
    let state: AppState
    @State private var promptFocused = false
    @FocusState private var projectNameFocused: Bool
    @State private var isRenamingProject = false
    @State private var projectNameDraft = ""
    @State private var projectRenameError: String?
    @State private var renamingProjectID: UUID?
    @State private var isProgramExpanded = false
    @State private var previewImageAttachment: SourceAttachment?
    @StateObject private var activityPanel = ProjectActivityPanelController()
    @StateObject private var libraryPanel = ProjectLibraryPanelController()
    @StateObject private var viewportReference = WorkspaceViewportReference()
    @StateObject private var sectionControl = ViewportSectionControl()
    @State private var conversationSearch: ConversationSearchController
    @State private var demonstrationFilter: ConversationDemonstrationFilter
    @State private var opensSlowly = false
    /// How long a design can take to open before the controls look off.
    private let slowOpening: Duration

    init(state: AppState, conversationSearch: ConversationSearchController? = nil,
         demonstrationFilter: ConversationDemonstrationFilter? = nil, slowOpening: Duration = .seconds(1)) {
        self.state = state
        self.slowOpening = slowOpening
        _conversationSearch = State(initialValue: conversationSearch ?? ConversationSearchController())
        _demonstrationFilter = State(initialValue: demonstrationFilter ?? ConversationDemonstrationFilter())
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Rectangle().fill(Palette.line).frame(height: 1)
            HSplitView {
                partsPanel.frame(minWidth: 180, idealWidth: 230, maxWidth: 340, maxHeight: .infinity)
                WorkspaceViewer(state: state, viewportReference: viewportReference, sectionControl: sectionControl)
                    .frame(minWidth: 540, maxWidth: .infinity, maxHeight: .infinity)
                WorkspaceConversation(state: state, activityPanel: activityPanel, libraryPanel: libraryPanel,
                                      viewportReference: viewportReference,
                                      search: conversationSearch, demonstrationFilter: demonstrationFilter,
                                      promptFocused: $promptFocused, previewImageAttachment: $previewImageAttachment)
                    .frame(minWidth: 340, idealWidth: 390, maxWidth: 520, maxHeight: .infinity)
            }
            WorkspaceStatusBar(state: state)
        }
        // The header takes the place of the hidden title bar.
        .ignoresSafeArea(.container, edges: .top)
        .background(Palette.background)
        .background(ProjectActivityWindowAnchor {
            viewportReference.window = $0
            state.presentSaveConflict(in: $0)
            state.presentConflictVersion(in: $0)
        })
        .environment(\.looksOff, opensSlowly && !state.acceptsInput)
        .task(id: state.acceptsInput) {
            opensSlowly = false
            guard !state.acceptsInput, (try? await Task.sleep(for: slowOpening)) != nil else { return }
            opensSlowly = true
        }
        .focusedSceneValue(\.conversationSearch, conversationSearch)
        .focusedSceneObject(sectionControl)
        .onChange(of: state.projectEditingID) { _, _ in
            cancelProjectRename()
            sectionControl.isEnabled = false
            isProgramExpanded = false
            previewImageAttachment = nil
            activityPanel.close()
            libraryPanel.close()
            conversationSearch.hide()
            demonstrationFilter.isOn = false
        }
        .onChange(of: state.selectedRevisionID) { _, _ in sectionControl.isEnabled = state.returnsToSectionView }
        .onChange(of: state.printLayoutView) { _, enabled in
            if enabled { sectionControl.isEnabled = false }
        }
        .onDisappear { activityPanel.close(); libraryPanel.close() }
        .onChange(of: state.canRenameProject) { _, allowed in
            if !allowed { cancelProjectRename() }
        }
        .onChange(of: state.unpresentedSaveConflict) { _, conflict in
            if conflict != nil { state.presentSaveConflict(in: viewportReference.window) }
        }
        .onChange(of: state.unpresentedConflictVersion) { _, version in
            if version != nil { state.presentConflictVersion(in: viewportReference.window) }
        }
        .sheet(item: $previewImageAttachment) { attachment in PromptImagePreview(attachment: attachment) }
    }

    private var topBar: some View {
        WorkspaceHeaderLayout(leadingReserve: WindowHeaderChrome.windowButtonsWidth, spacing: 14) {
            projectName
                .frame(maxWidth: .infinity)
                // Use the header's bottom padding for transient feedback;
                // changing save state must not resize the header or viewport.
                .overlay(alignment: .bottom) {
                    if let message = projectRenameError ?? state.saveStatus {
                        Group {
                            if projectRenameError == nil, state.saveConflict != nil, !state.isWorking {
                                Button { state.retrySaveConflict(in: viewportReference.window) } label: { Text(message).underline() }
                                    .buttonStyle(.plain)
                                    .accessibilityHint("Choose which version of the design to keep")
                            } else if projectRenameError == nil, state.retriesSave, message.hasPrefix("Not saved:") {
                                Button { state.retrySave() } label: { Text(message).underline() }
                                    .buttonStyle(.plain)
                                    .accessibilityHint("Try again to save the design")
                            } else { Text(message) }
                        }
                            .font(.system(size: 10)).foregroundStyle(Palette.accent)
                            .lineLimit(1).truncationMode(.tail)
                            .frame(maxWidth: .infinity)
                            .offset(y: 14)
                            .help(message)
                            .accessibilityLabel(projectRenameError == nil ? message : "Design name error: \(message)")
                    }
                }
            HStack(spacing: 14) {
                Button { state.saveNewProject() } label: {
                    Label("Save New", systemImage: "square.and.arrow.down").frame(height: 30)
                }
                .help("Save the latest design as a new file (⌘S)")
                .disabled(!state.canSaveNew)
                Button { state.exportSTEP() } label: {
                    // A 28-point label gives the prominent bezel a 30-point height.
                    HStack(spacing: 7) { Image(systemName: "arrow.up.right.square"); Text("Export STEP").fontWeight(.semibold) }
                        .padding(.horizontal, 8).frame(height: 28)
                }
                .buttonStyle(.borderedProminent).disabled(!state.canExport)
            }
            .fixedSize()
            .padding(.trailing, 16)
        }
        .buttonStyle(.borderless)
        .frame(height: WindowHeaderChrome.height)
        .background(WindowHeaderChrome())
        .background(Palette.panel)
    }

    @ViewBuilder
    private var projectName: some View {
        if isRenamingProject {
            // The hidden text sizes the field to its contents, so the name
            // stays centered where it was shown while it is edited.
            Text(projectNameDraft)
                .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                .frame(minWidth: 120)
                .padding(.horizontal, 6)
                .hidden()
                .accessibilityHidden(true)
                .overlay {
                    TextField("Design name", text: $projectNameDraft)
                        .font(.system(size: 13, weight: .semibold))
                        .textFieldStyle(.plain)
                        .multilineTextAlignment(.center)
                        .focused($projectNameFocused)
                        .accessibilityLabel("Design name")
                        .accessibilityIdentifier("projectNameField")
                        .onSubmit { finishProjectRename() }
                        .onExitCommand { cancelProjectRename() }
                        .onChange(of: projectNameFocused) { _, focused in
                            if !focused { cancelProjectRename() }
                        }
                        .onChange(of: projectNameDraft) { _, _ in projectRenameError = nil }
                }
                .padding(.horizontal, 4).padding(.vertical, 3)
                .background(Palette.background, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Palette.accent.opacity(0.6), lineWidth: 1))
                .background(ProjectRenameOutsideClickRegion(onCancel: cancelProjectRename))
                .task {
                    await Task.yield()
                    if !Task.isCancelled, isRenamingProject { projectNameFocused = true }
                }
        } else {
            Button {
                guard state.canRenameProject else { return }
                projectNameDraft = state.projectDisplayName
                projectRenameError = nil
                renamingProjectID = state.projectEditingID
                isRenamingProject = true
            } label: {
                Text(state.projectDisplayName)
                    .font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                    .padding(.horizontal, 4).padding(.vertical, 3)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!state.canRenameProject)
            .accessibilityLabel("Rename design")
            .accessibilityValue(state.projectDisplayName)
            .help(state.projectURL?.path ?? "Rename design")
        }
    }

    private func finishProjectRename() {
        guard isRenamingProject else { return }
        guard state.canRenameProject, renamingProjectID == state.projectEditingID else {
            cancelProjectRename()
            return
        }
        do {
            try state.renameProject(to: projectNameDraft)
            cancelProjectRename()
        } catch {
            projectRenameError = error.localizedDescription
            projectNameFocused = true
        }
    }

    private func cancelProjectRename() {
        isRenamingProject = false
        renamingProjectID = nil
        projectRenameError = nil
        projectNameFocused = false
    }

    private var partsPanel: some View {
        ProjectSidebarSplitView(state: state, isProgramExpanded: $isProgramExpanded,
                                showsSection: sectionControl.isEnabled && state.displayedMesh != nil && !state.printLayoutView)
        .background(Palette.panel)
        .accessibilityIdentifier("projectSidebarSplitView")
    }
}

/// Centers the design name in the header, truncating it before it reaches the
/// window buttons or the trailing actions.
private struct WorkspaceHeaderLayout: Layout {
    let leadingReserve: CGFloat
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.replacingUnspecifiedDimensions().width,
               height: proposal.height ?? subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let name = subviews[0], actions = subviews[1]
        let actionsSize = actions.sizeThatFits(.unspecified)
        actions.place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: ProposedViewSize(actionsSize))
        let reserve = max(leadingReserve, actionsSize.width) + spacing
        name.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center,
                   proposal: ProposedViewSize(width: max(0, bounds.width - 2 * reserve), height: nil))
    }
}

/// The 3D view and its overlay controls.
private struct WorkspaceViewer: View {
    @Bindable var state: AppState
    @ObservedObject var viewportReference: WorkspaceViewportReference
    @ObservedObject var sectionControl: ViewportSectionControl

    private var canSection: Bool { state.displayedMesh != nil && !state.printLayoutView }
    private var sectionScripted: Bool { state.demonstrationScriptedAspects.contains(.section) }
    private var visibilityScripted: Bool { state.demonstrationScriptedAspects.contains(.visibility) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            CADViewport(mesh: state.displayedMesh, displayMode: state.displayMode, projectionMode: state.projectionMode, showGrid: state.showGrid,
                        command: state.viewportCommand,
                        selectedSolids: state.selectedSolids, hiddenSolids: state.hiddenSolids, solidColors: state.viewportSolidColors,
                        colorEditedSolids: state.partColorEditorSolids,
                        selectedFeatures: state.selectedFeatures, agentHighlight: state.viewportAgentHighlight,
                        ghostedSolids: state.viewportGhostedSolids,
                        demonstrationHiddenSolids: state.viewportDemonstrationHiddenSolids,
                        demonstrationView: state.viewportDemonstrationView,
                        solidTransforms: state.viewportSolidTransforms, cameraKey: state.viewportCameraKey,
                        sectionEnabled: sectionControl.isEnabled, canSection: canSection,
                        onSectionFromFace: { sectionControl.isEnabled = true },
                        onSelectionChanged: { state.selectParts($0) },
                        onFeatureSelectionChanged: { state.selectFeatures($0) }, onDeselectAll: { state.clearSelections() },
                        canAddHighlightToSelection: state.canAddDemonstrationHighlightToSelection,
                        onAddHighlightToSelection: { state.addDemonstrationHighlightToSelection() },
                        onHideSelected: { state.hideSelectedParts() }, onHidePart: { state.hideParts([$0]) },
                        onHideOthers: { state.hideParts(otherThan: $0) }, onShowAll: { state.showAllParts() },
                        onSetHiddenSolids: { state.setHiddenSolids($0) },
                        allowsVisibilityChanges: !visibilityScripted, allowsSelectionChanges: state.allowsSelectionChanges,
                        canExport: state.canExport, onExportSelectedPartsSTEP: { state.exportSelectedPartsSTEP() },
                        onExportFaceDXF: { state.exportFaceDXF($0) },
                        onViewReady: { view in
                            viewportReference.bindViewport(view)
                            state.addViewport(view)
                        },
                        assemblyGrabbingEnabled: state.canManipulateAssembly,
                        onAssemblyGrabBegan: { solid, point, projection in
                            state.beginAssemblyGrab(ownerID: viewportReference.assemblyGrabOwnerID, solidIndex: solid,
                                                    point: point, projection: projection)
                        },
                        onAssemblyGrabMoved: { point in
                            state.moveAssemblyGrab(ownerID: viewportReference.assemblyGrabOwnerID, screenPoint: point)
                        },
                        onAssemblyGrabEnded: { state.endAssemblyGrab(ownerID: viewportReference.assemblyGrabOwnerID) },
                        onAssemblyGrabCancelled: { state.cancelAssemblyGrab(ownerID: viewportReference.assemblyGrabOwnerID) },
                        onCameraInput: { state.demonstrationCameraInput() },
                        onDemonstrationKey: { state.handleDemonstrationKey($0) },
                        onEndDemonstration: { state.endDemonstrationFromEmptySpace() })
            // A demonstration showing more than its overlays frames the viewport.
            if state.demonstrationScriptedAspects.contains(where: { $0 != .highlight && $0 != .dimensions }) {
                Rectangle().strokeBorder(Palette.agent.opacity(0.75), lineWidth: 1.5)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            VStack(spacing: 0) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            // A scripted section shows the demonstration's cut, read-only.
                            viewportToggle(sectionScripted ? .constant(state.viewportDemonstrationView?.section != nil)
                                           : $sectionControl.isEnabled, label: "Section View", help: "Toggle section view",
                                           icon: Image(systemName: "square.split.diagonal"),
                                           onColor: sectionScripted ? Palette.agent : Palette.accent)
                                .disabled(!canSection || sectionScripted)
                                .accessibilityIdentifier("sectionViewToggle")
                            viewportToggle($state.showGrid, label: "Grid", help: "Toggle grid",
                                           icon: Image(systemName: "grid"))
                            if state.showGrid, let gridSpacing = viewportReference.gridSpacing {
                                let spacing = gridSpacing.formatted(.number.precision(.fractionLength(0...2)))
                                Text("\(spacing) mm")
                                    .font(.system(size: 12)).monospacedDigit()
                                    .foregroundStyle(Palette.muted).fixedSize()
                                    .help("Grid square size")
                                    .accessibilityLabel("Grid square size: \(spacing) millimetres")
                                    .accessibilityIdentifier("gridSquareSize")
                            }
                        }
                        .offWhileOpening(state)
                        HStack(spacing: 8) {
                            viewportToggle($state.printVersionView, label: "3D Printing Version",
                                           help: "3D printing version", icon: PrinterIcon().frame(width: 19, height: 19))
                            viewportToggle($state.printLayoutView, label: "3D Printing Layout",
                                           help: "3D printing orientation and layout", icon: PrintLayoutIcon().frame(width: 19, height: 19))
                        }
                        .offWhileOpening(state)
                        if !viewportReference.marksSectionOverlaps {
                            Text("Overlapping parts not marked")
                                .font(.system(size: 12)).foregroundStyle(Palette.muted).fixedSize()
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(Palette.panel.opacity(0.93), in: RoundedRectangle(cornerRadius: 9))
                                .help("This section is too detailed to show where parts overlap")
                                .accessibilityIdentifier("sectionOverlapsNotice")
                        }
                    }
                    Spacer()
                    ViewportOrientationCubeControl(reference: viewportReference).frame(width: 128, height: 128)
                }.padding(22)
                Spacer()
                ProjectDemonstrationDock(state: state, onKeepView: { cut in
                    if let cut { sectionControl.isEnabled = cut }
                })
                    .padding(.horizontal, 30).padding(.bottom, 14)
                HStack(spacing: 12) {
                    Spacer(minLength: 0)
                    SegmentedChoice(selection: $state.projectionMode, choices: [
                        ("Perspective", .perspective), ("Isometric", .isometric),
                    ]).accessibilityLabel("Projection").frame(width: 190)
                    SegmentedChoice(selection: $state.displayMode, choices: [
                        ("Shaded", .shaded), ("Edges", .edges), ("Translucent", .translucent), ("Wire", .wireframe),
                    ]).accessibilityLabel("Display").frame(width: 270)
                }
                .offWhileOpening(state)
                .font(.system(size: 10)).foregroundStyle(Palette.muted)
                .padding(.horizontal, 22).padding(.vertical, 12).background(Palette.panel.opacity(0.7))
            }
            if state.displayedMesh == nil {
                let preparing = state.isWorking || state.isPreparingPrintView
                VStack(spacing: 12) {
                    if preparing { ProgressView().controlSize(.large) }
                    else { Image(systemName: "cube.transparent").font(.system(size: 48, weight: .ultraLight)).foregroundStyle(Palette.muted) }
                    Text(preparing ? "Preparing your design" : "Your design starts here").font(.system(size: 17, weight: .medium))
                    if !preparing {
                        Text("Describe a part in the conversation to get started.").font(.system(size: 12)).foregroundStyle(Palette.muted)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity).allowsHitTesting(false)
            }
        }.background(Palette.background)
    }

    private func viewportToggle<Icon: View>(_ isOn: Binding<Bool>, label: String, help: String, icon: Icon,
                                            onColor: Color = Palette.accent) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9)
        return Button { isOn.wrappedValue.toggle() } label: {
            icon.frame(width: 28, height: 28)
                .foregroundStyle(isOn.wrappedValue ? onColor : Palette.muted)
                .padding(5)
                .background(Palette.panel.opacity(0.93), in: shape)
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .help(help).accessibilityLabel(label)
        .accessibilityValue(isOn.wrappedValue ? "On" : "Off")
    }
}

/// The conversation column. Messages and the composer are separate views so
/// typing does not re-render the message history.
private struct WorkspaceConversation: View {
    let state: AppState
    @ObservedObject var activityPanel: ProjectActivityPanelController
    @ObservedObject var libraryPanel: ProjectLibraryPanelController
    @ObservedObject var viewportReference: WorkspaceViewportReference
    let search: ConversationSearchController
    let demonstrationFilter: ConversationDemonstrationFilter
    @Binding var promptFocused: Bool
    @Binding var previewImageAttachment: SourceAttachment?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "sparkle").foregroundStyle(Palette.accent)
                Text("Design").font(.system(size: 13, weight: .semibold))
                Spacer()
                Button { search.toggle() } label: {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(search.isVisible ? Palette.accent : Palette.muted)
                }
                .buttonStyle(.plain).help(search.isVisible ? "Hide search" : "Search conversation (⌘F)")
                .accessibilityLabel("Search Conversation").accessibilityValue(search.isVisible ? "Shown" : "Hidden")
                ConversationDemonstrationFilterButton(state: state, filter: demonstrationFilter)
                Button { libraryPanel.toggle(state: state, owner: viewportReference.window ?? viewportReference.view?.window) } label: {
                    Image(systemName: "books.vertical")
                        .foregroundStyle(libraryPanel.isVisible ? Palette.accent : Palette.muted)
                }
                .buttonStyle(.plain).help(libraryPanel.isVisible ? "Hide library" : "Show library")
                .accessibilityLabel("Library").accessibilityValue(libraryPanel.isVisible ? "Shown" : "Hidden")
                .offWhileOpening(state)
                Button { activityPanel.toggle(state: state, owner: viewportReference.window ?? viewportReference.view?.window) } label: {
                    Image(systemName: "list.bullet.rectangle")
                        .foregroundStyle(activityPanel.isVisible ? Palette.accent : Palette.muted)
                }
                .buttonStyle(.plain).help(activityPanel.isVisible ? "Hide tool activity" : "Show tool activity")
                .accessibilityLabel("Tool Activity").accessibilityValue(activityPanel.isVisible ? "Shown" : "Hidden")
            }.padding(.horizontal, 20).padding(.vertical, 19)
            Rectangle().fill(Palette.line).frame(height: 1)
            WorkspaceMessageList(state: state, search: search, filter: demonstrationFilter,
                                 onPreview: { previewImageAttachment = $0 },
                                 onRevealLibraryDocument: { id in
                libraryPanel.reveal(id, state: state, owner: viewportReference.window ?? viewportReference.view?.window)
            })
            if let error = state.error { errorPanel(error) }
            if !state.queuedRequests.isEmpty {
                ProjectRequestQueueView(state: state).padding(.horizontal, 16).padding(.top, 6)
            }
            WorkspaceComposer(state: state, viewportReference: viewportReference, promptFocused: $promptFocused,
                              previewImageAttachment: $previewImageAttachment)
        }.background(Palette.panel)
    }

    private func errorPanel(_ error: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Needs attention", systemImage: "exclamationmark.triangle").font(.system(size: 11, weight: .semibold))
                Spacer()
                CopyButton(text: error, label: "Copy error")
                Button { state.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
            }.foregroundStyle(Palette.accent)
            ViewThatFits(in: .vertical) {
                errorText(error).fixedSize(horizontal: false, vertical: true)
                ScrollView { errorText(error) }
            }.frame(maxHeight: 96)
        }.padding(13).background(Palette.accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 8)).padding(.horizontal, 16).padding(.bottom, 10)
    }

    private func errorText(_ error: String) -> some View {
        Text(error).font(.system(size: 10)).foregroundStyle(Palette.muted).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct WorkspaceMessageList: View {
    let state: AppState
    let search: ConversationSearchController
    let filter: ConversationDemonstrationFilter
    let onPreview: (SourceAttachment) -> Void
    let onRevealLibraryDocument: (UUID) -> Void
    @State private var textWidth = ConversationTextWidth()
    @State private var texts = ConversationTexts()
    /// Version navigation keeps its request in place instead of following
    /// replay activity to the bottom, until the conversation changes.
    @State private var heldMessageID: UUID?
    @State private var highlightedFocus: AppState.ConversationFocus?
    /// Where the conversation is to scroll once the message there is drawn.
    @State private var target: ConversationScrollTarget?
    @State private var reveal = ConversationReveal()
    @State private var end = ConversationEnd()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The demonstrations the conversation lists alone while its filter is on.
    private var listedDemonstrations: ProjectDemonstrationCatalog? {
        guard filter.isOn else { return nil }
        let catalog = state.demonstrationCatalog
        return catalog.isEmpty ? nil : catalog
    }

    /// What search finds in what shows: the conversation, or the titles of
    /// the demonstrations listed alone.
    private func searchMatches(in listed: ProjectDemonstrationCatalog?) -> [ConversationSearchMatch] {
        guard search.isActive else { return [] }
        if let listed { return ConversationSearch.matches(in: listed, for: search.query) }
        return ConversationSearch.matches(in: state.messages, for: search.query, library: state.library) { texts.text(for: $0).string }
    }

    var body: some View {
        texts.show(state.messages)
        let listed = listedDemonstrations
        let matches = searchMatches(in: listed)
        let current = matches.isEmpty ? nil : min(search.index, matches.count - 1)
        let highlights = listed == nil ? Dictionary(grouping: matches, by: \.messageID) : [:]
        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                if search.isVisible {
                    ConversationSearchBar(search: search, current: current)
                }
                ZStack {
                    ScrollView {
                        VStack(alignment: .leading, spacing: ConversationMessages.spacing) {
                            rule("DESIGN CONVERSATION")
                            ConversationMessages(state: state, texts: texts, highlights: highlights,
                                                 current: listed == nil ? current.map { matches[$0] } : nil,
                                                 marked: highlightedFocus?.messageID, target: target?.messageID,
                                                 onPreview: onPreview, onRevealLibraryDocument: onRevealLibraryDocument)
                            if state.isWorking { ConversationWorkingRow(state: state).id("activity") }
                            ConversationEndMarker(end: end) { endChanged($0, proxy: proxy) }.id("bottom")
                        }
                        .coordinateSpace(.named(ConversationEndGeometry.content))
                        // Read only when revealing a match; resizing must not
                        // re-render the conversation.
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { textWidth.value = $0 }
                        .padding(20)
                    }
                    // Behind the demonstrations listed alone, the conversation
                    // stays where the user left it.
                    .opacity(listed == nil ? 1 : 0)
                    .allowsHitTesting(listed == nil)
                    .accessibilityHidden(listed != nil)
                    if let listed {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 24) {
                                rule("DEMONSTRATIONS")
                                ConversationDemonstrationList(
                                    state: state, catalog: listed,
                                    titleHighlights: ConversationSearchHighlights.byEntry(matches, current: current.map { matches[$0] }),
                                    onShowResponse: { state.revealDemonstrationResponse(messageID: $0) })
                                if state.isWorking { ConversationWorkingRow(state: state) }
                            }
                            .padding(20)
                        }
                    }
                }
            }
            // Keep a found match in place while the conversation continues.
            // Another design's conversation shows its end.
            .onChange(of: ConversationExtent(state)) { old, new in
                heldMessageID = nil
                if !search.isActive || old.project != new.project { follow(proxy) }
            }
            .onChange(of: state.messages.last?.content) { _, _ in
                if state.isWorking, !search.isActive, heldMessageID == nil { follow(proxy) }
            }
            // Work alone, such as loading another version, adds only its
            // progress below the end, which a reader elsewhere stays away from.
            .onChange(of: state.isWorking) { _, _ in
                if end.isFollowed, !search.isActive, heldMessageID == nil { follow(proxy) }
            }
            .onChange(of: state.conversationFocus) { _, focus in
                guard let focus else { return }
                heldMessageID = focus.messageID
                guard focus.reveals else { return }
                // A revealed message shows in the conversation.
                if listedDemonstrations != nil { reveal.leftDemonstrations = true }
                filter.isOn = false
                end.isFollowed = false
                target = ConversationScrollTarget(messageID: focus.messageID, animation: reduceMotion ? nil : .default)
                highlightedFocus = focus
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    guard highlightedFocus?.id == focus.id else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.6)) { highlightedFocus = nil }
                }
            }
            .onChange(of: target) { _, target in target?.scroll(proxy) }
            // A request the user sends shows in the conversation.
            .onChange(of: state.sentRequestCount) { _, _ in filter.isOn = false }
            .onChange(of: matches.count, initial: true) { _, count in search.matchCount = count }
            .onChange(of: search.query) { _, _ in revealMatch(0, proxy: proxy) }
            // A search goes on in what then shows, from its first match,
            // which it leaves a revealed message in view for.
            .onChange(of: listed != nil) { _, _ in
                let revealed = reveal.leftDemonstrations
                reveal.leftDemonstrations = false
                guard search.isActive else { return }
                if revealed { search.index = 0 } else { revealMatch(0, proxy: proxy) }
            }
            .onChange(of: search.stepRequest) { _, step in
                guard let step else { return }
                let matches = searchMatches(in: listedDemonstrations)
                guard !matches.isEmpty else { return }
                revealMatch(ConversationSearch.step(from: min(search.index, matches.count - 1), count: matches.count,
                                                    forward: step.forward), proxy: proxy)
            }
        }
    }

    private func rule(_ label: String) -> some View {
        HStack(spacing: 8) {
            Rectangle().fill(Palette.line).frame(height: 1)
            Text(label).font(.system(size: 8, weight: .medium)).tracking(1.3).foregroundStyle(Palette.muted).fixedSize()
            Rectangle().fill(Palette.line).frame(height: 1)
        }.padding(.top, 6)
    }

    /// Scrolls to the conversation's end, which the conversation then follows.
    private func follow(_ proxy: ScrollViewProxy) {
        end.isFollowed = true
        withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
    }

    /// Keeps a followed end in view when the height of the conversation's
    /// pane changes, as when an error shows below it: a scroll to the end
    /// that started for the pane's earlier height stops short of the end.
    /// A conversation showing its end follows it, until it is scrolled away.
    private func endChanged(_ new: ConversationEndGeometry, proxy: ScrollViewProxy) {
        let old = end.geometry
        end.geometry = new
        if new.isShown {
            end.isFollowed = true
            return
        }
        guard let old else { return }
        if new.paneHeight != old.paneHeight {
            guard end.isFollowed else { return }
            // The pane takes its new height as this layout ends; until
            // then a scroll to the end is still one for its earlier height.
            Task { @MainActor in
                if end.isFollowed, !search.isActive, heldMessageID == nil { follow(proxy) }
            }
        } else if new.contentEnd == old.contentEnd, old.isShown {
            // Scrolled away from the end, which neither moved nor lost room.
            end.isFollowed = false
        }
    }

    /// Selects a match and scrolls its line, or the title it is in, into view.
    private func revealMatch(_ index: Int, proxy: ScrollViewProxy) {
        search.index = index
        end.isFollowed = false
        let listed = listedDemonstrations
        let matches = searchMatches(in: listed)
        guard matches.indices.contains(index) else { return }
        if listed != nil {
            guard case .demonstration(let place) = matches[index].element else { return }
            proxy.scrollTo(ProjectDemonstrationCatalog.Entry.ID(responseMessageID: matches[index].messageID, index: place),
                           anchor: .center)
            return
        }
        guard let message = state.messages.first(where: { $0.id == matches[index].messageID }) else { return }
        // Aligning the same relative point of the text, or of the titles
        // stacked together, and the visible area keeps the match on screen
        // even where they are taller than it.
        let part: ConversationSearchPartID.Part, fraction: CGFloat
        switch matches[index].element {
        case .text:
            let width = textWidth.value - 2 * ConversationMessageRow.padding(of: message)
            part = .text
            fraction = ConversationSearch.verticalFraction(of: matches[index].range, in: texts.text(for: message), width: width)
        case .attachment(let id):
            part = .attachment(id)
            fraction = 0.5
        case .demonstration(let place):
            part = .demonstrations
            fraction = ConversationSearch.verticalFraction(ofRow: place, among: message.demonstrations?.count ?? 0)
        case .document(let id):
            let documents = state.library.documents(message.libraryDocumentIDs ?? [])
            part = .documents
            fraction = ConversationSearch.verticalFraction(ofRow: documents.firstIndex { $0.id == id } ?? 0, among: documents.count)
        }
        target = ConversationScrollTarget(messageID: message.id, part: part, anchor: UnitPoint(x: 0, y: fraction))
    }
}

/// What the agent is doing, below the conversation while it works. Its own
/// view, so that a new status updates nothing else.
private struct ConversationWorkingRow: View {
    let state: AppState

    var body: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(state.activityStatus).font(.system(size: 12)).foregroundStyle(Palette.muted)
        }
    }
}

private final class ConversationTextWidth {
    var value: CGFloat = 0
}

/// Whether revealing a message just returned the conversation from the
/// demonstrations listed alone. Read once, as the conversation shows again.
private final class ConversationReveal {
    var leftDemonstrations = false
}

/// A message, or a part of one, for the conversation to scroll to.
private struct ConversationScrollTarget: Equatable {
    let id = UUID()
    let messageID: UUID
    var part: ConversationSearchPartID.Part?
    var anchor = UnitPoint.top
    var animation: Animation?

    @MainActor
    func scroll(_ proxy: ScrollViewProxy) {
        withAnimation(animation) {
            if let part { proxy.scrollTo(ConversationSearchPartID(messageID: messageID, part: part), anchor: anchor) }
            else { proxy.scrollTo(messageID, anchor: anchor) }
        }
    }
}

/// The design whose conversation shows, and how many messages it has.
private struct ConversationExtent: Equatable {
    let project: UUID
    let messages: Int

    @MainActor
    init(_ state: AppState) {
        project = state.projectEditingID
        messages = state.messages.count
    }
}

/// Where the conversation's end lies: the height of the conversation's
/// pane, the end's place in the conversation, and whether the pane shows it.
private struct ConversationEndGeometry: Equatable {
    /// The coordinate space of the conversation's content.
    static let content = "conversation"

    var paneHeight: CGFloat
    var contentEnd: CGFloat
    var isShown: Bool

    init(_ marker: GeometryProxy) {
        let pane = marker.bounds(of: .scrollView)
        paneHeight = pane?.height ?? 0
        contentEnd = marker.frame(in: .named(Self.content)).maxY
        // Following rests the end on the pane's bottom edge.
        isShown = pane.map { $0.maxY >= marker.size.height - 0.5 } ?? false
    }
}

/// The conversation's end, reporting where it lies as that changes.
private struct ConversationEndMarker: View {
    let end: ConversationEnd
    let onChange: (ConversationEndGeometry) -> Void

    var body: some View {
        Color.clear.frame(height: 1)
            .background { ConversationEndKeeper(end: end) }
            .onGeometryChange(for: ConversationEndGeometry.self) { ConversationEndGeometry($0) } action: { onChange($0) }
    }
}

/// Keeps a followed end where it shows in the pane as the conversation's
/// width changes, which wraps the messages above it anew. The conversation
/// scrolls as it takes the width, so it never draws anywhere else.
private struct ConversationEndKeeper: NSViewRepresentable {
    let end: ConversationEnd

    func makeNSView(context: Context) -> KeeperView { KeeperView(end: end) }
    func updateNSView(_ view: KeeperView, context: Context) {}

    final class KeeperView: NSView {
        private let end: ConversationEnd
        /// The width of the conversation the end was last placed for.
        private var width: CGFloat = 0
        /// The room the pane showed below the end at that width.
        private var room: CGFloat = 0

        init(end: ConversationEnd) {
            self.end = end
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard window != nil, let pane = enclosingScrollView?.contentView else { return }
            pane.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: pane)
        }

        override func setFrameSize(_ size: NSSize) {
            super.setFrameSize(size)
            needsLayout = true
        }

        override func layout() {
            super.layout()
            guard let scroll = enclosingScrollView, let content = scroll.documentView else { return }
            let pane = scroll.contentView
            if width != 0, content.frame.width != width, end.isFollowed {
                var shown = pane.bounds
                shown.origin.y = convert(bounds, to: content).maxY + room - shown.height
                pane.scroll(to: pane.constrainBoundsRect(shown).origin)
                scroll.reflectScrolledClipView(pane)
            }
            width = content.frame.width
            scrolled()
        }

        /// Notes the room below the end, except while the conversation takes
        /// another width, when the pane shows another part of it until the
        /// end is placed again.
        @objc private func scrolled() {
            guard let scroll = enclosingScrollView, let content = scroll.documentView, content.frame.width == width else { return }
            room = max(0, scroll.contentView.bounds.maxY - convert(bounds, to: content).maxY)
        }
    }
}

/// Whether the conversation follows its end: it shows its end or is
/// scrolling to it. Session view state that never re-renders the conversation.
private final class ConversationEnd {
    var isFollowed = false
    var geometry: ConversationEndGeometry?
}

private struct ConversationSearchBar: View {
    @Bindable var search: ConversationSearchController
    let current: Int?
    @FocusState private var fieldFocused: Bool

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(Palette.muted)
            TextField("Search conversation", text: $search.query)
                .textFieldStyle(.plain).font(.system(size: 12))
                .focused($fieldFocused)
                .onSubmit {
                    let event = NSApp.currentEvent
                    search.step(forward: !(event?.type == .keyDown && event?.modifierFlags.contains(.shift) == true))
                }
                .onExitCommand { search.hide() }
                .accessibilityLabel("Search conversation")
                .accessibilityIdentifier("conversationSearchField")
            Group {
                if search.isActive {
                    Text(current.map { "\($0 + 1) of \(search.matchCount)" } ?? "No matches")
                        .font(.system(size: 10)).monospacedDigit().fixedSize()
                        .accessibilityIdentifier("conversationSearchCount")
                    Button { search.step(forward: false) } label: { Image(systemName: "chevron.up") }
                        .help("Previous match (⇧⌘G)").accessibilityLabel("Previous match")
                        .disabled(!search.canStep)
                    Button { search.step(forward: true) } label: { Image(systemName: "chevron.down") }
                        .help("Next match (⌘G)").accessibilityLabel("Next match")
                        .disabled(!search.canStep)
                }
                if !search.query.isEmpty {
                    Button { search.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .help("Clear search").accessibilityLabel("Clear search")
                }
            }
            .buttonStyle(.plain).font(.system(size: 11, weight: .medium)).foregroundStyle(Palette.muted)
        }
        // Runs when the bar appears and for each later Find request.
        .task(id: search.focusRequest) {
            await Task.yield()
            if !Task.isCancelled { fieldFocused = true }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(Palette.background.opacity(0.75), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Palette.line, lineWidth: 1))
        .padding(.horizontal, 16).padding(.top, 12)
    }
}

private struct WorkspaceComposer: View {
    @Bindable var state: AppState
    let viewportReference: WorkspaceViewportReference
    @Binding var promptFocused: Bool
    @Binding var previewImageAttachment: SourceAttachment?
    /// Work such as an export ends with the same reply still to be answered.
    @State private var focusedReplyID: UUID?
    @Environment(\.looksOff) private var looksOff

    var body: some View {
        let editingRequestID = state.editingQueuedRequestID
        let submissionLabel = editingRequestID != nil ? "Save queued request" :
            state.submissionWillQueue ? "Queue request" : state.awaitingResponse ? "Send reply" : "Generate design"
        let canSubmit = state.acceptsInput && !state.isReadingPromptAttachments && (editingRequestID != nil ? state.canCommitQueuedRequest :
            !state.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !state.pendingAttachments.isEmpty)
        let submitRequest = {
            // A removed or replaced queued edit must not turn a stale action
            // into sending the restored draft.
            guard state.editingQueuedRequestID == editingRequestID else { return }
            state.submit()
        }
        return VStack(spacing: 10) {
            VStack(spacing: 5) {
                if state.editingQueuedRequestID != nil {
                    HStack {
                        Text("Edit queued request").font(.system(size: 10, weight: .medium)).foregroundStyle(Palette.muted)
                        Spacer()
                        Button("Cancel") {
                            guard state.editingQueuedRequestID == editingRequestID else { return }
                            state.cancelEditingQueuedRequest()
                        }
                            .font(.system(size: 10)).buttonStyle(.plain).foregroundStyle(Palette.muted)
                            .keyboardShortcut(.escape, modifiers: [])
                            .help("Cancel editing and restore your draft")
                            .accessibilityLabel("Cancel queued request edit")
                    }.padding(.bottom, 4)
                }
                if !state.pendingAttachments.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        let images = state.pendingAttachments.filter(\.isImage)
                        if !images.isEmpty {
                            ScrollView(.horizontal) {
                                HStack(spacing: 4) {
                                    ForEach(images) { attachment in
                                        PromptImageAttachmentView(attachment: attachment,
                                            onRemove: { state.removeAttachment(id: attachment.id) },
                                            onPreview: { previewImageAttachment = attachment })
                                    }
                                }
                            }.frame(height: 124)
                        }
                        ForEach(state.pendingAttachments.filter { !$0.isImage }) { attachment in
                            HStack(spacing: 6) {
                                Image(systemName: "doc.text").foregroundStyle(Palette.accent)
                                Text(attachment.name).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 4)
                                Button { state.removeAttachment(id: attachment.id) } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.plain).foregroundStyle(Palette.muted).help("Remove \(attachment.name)")
                            }.font(.system(size: 10)).padding(8).background(Palette.raised, in: RoundedRectangle(cornerRadius: 6))
                        }
                    }.padding(.bottom, 5)
                }
                ZStack(alignment: .topLeading) {
                    if state.prompt.isEmpty {
                        Text(state.awaitingResponse && editingRequestID == nil ? "Reply…" : "Describe your next design…")
                            .font(.system(size: 12)).foregroundStyle(Palette.muted).padding(.horizontal, 5).allowsHitTesting(false)
                            .opacity(looksOff ? 0.5 : 1)
                    }
                    PromptTextEditor(text: $state.prompt, isFocused: promptFocused, takesText: state.acceptsInput,
                        onFocus: { promptFocused = true }, onBlur: { promptFocused = false },
                        onAttachFiles: { state.attachSourceFiles(urls: $0) }, onAttachImages: { state.attachPromptImages($0) },
                        onSubmit: submitRequest, onDispatchNextQueuedRequest: {
                            if let next = state.queuedRequests.first { state.sendQueuedRequestNow(id: next.id) }
                            else { submitRequest() }
                        })
                        .frame(height: 78)
                        .accessibilityLabel("Design prompt")
                }
                HStack(spacing: 10) {
                    Button { state.attachSourceFiles(); promptFocused = true } label: {
                        Group {
                            if state.isReadingPromptAttachments { ProgressView().controlSize(.mini) }
                            else { Image(systemName: "paperclip").font(.system(size: 13)) }
                        }.frame(width: 16, height: 16)
                    }
                        .buttonStyle(.plain).foregroundStyle(Palette.muted)
                        .disabled(state.isReadingPromptAttachments)
                        .help("Attach images or CAD source")
                        .accessibilityLabel("Attach files or images")
                        .offWhileOpening(state)
                    if #available(macOS 14.4, *) {
                        Button {
                            guard let window = viewportReference.window ?? viewportReference.view?.window else { return }
                            state.attachScreenshot(in: window); promptFocused = true
                        } label: {
                            Image(systemName: "camera").font(.system(size: 13)).frame(width: 16, height: 16)
                        }
                            .buttonStyle(.plain).foregroundStyle(Palette.muted)
                            .help("Attach a screenshot")
                            .accessibilityLabel("Attach screenshot")
                            .offWhileOpening(state)
                    }
                    // The menus take the room that the buttons leave.
                    reasoningSelector.frame(maxWidth: .infinity, alignment: .trailing).offWhileOpening(state)
                    if state.isWorking {
                        Button { state.stopGeneration() } label: {
                            Image(systemName: "stop.fill").font(.system(size: 11)).frame(width: 20, height: 22)
                        }.controlSize(.small).buttonStyle(.bordered).fixedSize().help("Stop current request").accessibilityLabel("Stop")
                    }
                    Button(action: submitRequest) {
                        Image(systemName: state.editingQueuedRequestID == nil ? "arrow.up" : "checkmark")
                            .font(.system(size: 13, weight: .semibold)).frame(width: 20, height: 22)
                    }
                        .buttonStyle(.borderedProminent).fixedSize()
                        .disabled(!canSubmit)
                        .help("\(submissionLabel) (\(state.queuedRequests.isEmpty ? "Return or ⌘Return" : "Return"))")
                        .accessibilityLabel(submissionLabel)
                        .accessibilityIdentifier("projectSubmitRequest")
                }
            }.padding(12).background(Palette.background.opacity(0.75), in: RoundedRectangle(cornerRadius: 10))
                .background(PromptFilePathDropRegion(text: $state.prompt, isEnabled: state.acceptsInput, onFocus: { promptFocused = true },
                    onAttachFiles: { state.attachSourceFiles(urls: $0) }, onAttachImages: { state.attachPromptImages($0) }))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Palette.line, lineWidth: 1))
        }.padding(16)
            .onChange(of: state.editingQueuedRequestID) { _, _ in promptFocused = true }
            .onChange(of: state.awaitedReplyID, initial: true) { _, reply in
                guard let reply, reply != focusedReplyID else { return }
                focusedReplyID = reply
                let window = viewportReference.window ?? viewportReference.view?.window
                if window?.isEditingTextOutsidePrompt != true { promptFocused = true }
            }
    }

    private var reasoningSelector: some View {
        HStack(spacing: 4) {
            AgentPermissionMenu(state: state)
            CodexModelMenu(state: state).layoutPriority(1)
        }
    }
}

private struct WorkspaceStatusBar: View {
    let state: AppState

    private var statusText: String? {
        if let name = state.incomingProjectName { return "Opening “\(name)”…" }
        // Work shows its progress. What LAD reports meanwhile follows once it ends.
        if !state.isWorking, let notice = state.notice, !notice.isEmpty { return notice }
        return state.activity.isEmpty || state.activity == "Ready" ? nil : state.activityStatus
    }

    var body: some View {
        if let statusText {
            HStack(spacing: 7) {
                Circle().fill(state.isWorking || state.error != nil ? Palette.accent : Palette.muted).frame(width: 5, height: 5)
                Text(statusText).lineLimit(1)
                Spacer()
            }
            .font(.system(size: 9, design: .monospaced)).foregroundStyle(Palette.muted)
                .padding(.horizontal, 20).padding(.vertical, 8).background(Palette.panel)
                .overlay(alignment: .top) { Rectangle().fill(Palette.line).frame(height: 1) }
        }
    }
}
