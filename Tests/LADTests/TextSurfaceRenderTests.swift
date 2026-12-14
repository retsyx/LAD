import AppKit
import SwiftUI
import XCTest
@testable import LAD

/// LAD's Markdown text surfaces drawn as they ship, a conversation message and
/// a Library document's pane, checked by their pixels.
@MainActor
final class TextSurfaceRenderTests: XCTestCase {
    /// Every Markdown feature LAD formats.
    static let markdownFeatures = """
    # Heading one

    ## Heading two

    ### Heading three

    #### Heading four

    ##### Heading five

    ###### Heading six

    A paragraph with **bold**, *emphasis*, ***both***, ~~struck~~, `inline code`, a [link](https://example.com) and an image ![a bracket](bracket.png). A long inline code span `~/projects/Enclosure/exports/with/a/very/long/path/that/wraps/onto/the/next/line.step` wraps.
    Lines of a paragraph
    join together.

    - Item one
    - Item two with `code` and **bold**
      - Nested item
        - Deeper item with text long enough to wrap onto a second line, to check the hanging indent of nested items.
    - Item three

      A second paragraph in item three.

      ```
      code in a list item
      ```

    1. First
    2. Second
       1. Nested ordered
    3. Third, with text long enough to wrap onto a second line, to check the hanging indent of ordered items.

    > A quote with `code` and **bold**, long enough to wrap onto a second line in a narrow pane.
    >
    > > A nested quote.
    >
    > - A list in a quote
    >
    > ```
    > code in a quote
    > ```
    >
    > | Quoted | Table |
    > |:--|--:|
    > | Lid | 32 g |

    ```python
    result = (cq.Workplane("XY").box(10, 20, 3)
              .faces(">Z").hole(2))  # a comment wider than a narrow pane, so it wraps
    ```

    | Part | Material | Mass | Notes |
    |:--|:--|--:|:--|
    | Lid | PETG | 32 g | Printed upside down with `0.2 mm` layers and a note long enough to wrap |
    | Base | PETG | 61 g | |

    | Row | Fastener | Seat |
    |--:|:--|:--|
    \((1...24).map { "| \($0) | M3 × \($0 + 4) screw | Heat-set insert \($0)\($0 == 12 ? ", with a note long enough to wrap in a narrow pane" : "") |" }.joined(separator: "\n"))

    ---

    - A list item with a table:

      | A | B |
      |---|---|
      | 1 | 2 |

    - [ ] A task
    - [x] A done task

    Final paragraph.
    """

    // MARK: Text backgrounds

    /// Text whose backgrounds can be told apart from everything else: clear
    /// letters, and blank runs to highlight on two lines.
    private static let sentinel: (text: NSAttributedString, background: NSRange, found: NSRange) = {
        let string = "Find      this\nand      that"
        let text = NSMutableAttributedString(string: string, attributes: [.font: ConversationText.font, .foregroundColor: NSColor.clear])
        let background = NSRange(location: 4, length: 6)
        text.addAttribute(.backgroundColor, value: NSColor.red, range: background)
        return (text, background, NSRange(location: 18, length: 6))
    }()

    /// Inline code and found text show exactly where they are laid out.
    func testConversationTextBackgroundsDrawUnderTheirText() throws {
        let sentinel = Self.sentinel
        let (window, view) = try message(sentinel.text, width: 300, highlights: [sentinel.found], current: sentinel.found)
        defer { window.close() }
        try assertBackgrounds(of: view, in: window, [(sentinel.background, .red), (sentinel.found, NSColor(Palette.accent))])
    }

    /// Inline code and found text show exactly where they are laid out, past
    /// the margin around the document.
    func testLibraryDocumentTextBackgroundsDrawUnderTheirText() throws {
        let sentinel = Self.sentinel
        let (window, view) = reader(sentinel.text, size: NSSize(width: 300, height: 160))
        defer { window.close() }
        XCTAssertNotEqual(view.textContainerOrigin, .zero, "The pane keeps a margin around the document.")
        view.highlight([sentinel.found], current: sentinel.found)
        try assertBackgrounds(of: view, in: window, [(sentinel.background, .red), (sentinel.found, NSColor(Palette.accent))])
    }

    /// Each range shows its color at the middle of each of its lines, and
    /// its color shows nowhere else.
    private func assertBackgrounds(of view: ConversationTextView, in window: NSWindow, _ ranges: [(NSRange, NSColor)],
                                   file: StaticString = #filePath, line: UInt = #line) throws {
        let backdrop = try XCTUnwrap(window.contentView)
        let image = try render(backdrop)
        for (range, color) in ranges {
            let expected = try highlights(of: range, in: view, on: backdrop).map { image.pixels(of: $0, in: backdrop) }
            XCTAssertFalse(expected.isEmpty, file: file, line: line)
            for rect in expected {
                XCTAssertTrue(image.shows(color, x: Int(rect.midX), y: Int(rect.midY)), "\(range) shows at \(rect).", file: file, line: line)
            }
            let stray = image.points(showing: color).filter { point in !expected.contains { $0.insetBy(dx: -1, dy: -1).contains(point) } }
            XCTAssertTrue(stray.isEmpty, "\(range) also shows at \(stray.prefix(3)).", file: file, line: line)
        }
    }

    /// A conversation message shows its tables' borders whole, wherever its
    /// tables are and however wide.
    func testConversationTablesShowTheirBordersWhole() throws {
        let alone = "| A | B |\n|---|---|\n| 1 | 2 |"
        let among = """
        \(alone)

        A table as wide as the message, with text after it:

        | Part | Notes |
        |---|---|
        | Lid | A note long enough to wrap in the message, so that its table is as wide as the message |

        After.

        | Last | Table |
        |---|---|
        | 3 | 4 |
        """
        for markdown in [alone, among] {
            let text = NSMutableAttributedString(attributedString: ConversationMarkdown.format(markdown))
            let all = NSRange(location: 0, length: text.length)
            text.addAttribute(.foregroundColor, value: NSColor.clear, range: all)
            var tables: [[(cell: NSTextTableBlock, characters: NSRange)]] = []
            text.enumerateAttribute(.paragraphStyle, in: all) { value, range, _ in
                guard let cell = (value as? NSParagraphStyle)?.textBlocks.last as? NSTextTableBlock else { return }
                cell.setBorderColor(.red)
                cell.backgroundColor = nil
                if cell.startingRow == 0, cell.startingColumn == 0 { tables.append([]) }
                tables[tables.count - 1].append((cell, range))
            }
            let (window, view) = try message(text, width: 300)
            defer { window.close() }
            let backdrop = try XCTUnwrap(window.contentView)
            let manager = try XCTUnwrap(view.layoutManager)
            let origin = view.textContainerOrigin
            for scale: CGFloat in [1, 2] {
                let image = try render(backdrop, scale: scale)
                /// Whether a border a point wide, centered on an edge, shows across
                /// its whole width at a place along the edge: on every pixel whose
                /// center it covers, since at 1x it can lie across two pixels.
                func showsBorder(across edge: CGFloat, at along: CGFloat, vertical: Bool) -> Bool {
                    let band = vertical ? NSRect(x: edge - 0.5, y: along, width: 1, height: 0) : NSRect(x: along, y: edge - 0.5, width: 0, height: 1)
                    let pixels = image.pixels(of: view.convert(band, to: backdrop), in: backdrop)
                    let (low, high, limit) = vertical ? (pixels.minX, pixels.maxX, image.pixelsWide) : (pixels.minY, pixels.maxY, image.pixelsHigh)
                    let across = Int((low - 0.5).rounded(.up))..<Int((high - 0.5).rounded(.up))
                    guard low >= 0, high <= CGFloat(limit), !across.isEmpty else { return false }
                    let line = Int(vertical ? pixels.minY : pixels.minX)
                    return across.allSatisfy { image.shows(.red, x: vertical ? $0 : line, y: vertical ? line : $0) }
                }
                for (index, table) in tables.enumerated() {
                    let frame = table.map {
                        manager.boundsRect(for: $0.cell, glyphRange: manager.glyphRange(forCharacterRange: $0.characters, actualCharacterRange: nil))
                    }.reduce(NSRect.null) { $0.union($1) }.offsetBy(dx: origin.x, dy: origin.y)
                    let name = "Table \(index) of \(tables.count) at \(Int(scale))x"
                    XCTAssertTrue(showsBorder(across: frame.minX, at: frame.midY, vertical: true), "\(name) shows its left border.")
                    XCTAssertTrue(showsBorder(across: frame.maxX, at: frame.midY, vertical: true), "\(name) shows its right border.")
                    XCTAssertTrue(showsBorder(across: frame.minY, at: frame.midX, vertical: false), "\(name) shows its top border.")
                    XCTAssertTrue(showsBorder(across: frame.maxY, at: frame.midX, vertical: false), "\(name) shows its bottom border.")
                }
            }
        }
    }

    // MARK: Selection

    /// A selection dragged across list items shows on every line it covers,
    /// and nowhere else, as the window keeps it after drawing only what changed.
    func testDraggedSelectionShowsOnEveryLine() throws {
        TestScreen.hold()
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("Dragging needs a window server.") }
        let markdown = """
        - The case is printed, and the user checks real printed parts against the drawings.
        - Visible flaws on the outside matter: counterbores breaking through the bevel were raised as problems.
        - The board is the project in `~/projects/Remote/hardware/board` and is exported again for each update.
        - The exporter draws the board body without copper and solder mask.
        """
        let (window, view) = reader(ConversationMarkdown.format(markdown, reflowing: true), size: NSSize(width: 480, height: 360))
        defer { window.close() }
        window.orderFront(nil)
        let backdrop = try XCTUnwrap(window.contentView)
        backdrop.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let before = try renderLayers(backdrop)

        let text = view.string as NSString
        let start = text.range(of: "user checks"), end = text.range(of: "exported again")
        try drag(in: view, from: point(at: start.location, in: view), to: point(at: NSMaxRange(end), in: view))
        let selected = view.selectedRange()
        XCTAssertEqual(selected, NSRange(location: start.location, length: NSMaxRange(end) - start.location))
        let after = try renderLayers(backdrop)

        let expected = try highlights(of: selected, in: view, on: backdrop).map { after.pixels(of: $0, in: backdrop) }
        XCTAssertGreaterThanOrEqual(expected.count, 5, "The selection covers several lines.")
        let changed = after.points(differingFrom: before, by: 2)
        let stray = changed.filter { point in !expected.contains { $0.insetBy(dx: -2, dy: -2).contains(point) } }
        XCTAssertTrue(stray.isEmpty, "The selection shows outside its text, at \(stray.prefix(3)).")
        for rect in expected where rect.width > 12 {
            let covered = changed.filter { rect.contains($0) }.count
            XCTAssertGreaterThan(Double(covered), 0.4 * Double(rect.width * rect.height), "The selection shows across \(rect).")
        }
    }

    /// Where a character's glyph is, in the text view.
    private func point(at character: Int, in view: NSTextView) throws -> NSPoint {
        let manager = try XCTUnwrap(view.layoutManager), container = try XCTUnwrap(view.textContainer)
        let glyphs = manager.glyphRange(forCharacterRange: NSRange(location: character, length: 1), actualCharacterRange: nil)
        let rect = manager.boundingRect(forGlyphRange: glyphs, in: container)
        return NSPoint(x: rect.minX + view.textContainerOrigin.x + 1, y: rect.midY + view.textContainerOrigin.y)
    }

    /// Presses the mouse at one point and drags it to another in steps, as a
    /// person does, letting the view redraw what changes at each step.
    private func drag(in view: NSView, from start: NSPoint, to end: NSPoint) throws {
        let window = try XCTUnwrap(view.window)
        func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
        }
        let steps = 12
        for step in 1...steps {
            let fraction = CGFloat(step) / CGFloat(steps)
            let point = NSPoint(x: start.x + (end.x - start.x) * fraction, y: start.y + (end.y - start.y) * fraction)
            window.postEvent(try event(.leftMouseDragged, at: point), atStart: false)
        }
        window.postEvent(try event(.leftMouseUp, at: end), atStart: false)
        view.mouseDown(with: try event(.leftMouseDown, at: start))
        window.displayIfNeeded()
    }

    // MARK: Every feature

    /// Every Markdown feature in a conversation message and a Library
    /// document's pane, at narrow, middle and wide sizes, with and without
    /// everything selected. With `LAD_RENDER_DIR` set, the images are written
    /// there for review. With `LAD_RENDER_REFERENCE` set to a folder another
    /// build wrote, an image that differs from its namesake fails.
    func testMarkdownFeaturesRender() throws {
        let environment = ProcessInfo.processInfo.environment
        let output = environment["LAD_RENDER_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let reference = environment["LAD_RENDER_REFERENCE"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let output { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }
        func review(_ name: String, _ image: NSBitmapImageRep) throws {
            if let output {
                try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("\(name).png"))
            }
            guard let reference else { return }
            let file = reference.appendingPathComponent("\(name).png")
            guard let data = try? Data(contentsOf: file), let expected = NSBitmapImageRep(data: data) else {
                return XCTFail("\(name): no reference image at \(file.path).")
            }
            let shown = try XCTUnwrap(image.representation(using: .png, properties: [:]).flatMap(NSBitmapImageRep.init(data:)))
            guard shown.pixelsWide == expected.pixelsWide, shown.pixelsHigh == expected.pixelsHigh else {
                return XCTFail("\(name): \(shown.pixelsWide)×\(shown.pixelsHigh) pixels, the reference \(expected.pixelsWide)×\(expected.pixelsHigh).")
            }
            let differing = shown.points(differingFrom: expected).count
            XCTAssertEqual(differing, 0, "\(name): \(differing) pixels differ from the reference.")
        }

        for width: CGFloat in [360, 620, 1000] {
            let (window, view) = reader(ConversationMarkdown.format(Self.markdownFeatures, reflowing: true),
                                        size: NSSize(width: width, height: 400))
            defer { window.close() }
            let manager = try XCTUnwrap(view.layoutManager), container = try XCTUnwrap(view.textContainer)
            manager.ensureLayout(for: container)
            view.sizeToFit()
            window.setContentSize(NSSize(width: width, height: view.frame.height))
            let backdrop = try XCTUnwrap(window.contentView)
            try review("library-document-\(Int(width))", try render(backdrop))
            view.selectAll(nil)
            try review("library-document-\(Int(width))-selected", try render(backdrop))
        }
        let text = ConversationMarkdown.format(Self.markdownFeatures)
        let found = (text.string as NSString).ranges(of: "item")
        for width: CGFloat in [320, 440, 640] {
            let (window, view) = try message(text, width: width, highlights: found, current: found.first)
            defer { window.close() }
            let backdrop = try XCTUnwrap(window.contentView)
            try review("conversation-\(Int(width))", try render(backdrop))
            view.selectAll(nil)
            try review("conversation-\(Int(width))-selected", try render(backdrop))
        }
    }

    // MARK: Surfaces

    /// A Library document's pane as it ships, in a window of a size.
    private func reader(_ text: NSAttributedString, size: NSSize) -> (NSWindow, ProjectLibraryDocumentTextView) {
        let scroll = ProjectLibraryDocumentText.makeScrollView()
        let window = Self.window(size: size, showing: scroll)
        let view = scroll.documentView as! ProjectLibraryDocumentTextView
        view.show(text)
        return (window, view)
    }

    /// A conversation message as it ships, at a width.
    private func message(_ text: NSAttributedString, width: CGFloat, highlights: [NSRange] = [],
                         current: NSRange? = nil) throws -> (NSWindow, ConversationTextView) {
        let host = NSHostingView(rootView: ConversationMessageText(text: text, highlights: highlights, current: current)
            .frame(width: width, alignment: .leading))
        let window = Self.window(size: host.fittingSize, showing: host)
        host.layoutSubtreeIfNeeded()
        return (window, try XCTUnwrap(Self.find(ConversationTextView.self, in: host)))
    }

    /// A borderless window with the panes' background behind its content.
    private static func window(size: NSSize, showing content: NSView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        let backdrop = Backdrop(frame: NSRect(origin: .zero, size: size))
        content.frame = backdrop.bounds
        content.autoresizingMask = [.width, .height]
        backdrop.addSubview(content)
        window.contentView = backdrop
        return window
    }

    private final class Backdrop: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSColor(Palette.background).setFill()
            dirtyRect.fill()
        }
    }

    private static func find<View: NSView>(_ type: View.Type, in view: NSView) -> View? {
        if let found = view as? View { return found }
        return view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    /// Where a range's highlights are laid out, in another view.
    private func highlights(of range: NSRange, in view: NSTextView, on other: NSView) throws -> [NSRect] {
        let manager = try XCTUnwrap(view.layoutManager as? ConversationLayoutManager)
        let origin = view.textContainerOrigin
        return manager.highlightRects(for: range).map { view.convert($0.offsetBy(dx: origin.x, dy: origin.y), to: other) }
    }

    // MARK: Images

    /// The view drawn whole, at its window's scale or another.
    private func render(_ view: NSView, scale: CGFloat? = nil) throws -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        var image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        if let scale {
            let scaled = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int((view.bounds.width * scale).rounded(.up)),
                pixelsHigh: Int((view.bounds.height * scale).rounded(.up)), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?.retagging(with: image.colorSpace))
            scaled.size = view.bounds.size
            image = scaled
        }
        view.cacheDisplay(in: view.bounds, to: image)
        return image
    }

    /// What the window keeps of the view, as drawn so far, without drawing it again.
    private func renderLayers(_ view: NSView) throws -> NSBitmapImageRep {
        let layer = try XCTUnwrap(view.layer)
        let scale = view.window?.backingScaleFactor ?? 2
        let context = try XCTUnwrap(CGContext(data: nil, width: Int(view.bounds.width * scale), height: Int(view.bounds.height * scale),
                                              bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: scale, y: scale)
        layer.render(in: context)
        return NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
    }
}

private extension NSString {
    func ranges(of word: String) -> [NSRange] {
        var ranges: [NSRange] = [], start = 0
        while true {
            let range = range(of: word, options: [], range: NSRange(location: start, length: length - start))
            guard range.location != NSNotFound else { return ranges }
            ranges.append(range)
            start = NSMaxRange(range)
        }
    }
}

/// An image's pixels, counted from its top left.
private extension NSBitmapImageRep {
    /// A rectangle in a view drawn whole into this image, in pixels.
    func pixels(of rect: NSRect, in view: NSView) -> CGRect {
        let scale = CGFloat(pixelsWide) / view.bounds.width
        let top = view.isFlipped ? rect.minY : view.bounds.height - rect.maxY
        return CGRect(x: rect.minX * scale, y: top * scale, width: rect.width * scale, height: rect.height * scale)
    }

    func color(x: Int, y: Int) -> (red: Int, green: Int, blue: Int) {
        let data = bitmapData!
        let offset = y * bytesPerRow + x * bitsPerPixel / 8 + (bitmapFormat.contains(.alphaFirst) ? 1 : 0)
        return (Int(data[offset]), Int(data[offset + 1]), Int(data[offset + 2]))
    }

    func shows(_ color: NSColor, x: Int, y: Int) -> Bool {
        guard let wanted = components(of: color) else { return false }
        return shows(wanted, x: x, y: y)
    }

    /// The pixels showing a color, at their centers.
    func points(showing color: NSColor) -> [CGPoint] {
        guard let wanted = components(of: color) else { return [] }
        var points: [CGPoint] = []
        for y in 0..<pixelsHigh {
            for x in 0..<pixelsWide where shows(wanted, x: x, y: y) { points.append(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)) }
        }
        return points
    }

    private func components(of color: NSColor) -> (red: Int, green: Int, blue: Int)? {
        color.usingColorSpace(colorSpace).map { (Int(($0.redComponent * 255).rounded()), Int(($0.greenComponent * 255).rounded()),
                                                Int(($0.blueComponent * 255).rounded())) }
    }

    private func shows(_ wanted: (red: Int, green: Int, blue: Int), x: Int, y: Int) -> Bool {
        let shown = color(x: x, y: y)
        return abs(shown.red - wanted.red) <= 3 && abs(shown.green - wanted.green) <= 3 && abs(shown.blue - wanted.blue) <= 3
    }

    /// The pixels that differ from another image of the same size by more
    /// than a tolerance in any channel, at their centers.
    func points(differingFrom other: NSBitmapImageRep, by tolerance: Int = 0) -> [CGPoint] {
        var points: [CGPoint] = []
        for y in 0..<pixelsHigh {
            let row = bitmapData! + y * bytesPerRow, otherRow = other.bitmapData! + y * other.bytesPerRow
            if bytesPerRow == other.bytesPerRow, bitmapFormat == other.bitmapFormat, memcmp(row, otherRow, bytesPerRow) == 0 { continue }
            for x in 0..<pixelsWide {
                let a = color(x: x, y: y), b = other.color(x: x, y: y)
                if abs(a.red - b.red) > tolerance || abs(a.green - b.green) > tolerance || abs(a.blue - b.blue) > tolerance {
                    points.append(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5))
                }
            }
        }
        return points
    }
}
