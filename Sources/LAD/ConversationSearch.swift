import AppKit
import Observation

/// A design window's conversation search, shared by its header toggle, search
/// bar and Find menu commands. It is transient and never saved with the design.
@MainActor @Observable
final class ConversationSearchController {
    struct Step: Equatable {
        let id = UUID()
        let forward: Bool
    }

    private(set) var isVisible = false
    var query = ""
    var index = 0
    /// Matches in the window's current conversation, reported by its view.
    var matchCount = 0
    /// Requests the window's conversation handles once each.
    private(set) var focusRequest = 0
    private(set) var stepRequest: Step?

    var isActive: Bool { isVisible && ConversationSearch.isActive(query) }
    var canStep: Bool { isActive && matchCount > 0 }

    /// Shows the search bar and focuses its field.
    func show() {
        isVisible = true
        focusRequest &+= 1
    }

    /// Hiding ends the search, removing its highlights.
    func hide() {
        isVisible = false
        query = ""
        index = 0
        stepRequest = nil
    }

    func toggle() { isVisible ? hide() : show() }

    func step(forward: Bool) {
        guard canStep else { return }
        stepRequest = Step(forward: forward)
    }
}

/// A part of a conversation message that search finds text in: its own
/// text, or one of the titles it shows below that text.
enum ConversationSearchElement: Hashable {
    /// The message's displayed text.
    case text
    /// The name of an attached file.
    case attachment(UUID)
    /// The title of a response's demonstration, by its place among them.
    case demonstration(Int)
    /// The name of a library document a response lists.
    case document(UUID)
}

/// One occurrence of the search text in an element of a conversation
/// message, as the message displays it.
struct ConversationSearchMatch: Equatable {
    let messageID: UUID
    var element = ConversationSearchElement.text
    let range: NSRange
}

/// The search's matches in one element of a message: all of them, and the
/// current match when it is among them.
struct ConversationSearchHighlights: Equatable {
    var ranges: [NSRange] = []
    var current: NSRange?

    /// A message's matches by the element they are in.
    static func byElement(_ matches: [ConversationSearchMatch]?,
                          current: ConversationSearchMatch?) -> [ConversationSearchElement: ConversationSearchHighlights] {
        var highlights: [ConversationSearchElement: ConversationSearchHighlights] = [:]
        for match in matches ?? [] {
            highlights[match.element, default: ConversationSearchHighlights()].ranges.append(match.range)
            if match == current { highlights[match.element]?.current = match.range }
        }
        return highlights
    }
}

extension ConversationSearchHighlights {
    /// The matches in demonstration titles listed alone, by the catalog
    /// entry they are in.
    static func byEntry(_ matches: [ConversationSearchMatch],
                        current: ConversationSearchMatch?) -> [ProjectDemonstrationCatalog.Entry.ID: ConversationSearchHighlights] {
        var highlights: [ProjectDemonstrationCatalog.Entry.ID: ConversationSearchHighlights] = [:]
        for match in matches {
            guard case .demonstration(let place) = match.element else { continue }
            let entry = ProjectDemonstrationCatalog.Entry.ID(responseMessageID: match.messageID, index: place)
            highlights[entry, default: ConversationSearchHighlights()].ranges.append(match.range)
            if match == current { highlights[entry]?.current = match.range }
        }
        return highlights
    }
}

extension Dictionary where Key == ConversationSearchElement, Value == ConversationSearchHighlights {
    /// A response's highlights in its demonstrations' titles, by their place.
    var demonstrationTitles: [Int: ConversationSearchHighlights] {
        reduce(into: [:]) { titles, entry in
            if case .demonstration(let place) = entry.key { titles[place] = entry.value }
        }
    }

    /// A response's highlights in its library documents' names, by document.
    var documentNames: [UUID: ConversationSearchHighlights] {
        reduce(into: [:]) { names, entry in
            if case .document(let id) = entry.key { names[id] = entry.value }
        }
    }
}

/// Finds text in a design conversation. Search is a transient per-window view
/// state; it never changes or saves the design.
enum ConversationSearch {
    private static let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    /// Whitespace alone would highlight every gap between words.
    static func isActive(_ query: String) -> Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Non-overlapping matches of what messages display, in conversation
    /// order: each message's text, then the titles below it as
    /// `titles(of:in:)` lists them. Markdown syntax an agent message hides
    /// is not part of its text.
    static func matches(in messages: [ChatMessage], for query: String, library: ProjectLibrary = ProjectLibrary(),
                        displayedText: (ChatMessage) -> String) -> [ConversationSearchMatch] {
        guard isActive(query) else { return [] }
        var matches: [ConversationSearchMatch] = []
        for message in messages {
            for (element, text) in [(.text, displayedText(message))] + titles(of: message, in: library) {
                matches += ranges(of: query, in: text).map { ConversationSearchMatch(messageID: message.id, element: element, range: $0) }
            }
        }
        return matches
    }

    /// Non-overlapping matches in the demonstration titles a catalog lists,
    /// in its order, for the conversation while it lists them alone.
    static func matches(in catalog: ProjectDemonstrationCatalog, for query: String) -> [ConversationSearchMatch] {
        guard isActive(query) else { return [] }
        return catalog.entries.flatMap { entry in
            ranges(of: query, in: entry.demonstration.title).map {
                ConversationSearchMatch(messageID: entry.responseMessageID, element: .demonstration(entry.index), range: $0)
            }
        }
    }

    private static func ranges(of query: String, in text: String) -> [NSRange] {
        let text = text as NSString
        var ranges: [NSRange] = [], start = 0
        while start < text.length {
            let range = text.range(of: query, options: options, range: NSRange(location: start, length: text.length - start))
            guard range.location != NSNotFound, range.length > 0 else { break }
            ranges.append(range)
            start = NSMaxRange(range)
        }
        return ranges
    }

    /// The titles a message shows below its text, in the order it draws
    /// them: the names of its attached files, except images, which show no
    /// name; a response's demonstration titles; and the names of the library
    /// documents a response lists, as the library names them now.
    static func titles(of message: ChatMessage, in library: ProjectLibrary) -> [(element: ConversationSearchElement, text: String)] {
        var titles: [(element: ConversationSearchElement, text: String)] = (message.attachments ?? []).filter { !$0.isImage }
            .map { (.attachment($0.id), $0.name) }
        guard message.role == "assistant" else { return titles }
        titles += (message.demonstrations ?? []).enumerated().map { (.demonstration($0.offset), $0.element.title) }
        titles += library.documents(message.libraryDocumentIDs ?? []).map { (.document($0.id), $0.name) }
        return titles
    }

    /// The adjacent match, wrapping at either end of the conversation.
    static func step(from index: Int, count: Int, forward: Bool) -> Int {
        guard count > 0 else { return 0 }
        return ((index + (forward ? 1 : -1)) % count + count) % count
    }

    /// The vertical center of a row as a fraction of the height of a stack
    /// of `count` rows alike, so scrolling can reveal a match in one of them.
    static func verticalFraction(ofRow row: Int, among count: Int) -> CGFloat {
        guard count > 0 else { return 0 }
        return min(max((CGFloat(row) + 0.5) / CGFloat(count), 0), 1)
    }

    /// The vertical center of the match's wrapped line as a fraction of the
    /// text's height, so scrolling can reveal matches inside long messages.
    static func verticalFraction(of range: NSRange, in text: NSAttributedString, width: CGFloat) -> CGFloat {
        guard width > 0, text.length > 0 else { return 0 }
        let layout = ConversationTextLayout(text, width: width)
        let height = layout.manager.usedRect(for: layout.container).height
        let glyphs = layout.manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        guard height > 0, glyphs.location < layout.manager.numberOfGlyphs else { return 0 }
        let line = layout.manager.lineFragmentUsedRect(forGlyphAt: glyphs.location, effectiveRange: nil)
        return min(max(line.midY / height, 0), 1)
    }
}
