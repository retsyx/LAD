import AppKit
import XCTest
@testable import LAD

/// A long document formats in pieces at once, and shows and copies exactly
/// as it does formatted whole.
final class MarkdownPiecesTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static let tricky = """
    Intro paragraph that
    wraps over lines.

    # Heading

    ```swift
    let a = 1

    Column zero inside the fence

    ~~~
    still code
    ```

    - Item one

      Continued after a blank line

    - Item two
        - Nested

    Paragraph after the list.

    1. First
    2. Second

    3. Third after a blank line

    Text

    > Quote line

    > Another quote

    <!-- a comment

    Column zero inside the comment
    -->

    <pre>
    preformatted

    Column zero inside pre
    </pre>

    | Part | Mass |
    |:--|--:|
    | Lid with a **long** name | 12 g |

    ---

    Setext heading
    ==============

        indented code

    Final *emphasis*
    and a [link](https://example.com).
    """

    func testPiecesShowAsTheWholeDoes() throws {
        let documents = [Self.tricky] + (try ["README.md", "BUILDING.md", "AGENTS.md"].map {
            try String(contentsOf: Self.root.appendingPathComponent($0), encoding: .utf8)
        })
        for document in documents {
            let source = MarkdownSource(document)
            let pieces = MarkdownPieces.split(source, length: 1)
            XCTAssertGreaterThan(pieces.count, 3, String(document.prefix(40)))
            let whole = ConversationMarkdown.format(document, reflowing: true, pieceLength: .max)
            let split = ConversationMarkdown.format(document, reflowing: true, pieceLength: 1)
            XCTAssertEqual(split.string, whole.string, String(document.prefix(40)))
            let expected = Self.signature(whole), actual = Self.signature(split)
            XCTAssertEqual(actual.count, expected.count)
            for (index, (lhs, rhs)) in zip(actual, expected).enumerated() where lhs != rhs {
                XCTFail("Run \(index) differs:\n\(lhs)\n\(rhs)")
                break
            }
            XCTAssertEqual(ConversationMarkdown.markdown(for: NSRange(location: 0, length: split.length), in: split),
                           ConversationMarkdown.markdown(for: NSRange(location: 0, length: whole.length), in: whole),
                           "The pieces copy as the whole does.")
        }
    }

    func testALongDocumentHandsOnItsOpeningFirst() {
        var openings: [String] = []
        let text = ConversationMarkdown.format(Self.tricky, reflowing: true, pieceLength: 1) { openings.append($0.string) }
        XCTAssertEqual(openings, ["Intro paragraph that wraps over lines."])
        XCTAssertTrue(text.string.hasPrefix(openings[0] + "\n"))
        _ = ConversationMarkdown.format(Self.tricky, reflowing: true) { openings.append($0.string) }
        XCTAssertEqual(openings.count, 1, "A short document shows whole.")
    }

    func testPiecesSplitOnlyBetweenTopLevelBlocks() {
        let source = MarkdownSource(Self.tricky)
        let starts = MarkdownPieces.split(source, length: 1).dropFirst().map { String(source.lines[$0.lowerBound - 1]) }
        XCTAssertEqual(starts, ["# Heading", "```swift", "Paragraph after the list.", "Text", "<!-- a comment",
                                "<pre>", "| Part | Mass |", "---", "Setext heading", "Final *emphasis*"])
        let referenced = MarkdownSource(Self.tricky + "\n\n[spec]: https://example.com/spec\n")
        XCTAssertEqual(MarkdownPieces.split(referenced, length: 1).count, 1, "A document with link references stays whole.")
        XCTAssertEqual(MarkdownPieces.split(source, length: 16_384).count, 1, "A short document stays whole.")
    }

    func testTableColumnsMeasureAsTheirTextDraws() throws {
        let text = ConversationMarkdown.format("""
        | Part | Material **bold** | Mass `code` |
        |:-----|:---------|-----:|
        | Lid with a long descriptive name | PETG — Prusament Galaxy Black | 32 g |
        | Base | *PETG* ﬁ Ünïcode 中文 | 61 g |
        | AV To Wa | Tyre Tyre Tyre | 1/2" |
        """)
        var columns: [Int: [NSRange]] = [:]
        var table: ConversationTable?
        let string = text.string as NSString
        text.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let cell = (value as? NSParagraphStyle)?.textBlocks.first as? ConversationTableCell else { return }
            table = cell.table as? ConversationTable
            var content = range
            while content.length > 0, string.character(at: NSMaxRange(content) - 1) == 10 { content.length -= 1 }
            columns[cell.startingColumn, default: []].append(content)
        }
        let measured = try XCTUnwrap(table)
        func drawn(_ range: NSRange) -> CGFloat { ceil(text.attributedSubstring(from: range).size().width) }
        func longestWord(_ range: NSRange) -> CGFloat {
            string.substring(with: range).components(separatedBy: " ").reduce((width: CGFloat(0), offset: range.location)) { result, word in
                let length = (word as NSString).length
                let width = length == 0 ? 0 : drawn(NSRange(location: result.offset, length: length))
                return (max(result.width, width), result.offset + length + 1)
            }.width
        }
        XCTAssertEqual(measured.naturalWidths, (0..<3).map { columns[$0, default: []].map(drawn).max() ?? 0 })
        XCTAssertEqual(measured.minimumWidths, (0..<3).map { columns[$0, default: []].map(longestWord).max() ?? 0 })
    }

    /// Each run of attributes, with text blocks numbered in order of appearance.
    private static func signature(_ text: NSAttributedString) -> [String] {
        var blocks: [ObjectIdentifier: Int] = [:]
        func block(_ block: NSTextBlock) -> String {
            let number = blocks[ObjectIdentifier(block)] ?? { blocks[ObjectIdentifier(block)] = blocks.count; return blocks.count - 1 }()
            var parts = ["\(type(of: block))#\(number)", "\(block.contentWidth)", "\(String(describing: block.backgroundColor))"]
            for layer in [NSTextBlock.Layer.padding, .border, .margin] {
                for edge in [NSRectEdge.minX, .minY, .maxX, .maxY] { parts.append("\(block.width(for: layer, edge: edge))") }
            }
            if let cell = block as? NSTextTableBlock {
                parts.append("cell \(cell.startingRow) \(cell.startingColumn)")
                if let table = cell.table as? ConversationTable {
                    parts.append("table \(table.numberOfColumns) \(table.naturalWidths) \(table.minimumWidths) \(table.width(for: .margin, edge: .minX)) "
                                 + "part \(table.firstRow) \(table.first != nil)")
                }
            }
            return parts.joined(separator: " ")
        }
        var runs: [String] = []
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, range, _ in
            var parts = ["\(range)"]
            for (key, value) in attributes.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                switch value {
                case let style as NSParagraphStyle:
                    parts.append("style \(style.lineSpacing) \(style.headIndent) \(style.firstLineHeadIndent) \(style.alignment.rawValue) "
                                 + "\(style.tabStops.map { "\($0.alignment.rawValue)@\($0.location)" }) \(style.defaultTabInterval) "
                                 + style.textBlocks.map(block).joined(separator: " | "))
                case let origin as MarkdownOrigin:
                    let places = origin.places.map { "\($0.shown) \($0.source) \($0.exact)" }.joined(separator: ", ")
                    parts.append("origin \(places) \(origin.start) \(origin.block) \(origin.source.text.length) "
                                 + origin.wrappers.map { "\($0.open)\($0.content)\($0.close)\($0.literal)" }.joined()
                                 + (origin.cell.map { " cell \($0.row.line) \($0.row.header ?? "") \($0.column)" } ?? ""))
                default:
                    parts.append("\(key.rawValue)=\(value)")
                }
            }
            runs.append(parts.joined(separator: "; "))
        }
        return runs
    }
}
