import SwiftUI

/// A message as the conversation shows it: its sender and time, its text,
/// and what it carries below the text.
struct ConversationMessageRow: View, Equatable {
    let state: AppState
    let message: ChatMessage
    /// The message's displayed text, which follows from the message.
    let text: NSAttributedString
    /// What the conversation's search found in it.
    var highlights: [ConversationSearchMatch]?
    /// The search's current match, when it is in this message.
    var current: ConversationSearchMatch?
    /// Marked for a moment as the message the conversation was asked to show.
    var isMarked = false
    let onPreview: (SourceAttachment) -> Void
    let onRevealLibraryDocument: (UUID) -> Void
    /// Reports whether the text has the keyboard, and with it any selection.
    var onTextFocus: ((Bool) -> Void)?

    /// Room around a request's contents, on its background.
    static let requestPadding: CGFloat = 13
    /// Room between a message's parts.
    static let partSpacing: CGFloat = 10
    /// The height of a message's first line, which its copy button sets.
    static let headerHeight: CGFloat = 20
    static let imagesHeight: CGFloat = 124
    /// The images that show side by side in the narrowest conversation.
    static let imagesShownWhole = 2

    static func padding(of message: ChatMessage) -> CGFloat { message.role == "user" ? requestPadding : 0 }

    /// The height of a message that carries nothing below its text but
    /// images and demonstrations, drawn with its text at a height.
    static func height(of message: ChatMessage, textHeight: CGFloat) -> CGFloat {
        var height = 2 * padding(of: message) + headerHeight + partSpacing + textHeight
        if message.attachments?.isEmpty == false { height += partSpacing + imagesHeight }
        if message.role == "assistant", let demonstrations = message.demonstrations, !demonstrations.isEmpty {
            height += partSpacing + ProjectDemonstrationResponseControls.height(of: demonstrations.count)
        }
        return height
    }

    nonisolated static func == (one: Self, other: Self) -> Bool {
        one.state === other.state && one.isMarked == other.isMarked && one.current == other.current &&
            one.highlights == other.highlights && one.message == other.message
    }

    var body: some View {
        // What search finds text in here, `ConversationSearch.titles` lists too.
        let found = ConversationSearchHighlights.byElement(highlights, current: current)
        VStack(alignment: .leading, spacing: Self.partSpacing) {
            HStack(spacing: 7) {
                Image(systemName: message.role == "user" ? "person.crop.circle" : message.role == "system" ? "exclamationmark.circle" : "sparkle")
                    .foregroundStyle(message.role == "assistant" ? Palette.accent : Palette.muted)
                Text(message.role == "user" ? "YOU" : message.role == "system" ? "STATUS" :
                     message.phase == "commentary" ? "UPDATE" : message.phase == "final_answer" ? "COMPLETE" : "LAD")
                    .font(.system(size: 9, weight: .semibold)).tracking(1.1).foregroundStyle(Palette.muted)
                Spacer()
                if message.role == "user" { RequestRevisionButton(state: state, message: message) }
                Text(message.date, style: .time).font(.system(size: 9)).foregroundStyle(Palette.muted.opacity(0.6))
                CopyButton(label: "Copy message", write: { [message, text] pasteboard in
                    ConversationCopy(message: message, displayed: text).write(to: pasteboard)
                })
            }
            ConversationMessageText(text: text, highlights: found[.text]?.ranges ?? [], current: found[.text]?.current, onFocus: onTextFocus)
                .id(ConversationSearchPartID(messageID: message.id, part: .text))
            if let attachments = message.attachments, !attachments.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    let images = attachments.filter(\.isImage)
                    if !images.isEmpty {
                        ScrollView(.horizontal) {
                            HStack(spacing: 4) {
                                ForEach(images) { attachment in
                                    PromptImageAttachmentView(attachment: attachment, onPreview: { onPreview(attachment) })
                                }
                            }
                        }.frame(height: Self.imagesHeight)
                    }
                    ForEach(attachments.filter { !$0.isImage }) { attachment in
                        HStack(alignment: .top, spacing: 4) {
                            DisclosureGroup {
                                ScrollView([.horizontal, .vertical]) {
                                    Text(attachment.content).font(.system(size: 10, design: .monospaced))
                                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                }.frame(maxHeight: 170).padding(.top, 6)
                            } label: {
                                Label {
                                    ConversationSearchTitle(attachment.name, highlights: found[.attachment(attachment.id)])
                                } icon: {
                                    Image(systemName: "doc.text")
                                }
                                .font(.system(size: 10)).foregroundStyle(Palette.accent)
                                .lineLimit(1).truncationMode(.middle)
                            }
                            CopyButton(text: attachment.content, label: "Copy \(attachment.name)")
                        }
                        .id(ConversationSearchPartID(messageID: message.id, part: .attachment(attachment.id)))
                    }
                }
            }
            if message.role == "assistant", let demonstrations = message.demonstrations, !demonstrations.isEmpty {
                ProjectDemonstrationResponseControls(state: state, messageID: message.id, demonstrations: demonstrations,
                                                     titleHighlights: found.demonstrationTitles)
                    .id(ConversationSearchPartID(messageID: message.id, part: .demonstrations))
            }
            if message.role == "assistant", let documents = message.libraryDocumentIDs, !documents.isEmpty {
                ProjectLibraryResponseDocuments(library: state.library, ids: documents, nameHighlights: found.documentNames,
                                                onReveal: onRevealLibraryDocument)
                    .id(ConversationSearchPartID(messageID: message.id, part: .documents))
            }
        }
        .padding(Self.padding(of: message))
        .background(message.role == "user" ? Palette.raised.opacity(0.65) : .clear, in: RoundedRectangle(cornerRadius: 9))
        .overlay {
            if isMarked { RoundedRectangle(cornerRadius: 9).strokeBorder(Palette.accent, lineWidth: 1.5) }
        }
    }
}

/// Shows the design version a request was made on, with the request's selection.
private struct RequestRevisionButton: View {
    let state: AppState
    let message: ChatMessage

    var body: some View {
        if state.canShowRequestRevision(message), let id = message.requestRevisionID {
            let name = state.revisionName(for: id)
            let hasSelection = message.requestView.map { $0.hasSelection && $0.revisionID == id } ?? false
            Button { state.showRequestRevision(messageID: message.id) } label: {
                ProjectRevisionChip(name: name, hasSelection: hasSelection)
                    .frame(maxWidth: 140)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(state.isWorking)
            .opacity(state.isWorking ? 0.5 : 1)
            .help(hasSelection ? "Show \(name) with this request's selection" : "Show \(name)")
            .accessibilityLabel(hasSelection ? "Show version \(name) with selection" : "Show version \(name)")
        }
    }
}

/// A part of a message that search scrolls to: its text, an attached
/// file's row, or its demonstrations or documents stacked together.
struct ConversationSearchPartID: Hashable {
    enum Part: Hashable {
        case text, attachment(UUID), demonstrations, documents
    }

    let messageID: UUID
    let part: Part
}
