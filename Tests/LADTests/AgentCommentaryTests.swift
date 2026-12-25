import Foundation
import XCTest
@testable import LAD

/// What an agent writes while it works shows as it wrote it. Only the task's
/// final answer, which is for LAD, is no such message.
final class AgentCommentaryTests: XCTestCase {
    private static let answer = #"{"status": "ready", "message": "A {braced} \"name\"\\", "model": {"artifactID": "a", "title": "Lid", "summary": "```", "reorganizePartIDs": []}}"#

    /// Messages with code of every kind, whole.
    private static let messages = [
        "I’ll check the wall first.",
        "The bore was wrong. I now use:\n\n```python\nimport cadquery as cq\nresult = cq.Workplane(\"XY\").box(4, 4, 4)\n```\n\nNext I check the holes.",
        "```python\nresult = cq.Solid.makeBox(1, 2, 3)\n```",
        "~~~\ndef lid():\n    return box\n~~~\nThat is the lid.",
        "import cadquery as cq\nresult = cq.Workplane(\"XY\")",
        "    first = 1\n    second = 2",
        "FeatureScript 2500;\nconst depth = 4;",
        "class Lid: holds the latch\nlet wall = 2.4",
        "[The guide](https://example.com) asks for 2.4 mm.",
        "[1, 2, 3] are the hole sizes.",
        "{braces} mark a set.",
        "{\"wall\": 2.4} is what the file has.",
        "```json\n{\"wall\": 2.4}\n```\nThat is what the file has.",
        "```json\n{\"wall\": 2.4}\n```",
        "{\"wall\": 2.4}",
        "`wall` is 2.4 mm, and ``` starts a code block.",
        "```{\"wall\"} is no block``` here.",
        "The file has\n\(answer)\nin it.",
    ]

    func testAMessageShowsAsItWasWritten() {
        for message in Self.messages {
            XCTAssertEqual(AgentCommentary.visibleText(message), message)
            XCTAssertEqual(AgentCommentary.visibleText("\n  \n\(message)\n\n"), message, "Blank lines around it add nothing.")
        }
        XCTAssertNil(AgentCommentary.visibleText(""))
        XCTAssertNil(AgentCommentary.visibleText(" \n\t\n"))
    }

    func testTheFinalAnswerIsNoMessage() {
        let conversational = #"{"status":"message","message":"The bore is 16 mm wide.","model":null}"#
        for answer in [Self.answer, conversational, "{\n  \"status\": \"message\",\n  \"message\": \"Yes.\"\n}"] {
            for text in [answer, "```json\n\(answer)\n```", "```\n\(answer)```", "~~~~ json\n\n\(answer)\n~~~~"] {
                XCTAssertNil(AgentCommentary.visibleText(text), text)
                // Nor is the part of it that a failed task ended with.
                XCTAssertNil(AgentCommentary.visibleText(String(text.prefix(text.count / 2))), text)
                for end in text.indices.dropFirst() {
                    XCTAssertNil(AgentCommentary.visibleText(String(text[..<end]), isComplete: false), String(text[..<end]))
                }
            }
        }
    }

    /// While a message streams in, what shows only grows, and never vanishes.
    func testAMessageThatStreamsInOnlyGrows() throws {
        for message in Self.messages {
            var shown: String?
            for end in message.indices.dropFirst() {
                let text = AgentCommentary.visibleText(String(message[..<end]), isComplete: false)
                if let shown { XCTAssertTrue(try XCTUnwrap(text, "“\(shown)” vanished.").hasPrefix(shown)) }
                shown = text
            }
            XCTAssertTrue(message.hasPrefix(shown ?? ""))
        }
        // Text before code shows as soon as it is there.
        XCTAssertEqual(AgentCommentary.visibleText("I use:\n```", isComplete: false), "I use:\n```")
        XCTAssertEqual(AgentCommentary.visibleText("```python\nresult", isComplete: false), "```python\nresult")
    }

    /// A design keeps messages of up to 1 MB. A longer one says that it goes on.
    func testAMessageADesignCannotKeepWholeSaysSo() throws {
        let whole = String(repeating: "é", count: 500_000)
        XCTAssertEqual(AgentCommentary.visibleText(whole), whole)
        let cut = try XCTUnwrap(AgentCommentary.visibleText("a" + whole))
        XCTAssertTrue(cut.hasSuffix("é\n\n[The rest of this message is too long to show.]"))
        XCTAssertTrue(("a" + whole).hasPrefix(cut.prefix { $0 != "\n" }))
        XCTAssertGreaterThan(cut.utf8.count, 999_990)
        for text in [whole, cut] {
            let project = LADProject(messages: [ChatMessage(role: "assistant", content: text, phase: "commentary")], revisions: [], selectedRevisionID: nil)
            XCTAssertEqual(try ProjectStore.decode(ProjectStore.encode(project)).messages.map(\.content), [text])
        }
    }
}
