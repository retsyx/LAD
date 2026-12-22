import SwiftUI

/// A one-line title a conversation message shows below its text, such as a
/// demonstration's or a document's. It is plain text until the search finds
/// text in it, which it highlights as message text does. A title too long
/// for its room truncates as usual unless that would hide the current
/// match: then it shows its end, when the match shows there, or starts
/// shortly before the match.
struct ConversationSearchTitle: View {
    let title: String
    var highlights: ConversationSearchHighlights?
    @Environment(\.truncationMode) private var truncationMode

    /// How far back a title may start to show the word before a match, in
    /// UTF-16 units.
    static let maximumContext = 24
    private static let ellipsis = "…"

    init(_ title: String, highlights: ConversationSearchHighlights? = nil) {
        self.title = title
        self.highlights = highlights
    }

    var body: some View {
        if let highlights, !highlights.ranges.isEmpty {
            if let current = highlights.current {
                revealing(current, highlights)
            } else {
                Text(Shown(title, highlights).attributed)
            }
        } else {
            Text(title)
        }
    }

    /// The title showing the current match. The first way of showing it
    /// that has room is used; each but the last has room where its probe,
    /// the least it must show, fits on the line.
    private func revealing(_ current: NSRange, _ highlights: ConversationSearchHighlights) -> some View {
        let text = title as NSString
        let whole = Shown(title, highlights).attributed
        let start = min(current.location, text.length), end = min(NSMaxRange(current), text.length)
        let through = text.substring(to: end), onward = text.substring(from: start)
        let context = Self.contextStart(in: text, before: current)
        return ViewThatFits(in: .horizontal) {
            // All of it.
            Text(whole).fixedSize(horizontal: true, vertical: false)
            // Truncated as usual, where what stays includes the match.
            if truncationMode == .tail {
                offered(whole, where: through + Self.ellipsis, truncating: .tail)
            } else if truncationMode == .middle {
                // Each end keeps about half the room.
                offered(whole, where: through + Self.ellipsis + through, truncating: .middle)
                offered(whole, where: onward + Self.ellipsis + onward, truncating: .middle)
            }
            // Its end, where that reaches back to the match.
            offered(whole, where: Self.ellipsis + onward, truncating: .head)
            // From the word before the match,
            if context < start {
                offered(Shown(title, highlights, from: context).attributed,
                        where: (context > 0 ? Self.ellipsis : "") + text.substring(with: NSRange(location: context, length: end - context))
                            + Self.ellipsis,
                        truncating: .tail)
            }
            // or from the match.
            Text(Shown(title, highlights, from: start).attributed).truncationMode(.tail)
        }
        // Whatever part of it shows, it is still named by all of it.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isStaticText)
    }

    /// `shown` across the room there is, for `ViewThatFits` to use only
    /// where `probe` fits on the line.
    private func offered(_ shown: AttributedString, where probe: String, truncating mode: Text.TruncationMode) -> some View {
        ZStack(alignment: .leading) {
            Text(probe).hidden()
            Text(shown).truncationMode(mode).frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Where a title starts so that a match shows with the word before it:
    /// that word's start, or the match's own start when the word reaches
    /// further back than `maximumContext`.
    static func contextStart(in title: NSString, before match: NSRange) -> Int {
        let start = min(match.location, title.length), floor = max(0, start - maximumContext)
        func isSpace(_ index: Int) -> Bool {
            Unicode.Scalar(title.character(at: index)).map(CharacterSet.whitespacesAndNewlines.contains) ?? false
        }
        var index = start
        while index > floor, isSpace(index - 1) { index -= 1 }
        while index > floor, !isSpace(index - 1) { index -= 1 }
        return index == 0 || isSpace(index - 1) ? index : start
    }

    /// What a title shows of itself: all of it, or the rest of it from a
    /// place on behind an ellipsis, with the matches that lie in that.
    struct Shown: Equatable {
        var text: String
        var highlights: ConversationSearchHighlights

        init(_ title: String, _ highlights: ConversationSearchHighlights, from start: Int = 0) {
            guard start > 0 else {
                text = title
                self.highlights = highlights
                return
            }
            let rest = NSRange(location: start, length: max(0, (title as NSString).length - start))
            let lead = (ConversationSearchTitle.ellipsis as NSString).length
            func moved(_ range: NSRange) -> NSRange? {
                let kept = NSIntersectionRange(range, rest)
                return kept.length > 0 ? NSRange(location: kept.location - start + lead, length: kept.length) : nil
            }
            text = ConversationSearchTitle.ellipsis + (title as NSString).substring(with: rest)
            self.highlights = ConversationSearchHighlights(ranges: highlights.ranges.compactMap(moved),
                                                           current: highlights.current.flatMap(moved))
        }

        /// The text with its matches in the colors message text shows them in.
        var attributed: AttributedString {
            var attributed = AttributedString(text)
            for range in highlights.ranges {
                guard let found = Range(range, in: attributed) else { continue }
                if range == highlights.current {
                    attributed[found].swiftUI.backgroundColor = Palette.accent
                    attributed[found].swiftUI.foregroundColor = Palette.background
                } else {
                    attributed[found].swiftUI.backgroundColor = Palette.accent.opacity(0.3)
                }
            }
            return attributed
        }
    }
}
