import SwiftUI

/// The conversation's messages, stacked. Only those near the pane's visible
/// part are drawn: a message's views take far longer to make and lay out,
/// and more memory, than its text does. The others take exactly the room
/// they would drawn, so the conversation scrolls and shows its scroll bar as
/// if all were drawn, and drawing one never moves another.
struct ConversationMessages: View {
    let state: AppState
    let texts: ConversationTexts
    /// What the conversation's search found, by message.
    let highlights: [UUID: [ConversationSearchMatch]]
    let current: ConversationSearchMatch?
    /// The message marked for a moment as the one the conversation was asked to show.
    let marked: UUID?
    /// The message the conversation scrolls to, drawn wherever it is: only
    /// what is drawn can be scrolled to.
    let target: UUID?
    let onPreview: (SourceAttachment) -> Void
    let onRevealLibraryDocument: (UUID) -> Void

    /// Room between messages.
    static let spacing: CGFloat = 24

    var body: some View {
        ForEach(ConversationRun.runs(of: state.messages, maximumCount: ConversationRun.sectionCount)) { run in
            let rows = ConversationRunRows(
                state: state, texts: texts, run: run, isSection: run.isMeasured, highlights: highlights, current: current,
                marked: marked, target: target, onPreview: onPreview, onRevealLibraryDocument: onRevealLibraryDocument)
                .rows(of: run, isSection: run.isMeasured)
            if run.isMeasured {
                ConversationMeasuredRun(rows: rows).equatable()
            } else {
                rows.equatable()
            }
        }
    }
}

/// Consecutive messages, drawn or left out together. A message whose height
/// is not known without drawing it, or that the user can open a file or
/// scroll images in, is a run by itself and stays drawn. The conversation is
/// made of long runs, and one near its visible part of short ones, so that
/// neither a scroll nor a new message has to look at each of thousands.
struct ConversationRun: Identifiable, Equatable {
    var messages: [ChatMessage]
    /// Whether the messages' heights are known without drawing them.
    let isMeasured: Bool

    var id: UUID { messages[0].id }

    /// The most messages in a short run and in a long one.
    static let maximumCount = 4
    static let sectionCount = 128

    static func runs(of messages: [ChatMessage], maximumCount: Int = maximumCount) -> [ConversationRun] {
        var runs: [ConversationRun] = [], start = 0
        while start < messages.count {
            let isMeasured = Self.isMeasured(messages[start])
            var end = start + 1
            while isMeasured, end < messages.count, end - start < maximumCount, Self.isMeasured(messages[end]) { end += 1 }
            runs.append(ConversationRun(messages: Array(messages[start..<end]), isMeasured: isMeasured))
            start = end
        }
        return runs
    }

    static func isMeasured(_ message: ChatMessage) -> Bool {
        let attachments = message.attachments ?? []
        return attachments.allSatisfy(\.isImage) && attachments.count <= ConversationMessageRow.imagesShownWhole &&
            (message.libraryDocumentIDs ?? []).isEmpty
    }

    func contains(_ id: UUID) -> Bool { messages.contains { $0.id == id } }

    func values<Value>(in all: [UUID: Value]) -> [UUID: Value] {
        messages.reduce(into: [:]) { values, message in values[message.id] = all[message.id] }
    }

    /// The size the messages take drawn in a conversation of a width. A line
    /// of text, rounded up to a whole point, can reach a little past it.
    func size(texts: ConversationTexts, conversationWidth: CGFloat) -> CGSize {
        var size = CGSize(width: conversationWidth, height: CGFloat(messages.count - 1) * ConversationMessages.spacing)
        for message in messages {
            let text = texts.size(of: message.id, conversationWidth: conversationWidth)
            size.width = max(size.width, text.width + 2 * ConversationMessageRow.padding(of: message))
            size.height += ConversationMessageRow.height(of: message, textHeight: text.height)
        }
        return size
    }
}

/// A run's messages, drawn. A long run draws short ones, of which it leaves
/// out some in turn.
private struct ConversationRunRows: View, Equatable {
    let state: AppState
    let texts: ConversationTexts
    var run: ConversationRun
    /// A long run, which stays one while it has few messages, so that more
    /// arriving leave the views of those it has as they are.
    var isSection: Bool
    var highlights: [UUID: [ConversationSearchMatch]]
    var current: ConversationSearchMatch?
    var marked: UUID?
    var target: UUID?
    let onPreview: (SourceAttachment) -> Void
    let onRevealLibraryDocument: (UUID) -> Void
    var onTextFocus: ((Bool) -> Void)?

    nonisolated static func == (one: Self, other: Self) -> Bool {
        one.state === other.state && one.current == other.current && one.marked == other.marked && one.target == other.target &&
            one.highlights == other.highlights && one.run == other.run
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ConversationMessages.spacing) {
            if isSection {
                ForEach(ConversationRun.runs(of: run.messages)) { ConversationMeasuredRun(rows: rows(of: $0, isSection: false)).equatable() }
            } else {
                ForEach(run.messages) { message in
                    ConversationMessageRow(state: state, message: message, text: texts.text(for: message),
                                           highlights: highlights[message.id], current: current?.messageID == message.id ? current : nil,
                                           isMarked: marked == message.id, onPreview: onPreview,
                                           onRevealLibraryDocument: onRevealLibraryDocument, onTextFocus: onTextFocus)
                        .equatable()
                        .id(message.id)
                }
            }
        }
    }

    /// The rows of a part of the run, with what concerns its messages only.
    func rows(of part: ConversationRun, isSection: Bool) -> Self {
        var rows = self
        rows.run = part
        rows.isSection = isSection
        if !highlights.isEmpty { rows.highlights = part.values(in: highlights) }
        rows.current = current.flatMap { part.contains($0.messageID) ? $0 : nil }
        rows.marked = marked.flatMap { part.contains($0) ? $0 : nil }
        rows.target = target.flatMap { part.contains($0) ? $0 : nil }
        return rows
    }
}

/// A run whose height is known without drawing its messages, which it draws
/// while they are near the visible part of the conversation.
private struct ConversationMeasuredRun: View, Equatable {
    let rows: ConversationRunRows
    /// The text with the keyboard, which may have a selection to copy, stays
    /// drawn wherever the conversation scrolls.
    @State private var hasTextFocus = false
    /// VoiceOver moves through the messages themselves.
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverEnabled

    nonisolated static func == (one: Self, other: Self) -> Bool { one.rows == other.rows }

    var body: some View {
        ConversationRunLayout(texts: rows.texts, run: rows.run) {
            GeometryReader { geometry in
                Group {
                    if rows.target != nil || hasTextFocus || isVoiceOverEnabled || Self.isNearVisible(geometry) {
                        drawn.equatable()
                    } else {
                        ConversationOmittedRun(run: rows.run, texts: rows.texts).equatable()
                    }
                }
                // Messages drawn as they scroll into view do not fade in.
                .transition(.identity)
            }
        }
    }

    private var drawn: ConversationRunRows {
        var rows = rows
        rows.onTextFocus = { [report = rows.onTextFocus] in
            hasTextFocus = $0
            report?($0)
        }
        return rows
    }

    /// Whether the run is within a pane's height of what the pane shows.
    /// Read while the conversation lays out for a scroll, so the messages
    /// scrolled to draw with it.
    private static func isNearVisible(_ geometry: GeometryProxy) -> Bool {
        guard let visible = geometry.bounds(of: .scrollView) else { return true }
        return visible.minY - visible.height < geometry.size.height && visible.maxY + visible.height > 0
    }
}

/// Gives a run the size its messages take drawn at the proposed width. The
/// conversation asks for it at several widths each time its end moves.
private struct ConversationRunLayout: Layout {
    let texts: ConversationTexts
    let run: ConversationRun

    /// Sizes by width, forgotten when the run changes.
    func makeCache(subviews: Subviews) -> [CGFloat: CGSize] { [:] }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGFloat: CGSize]) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions().width
        if let known = cache[width] { return known }
        if cache.count >= 8 { cache = [:] }
        let size = run.size(texts: texts, conversationWidth: width)
        cache[width] = size
        return size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGFloat: CGSize]) {
        for subview in subviews {
            subview.place(at: bounds.origin, proposal: ProposedViewSize(width: proposal.width, height: bounds.height))
        }
    }
}

/// The room of messages out of view, which accessibility still reads.
private struct ConversationOmittedRun: View, Equatable {
    let run: ConversationRun
    let texts: ConversationTexts

    nonisolated static func == (one: Self, other: Self) -> Bool { one.run == other.run }

    var body: some View {
        Color.clear.accessibilityRepresentation {
            VStack(alignment: .leading, spacing: ConversationMessages.spacing) {
                ForEach(run.messages) { message in Text(verbatim: texts.text(for: message).string).lineLimit(1) }
            }
        }
    }
}
