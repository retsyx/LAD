import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Pending follow-ups remain next to the composer, separate from sent history.
/// No space is reserved for this view when the queue is empty.
struct ProjectRequestQueueView: View {
    let state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Text(state.queuePaused ? "Queue paused" : "Queued")
                    .font(.system(size: 10, weight: .medium)).foregroundStyle(Palette.muted)
                Text(state.queuedRequests.count.formatted()).font(.system(size: 9, design: .monospaced)).foregroundStyle(Palette.muted)
                Spacer(minLength: 0)
                if state.queuePaused && !state.isWorking {
                    Button { state.resumeQueue() } label: {
                        Label("Resume", systemImage: "play.fill").font(.system(size: 10))
                    }.buttonStyle(.plain).foregroundStyle(Palette.accent)
                        .help("Run queued requests").accessibilityLabel("Resume queued requests")
                        .disabled(state.editingQueuedRequestID != nil)
                }
            }
            if state.queuePaused, let reason = state.queuePauseReason {
                Text(reason).font(.system(size: 9)).foregroundStyle(Palette.accent)
                    .lineLimit(2).textSelection(.enabled).help(reason)
            }
            // The queue grows with its requests and scrolls once it reaches its limit.
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(Array(state.queuedRequests.enumerated()), id: \.element.id) { index, request in
                        ProjectQueuedRequestCard(state: state, request: request,
                                                 nextID: state.queuedRequests.dropFirst(index + 1).first?.id,
                                                 isNext: index == 0)
                    }
                }
            }
            .frame(maxHeight: 210).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .contain).accessibilityLabel("Queued requests")
    }
}

private struct ProjectQueuedRequestCard: View {
    let state: AppState
    let request: ProjectQueuedRequest
    let nextID: UUID?
    let isNext: Bool
    @State private var rowHeight: CGFloat = 44
    @State private var dropEdge: ProjectQueueDropEdge?

    private var isEditing: Bool { state.editingQueuedRequestID == request.id }
    private var isSending: Bool { state.isSendingQueuedRequestID == request.id }
    private var isPreparing: Bool { state.preparingQueuedRequestIDs.contains(request.id) }
    private var editable: Bool {
        !isSending && state.canBeginEditingQueuedRequests && (state.editingQueuedRequestID == nil || isEditing)
    }
    private var canReorder: Bool { editable && !isEditing && state.queuedRequests.count > 1 }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            dragHandle
            if isEditing {
                requestText.hidden().overlay(alignment: .topLeading) {
                    Text("Editing in request box").font(.system(size: 10, weight: .medium)).foregroundStyle(Palette.muted)
                        .padding(.top, 3)
                }
            } else {
                Button { beginEditing() } label: { requestText }
                    .buttonStyle(.plain).disabled(!editable)
                    .help("Edit queued request").accessibilityLabel("Edit queued request: \(summary)")
            }
            if let error = state.queuedRequestErrors[request.id] {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 10)).foregroundStyle(Palette.accent)
                    .frame(width: 20, height: 20).help(error)
                    .accessibilityLabel("Queued request error").accessibilityValue(error)
            }
            if isPreparing {
                ProgressView().controlSize(.mini).frame(width: 20, height: 20)
                    .help("Reading file references…").accessibilityLabel("Reading file references")
            } else if !attachments.isEmpty {
                attachmentIndicator
            }
            CopyButton(text: isEditing ? state.prompt : request.content, label: "Copy queued request")
                .disabled((isEditing ? state.prompt : request.content).isEmpty)
            if isSending, !isPreparing {
                ProgressView().controlSize(.mini).frame(width: 20, height: 20)
                    .accessibilityLabel("Adding request to current task")
            } else {
                Button { state.sendQueuedRequestNow(id: request.id) } label: {
                    Image(systemName: "arrow.turn.up.right").font(.system(size: 11, weight: .medium))
                        .scaleEffect(x: 1, y: -1).frame(width: 20, height: 20)
                }
                .buttonStyle(.plain).foregroundStyle(Palette.muted)
                .keyboardShortcut(isNext ? KeyboardShortcut(.return, modifiers: .command) : nil)
                .disabled(!state.canSteerQueuedRequests || isPreparing || state.editingQueuedRequestID != nil)
                .help(isNext ? "Add to current request (⌘Return)" : "Add to current request")
                .accessibilityLabel("Add queued request to current request")
            }
            if !isEditing {
                Button { beginEditing() } label: { Image(systemName: "pencil").font(.system(size: 10)).frame(width: 20, height: 20) }
                    .buttonStyle(.plain).foregroundStyle(Palette.muted).disabled(!editable)
                    .help("Edit queued request").accessibilityLabel("Edit queued request")
            }
            Button { state.removeQueuedRequest(id: request.id) } label: {
                Image(systemName: "xmark").font(.system(size: 10)).frame(width: 20, height: 20)
            }
            .buttonStyle(.plain).foregroundStyle(Palette.muted).disabled(isSending)
            .help("Remove queued request").accessibilityLabel("Remove queued request")
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.raised.opacity(0.6), in: RoundedRectangle(cornerRadius: 7))
        .overlay(alignment: dropEdge == .after ? .bottom : .top) {
            if dropEdge != nil { RoundedRectangle(cornerRadius: 1).fill(Palette.accent).frame(height: 2) }
        }
        .background(GeometryReader { geometry in
            Color.clear.onAppear { rowHeight = geometry.size.height }
                .onChange(of: geometry.size.height) { _, height in rowHeight = height }
        })
        .onDrop(of: [ProjectRequestQueueDrag.type], delegate: ProjectQueueDropDelegate(
            state: state, beforeID: request.id, afterID: nextID, height: rowHeight, dropEdge: $dropEdge))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var dragHandle: some View {
        let handle = Image(systemName: "line.3.horizontal").font(.system(size: 10, weight: .medium))
            .foregroundStyle(Palette.muted.opacity(canReorder ? 0.9 : 0.35))
            .frame(width: 16, height: 20).contentShape(Rectangle())
            .help("Drag to reorder queued requests").accessibilityLabel("Reorder queued request")
        if canReorder {
            handle.onDrag {
                ProjectRequestQueueDrag.provider(projectSessionID: state.projectEditingID, requestID: request.id)
            }
            .onHover { hovering in if hovering { NSCursor.openHand.set() } else { NSCursor.arrow.set() } }
            .accessibilityAction(named: Text("Move earlier")) { moveEarlier() }
            .accessibilityAction(named: Text("Move later")) { moveLater() }
        } else { handle }
    }

    /// Every queued request is two laid-out lines high, whatever its text or
    /// attachments. `lineLimit(2, reservesSpace: true)` reserves slightly less.
    private var requestText: some View {
        Text(verbatim: " \n ").font(.system(size: 11)).hidden()
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            .overlay(alignment: .topLeading) {
                Text(summary).font(.system(size: 11)).lineLimit(2).multilineTextAlignment(.leading)
            }
    }

    private var attachmentIndicator: some View {
        HStack(spacing: 1) {
            Image(systemName: "paperclip")
            if attachments.count > 1 { Text(attachments.count.formatted()).monospacedDigit() }
        }
        .font(.system(size: 10)).foregroundStyle(Palette.muted).frame(minWidth: 20, minHeight: 20)
        .help(attachments.map(\.name).joined(separator: "\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(attachments.count == 1 ? "1 attached file" : "\(attachments.count) attached files")
        .accessibilityValue(attachments.map(\.name).joined(separator: ", "))
    }

    private var attachments: [SourceAttachment] { request.attachments ?? [] }

    private var summary: String { request.content.isEmpty ? attachmentSummary : request.content }

    private var attachmentSummary: String {
        if attachments.count == 1 { return attachments[0].name }
        return "\(attachments.count) attached files"
    }

    private func beginEditing() {
        guard editable else { return }
        state.beginEditingQueuedRequest(id: request.id)
    }

    private func moveEarlier() {
        guard let index = state.queuedRequests.firstIndex(where: { $0.id == request.id }), index > 0 else { return }
        state.moveQueuedRequest(id: request.id, beforeID: state.queuedRequests[index - 1].id)
    }

    private func moveLater() {
        guard let index = state.queuedRequests.firstIndex(where: { $0.id == request.id }), index + 1 < state.queuedRequests.count else { return }
        let before = state.queuedRequests.dropFirst(index + 2).first?.id
        state.moveQueuedRequest(id: request.id, beforeID: before)
    }
}

enum ProjectRequestQueueDrag {
    static let type = UTType(exportedAs: "studio.lad.queued-request")

    struct Payload: Codable, Sendable, Equatable {
        var projectSessionID: UUID
        var requestID: UUID
    }

    static func provider(projectSessionID: UUID, requestID: UUID) -> NSItemProvider {
        let provider = NSItemProvider()
        let data = try? JSONEncoder().encode(Payload(projectSessionID: projectSessionID, requestID: requestID))
        provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .ownProcess) { completion in
            completion(data, nil)
            return nil
        }
        return provider
    }

    static func requestID(from data: Data, projectSessionID: UUID) -> UUID? {
        guard data.count <= 1_024, let value = try? JSONDecoder().decode(Payload.self, from: data),
              value.projectSessionID == projectSessionID else { return nil }
        return value.requestID
    }
}

private enum ProjectQueueDropEdge { case before, after }

private struct ProjectQueueDropDelegate: DropDelegate {
    let state: AppState
    let beforeID: UUID
    let afterID: UUID?
    let height: CGFloat
    @Binding var dropEdge: ProjectQueueDropEdge?

    func validateDrop(info: DropInfo) -> Bool {
        state.editingQueuedRequestID == nil && info.hasItemsConforming(to: [ProjectRequestQueueDrag.type]) &&
            !info.hasItemsConforming(to: [UTType.fileURL])
    }

    func dropEntered(info: DropInfo) { updateEdge(info) }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard validateDrop(info: info) else { return DropProposal(operation: .forbidden) }
        updateEdge(info)
        return DropProposal(operation: .move)
    }
    func dropExited(info: DropInfo) { dropEdge = nil }

    func performDrop(info: DropInfo) -> Bool {
        guard validateDrop(info: info), let provider = info.itemProviders(for: [ProjectRequestQueueDrag.type]).first else { return false }
        let target = info.location.y >= height / 2 ? afterID : beforeID
        let session = state.projectEditingID
        dropEdge = nil
        provider.loadDataRepresentation(forTypeIdentifier: ProjectRequestQueueDrag.type.identifier) { [weak state] data, _ in
            guard let data else { return }
            Task { @MainActor in
                guard let state, state.projectEditingID == session,
                      let id = ProjectRequestQueueDrag.requestID(from: data, projectSessionID: session),
                      state.isSendingQueuedRequestID != id, state.editingQueuedRequestID == nil else { return }
                state.moveQueuedRequest(id: id, beforeID: target)
            }
        }
        return true
    }

    private func updateEdge(_ info: DropInfo) {
        guard validateDrop(info: info) else { dropEdge = nil; return }
        dropEdge = info.location.y >= height / 2 ? .after : .before
    }
}
