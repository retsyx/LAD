import AppKit
import SwiftUI

/// How the conversation shows message text. Agents write markdown; user
/// requests and status messages show exactly as written. Fonts and colors
/// are made once: making them is slow, and only one thread at a time can.
enum ConversationText {
    static let font: NSFont = NSFont.systemFont(ofSize: 12)
    static let lineSpacing: CGFloat = 5
    static let color: NSColor = NSColor(Color.white.opacity(0.85))
    static let quoteColor: NSColor = NSColor(Palette.muted)
    static let quoteBorder: NSColor = NSColor(Color.white.opacity(0.2))
    static let ruleColor: NSColor = NSColor(Color.white.opacity(0.15))
    static let codeFont: NSFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    static let codeBackground: NSColor = NSColor(Color.white.opacity(0.07))
    static let codeLineSpacing: CGFloat = 3
    static let codePadding: CGFloat = 7
    static let tableHeaderBackground: NSColor = NSColor(Color.white.opacity(0.05))
    static let tableLineSpacing: CGFloat = 2

    static func attributedText(for message: ChatMessage) -> NSAttributedString {
        message.role == "assistant" ? ConversationMarkdown.format(message.content) : plain(message.content)
    }

    static func plain(_ text: String) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        style.lineBreakStrategy = .standard
        return NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }
}

/// Text laid out at a width as the conversation lays it out.
struct ConversationTextLayout {
    let storage: NSTextStorage
    let manager: NSLayoutManager
    let container: NSTextContainer
    /// Each table's last cell, which reaches its right and bottom edges.
    private let lastCells: [(cell: NSTextTableBlock, characters: NSRange)]

    init(_ text: NSAttributedString, width: CGFloat) {
        storage = NSTextStorage(attributedString: text)
        manager = ConversationLayoutManager()
        container = NSTextContainer(size: NSSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        var lastCells: [ObjectIdentifier: (NSTextTableBlock, NSRange)] = [:]
        text.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let cell = (value as? NSParagraphStyle)?.textBlocks.last as? NSTextTableBlock else { return }
            lastCells[ObjectIdentifier((cell.table as? ConversationTable)?.first ?? cell.table)] = (cell, range)
        }
        self.lastCells = Array(lastCells.values)
        manager.ensureLayout(for: container)
    }

    /// The text's size at a width: as wide as its widest line, like SwiftUI
    /// text, and as wide and tall as its tables' outer borders, which reach
    /// past the text in their cells.
    func size(width: CGFloat) -> CGSize {
        container.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        manager.ensureLayout(for: container)
        var used = manager.usedRect(for: container)
        for (cell, characters) in lastCells {
            let bounds = manager.boundsRect(for: cell, glyphRange: manager.glyphRange(forCharacterRange: characters, actualCharacterRange: nil))
            // A cell's border straddles its edge.
            used = used.union(NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width + cell.width(for: .border, edge: .maxX) / 2,
                                     height: bounds.height + cell.width(for: .border, edge: .maxY) / 2))
        }
        return CGSize(width: ceil(used.maxX), height: ceil(used.maxY))
    }
}

/// Each message's displayed text, formatted once per content change.
@MainActor
final class ConversationTextCache {
    private var entries: [UUID: (content: String, text: NSAttributedString)] = [:]

    func text(for message: ChatMessage) -> NSAttributedString {
        if let entry = entries[message.id], entry.content == message.content { return entry.text }
        let text = ConversationText.attributedText(for: message)
        entries[message.id] = (message.content, text)
        return text
    }

    /// Forgets messages no longer in the conversation.
    func keep(_ messages: [ChatMessage]) {
        guard entries.count > messages.count else { return }
        let ids = Set(messages.map(\.id))
        entries = entries.filter { ids.contains($0.key) }
    }
}

/// One message's text. A read-only AppKit text view lays out tables, code
/// blocks and list indents, and behaves like selectable SwiftUI text.
struct ConversationMessageText: NSViewRepresentable {
    let text: NSAttributedString
    var highlights: [NSRange] = []
    var current: NSRange?

    func makeNSView(context: Context) -> ConversationTextView { ConversationTextView() }

    func updateNSView(_ view: ConversationTextView, context: Context) {
        view.show(text)
        view.highlight(highlights, current: current)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: ConversationTextView, context: Context) -> CGSize? {
        view.size(fitting: proposal.width)
    }
}

class ConversationTextView: NSTextView {
    /// A text view does not own the text system it is given.
    private var ownedStorage: NSTextStorage?
    private var shown: NSAttributedString?
    /// An agent's text, which copies as markdown and formatting.
    private var hasMarkdown = false
    private var highlighted: (ranges: [NSRange], current: NSRange?) = ([], nil)
    /// Sizes measured for proposed widths since the text last changed. SwiftUI
    /// asks about several widths before placing the text at one of them.
    private var fitted: [(width: CGFloat, size: CGSize)] = []
    private var measuring: ConversationTextLayout?

    init() {
        let storage = NSTextStorage()
        let manager = ConversationLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        ownedStorage = storage
        super.init(frame: .zero, textContainer: container)
        isEditable = false
        isSelectable = true
        isRichText = true
        drawsBackground = false
        textContainerInset = .zero
        isVerticallyResizable = false
        isHorizontallyResizable = false
        usesFindBar = false
        usesFindPanel = false
        usesFontPanel = false
        usesRuler = false
        linkTextAttributes = [.foregroundColor: NSColor(Palette.accent), .cursor: NSCursor.pointingHand]
        // Drops land on the conversation, as they do around the text.
        unregisterDraggedTypes()
    }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ text: NSAttributedString) {
        guard text !== shown else { return }
        shown = text
        hasMarkdown = ConversationCopy.hasMarkdown(text)
        fitted = []
        measuring = nil
        highlighted = ([], nil)
        textStorage?.setAttributedString(text)
    }

    func highlight(_ ranges: [NSRange], current: NSRange?) {
        guard let manager = layoutManager, let storage = textStorage,
              ranges != highlighted.ranges || current != highlighted.current else { return }
        let all = NSRange(location: 0, length: storage.length)
        manager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: all)
        manager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: all)
        for range in ranges where NSMaxRange(range) <= storage.length {
            if range == current {
                manager.addTemporaryAttributes([.backgroundColor: NSColor(Palette.accent), .foregroundColor: NSColor(Palette.background)],
                                               forCharacterRange: range)
            } else {
                manager.addTemporaryAttributes([.backgroundColor: NSColor(Palette.accent.opacity(0.3))], forCharacterRange: range)
            }
        }
        highlighted = (ranges, current)
    }

    func size(fitting proposed: CGFloat?) -> CGSize {
        let width = proposed.flatMap { $0.isFinite ? max($0, 0) : nil } ?? CGFloat.greatestFiniteMagnitude
        if let entry = fitted.last(where: { $0.width == width }) { return entry.size }
        let layout = measuring ?? ConversationTextLayout(textStorage ?? NSAttributedString(), width: width)
        measuring = layout
        let size = layout.size(width: width)
        fitted.append((width, size))
        if fitted.count > 8 { fitted.removeFirst() }
        return size
    }

    /// Wraps the text at the width SwiftUI proposed for the size it placed.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard let container = textContainer else { return }
        let width = fitted.last(where: { $0.size == newSize })?.width ?? newSize.width - 2 * textContainerInset.width
        if container.size.width != width {
            container.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        }
    }

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { ConversationCopy.types(markdown: hasMarkdown) }

    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        selectionCopy.map { $0.write(to: pboard, types: types) } ?? false
    }

    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        selectionCopy.map { $0.write(to: pboard, types: [type], declare: false) } ?? false
    }

    private var selectionCopy: ConversationCopy? {
        guard let storage = textStorage else { return nil }
        let ranges = selectedRanges.map(\.rangeValue).filter { $0.length > 0 }
        return ranges.isEmpty ? nil : ConversationCopy(selection: ranges, in: storage)
    }

    /// Read-only text has nothing to check or substitute.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let menu = super.menu(for: event) else { return nil }
        let hidden: Set<String> = ["showGuessPanel:", "orderFrontSubstitutionsPanel:"]
        for item in menu.items where item.submenu?.items.contains(where: { $0.action.map { hidden.contains(NSStringFromSelector($0)) } ?? false }) == true {
            menu.removeItem(item)
        }
        // Leave no separator at either end or beside another.
        var previousSeparator = true
        for item in menu.items {
            if item.isSeparatorItem, previousSeparator { menu.removeItem(item) } else { previousSeparator = item.isSeparatorItem }
        }
        if let last = menu.items.last, last.isSeparatorItem { menu.removeItem(last) }
        return menu
    }

    /// One message shows a selection at a time, as with SwiftUI text.
    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        setSelectedRange(NSRange(location: selectedRange().location, length: 0))
        return true
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }

    override func accessibilityRoleDescription() -> String? { NSAccessibility.Role.staticText.description(with: nil) }
}

/// Highlights selections and found text like SwiftUI text: from the top
/// to the bottom of the font on each line, across only its text.
class ConversationLayoutManager: NSLayoutManager {
    /// Set while a text block draws its own borders and background.
    private var decoratingBlock = false
    /// Where the text container's origin draws in the view, past the view's inset.
    private var drawingOrigin = NSPoint.zero

    /// AppKit asks to redraw each line it lays out, and to find the area of
    /// one in a text block, such as a line of code, reads the block from its
    /// start. The view redraws whole instead, which draws only what shows.
    override func invalidateDisplay(forCharacterRange charRange: NSRange) {
        guard let storage = textStorage, charRange.location < storage.length,
              let style = storage.attribute(.paragraphStyle, at: charRange.location, effectiveRange: nil) as? NSParagraphStyle,
              !style.textBlocks.isEmpty else { return super.invalidateDisplay(forCharacterRange: charRange) }
        for container in textContainers { container.textView?.needsDisplay = true }
    }

    func decorateBlock(_ draw: () -> Void) {
        decoratingBlock = true
        defer { decoratingBlock = false }
        draw()
    }

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        drawingOrigin = origin
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
    }

    override func fillBackgroundRectArray(_ rectArray: UnsafePointer<NSRect>, count rectCount: Int,
                                          forCharacterRange charRange: NSRange, color: NSColor) {
        guard !decoratingBlock else {
            super.fillBackgroundRectArray(rectArray, count: rectCount, forCharacterRange: charRange, color: color)
            return
        }
        // Text backgrounds draw without antialiasing, which would round the
        // edges out to whole pixels.
        let context = NSGraphicsContext.current
        let antialiased = context?.shouldAntialias ?? true
        context?.shouldAntialias = true
        defer { context?.shouldAntialias = antialiased }
        color.setFill()
        let highlights = highlightRects(for: charRange).map { $0.offsetBy(dx: drawingOrigin.x, dy: drawingOrigin.y) }
        assert(Self.highlights(highlights, lieWithin: UnsafeBufferPointer(start: rectArray, count: rectCount)),
               "A highlight lies outside the area AppKit fills for its text.")
        for rect in highlights { rect.fill(using: .sourceOver) }
    }

    /// Whether each highlight lies within the rectangles AppKit fills for the
    /// same text, to within a point of rounding.
    static func highlights(_ highlights: [NSRect], lieWithin filled: UnsafeBufferPointer<NSRect>) -> Bool {
        highlights.allSatisfy { highlight in
            highlight.isEmpty || filled.contains { $0.insetBy(dx: -1, dy: -1).contains(highlight) }
        }
    }

    func highlightRects(for characters: NSRange) -> [NSRect] {
        guard let storage = textStorage else { return [] }
        let text = storage.string as NSString
        let glyphs = glyphRange(forCharacterRange: characters, actualCharacterRange: nil)
        var rects: [NSRect] = []
        enumerateLineFragments(forGlyphRange: glyphs) { fragment, used, _, lineGlyphs, _ in
            var range = NSIntersectionRange(lineGlyphs, glyphs)
            while range.length > 0 {
                let character = text.character(at: self.characterIndexForGlyph(at: NSMaxRange(range) - 1))
                guard character == 0x0A || character == 0x0D || character == 0x2028 || character == 0x2029 else { break }
                range.length -= 1
            }
            guard range.length > 0 else { return }
            var ascent: CGFloat = 0, descent: CGFloat = 0
            storage.enumerateAttribute(.font, in: self.characterRange(forGlyphRange: range, actualGlyphRange: nil)) { value, _, _ in
                let font = value as? NSFont ?? ConversationText.font
                ascent = max(ascent, font.ascender)
                descent = max(descent, -font.descender)
            }
            let start = self.location(forGlyphAt: range.location)
            let end = NSMaxRange(range) < NSMaxRange(lineGlyphs) ? fragment.minX + self.location(forGlyphAt: NSMaxRange(range)).x : used.maxX
            let baseline = fragment.minY + start.y
            rects.append(NSRect(x: fragment.minX + start.x, y: baseline - ascent, width: max(0, end - fragment.minX - start.x),
                                height: ascent + descent))
        }
        return rects
    }
}
