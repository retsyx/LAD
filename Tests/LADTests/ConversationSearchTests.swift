import AppKit
import SwiftUI
import XCTest
@testable import LAD

final class ConversationSearchTests: XCTestCase {
    func testMatchesIgnoreCaseAndDiacriticsInConversationOrder() {
        let first = ChatMessage(role: "user", content: "Add a Bracket, then a second bracket.")
        let second = ChatMessage(role: "assistant", content: "No matching text here.")
        let third = ChatMessage(role: "assistant", content: "The brácket now has two holes.")
        let matches = ConversationSearch.matches(in: [first, second, third], for: "bracket", displayedText: \.content)
        XCTAssertEqual(matches.map(\.messageID), [first.id, first.id, third.id])
        XCTAssertEqual(matches.map { messageContent($0, [first, third]) }, ["Bracket", "bracket", "brácket"])
    }

    func testMatchesFindTheTextMessagesDisplay() {
        let request = ChatMessage(role: "user", content: "Make the **bracket** thicker.")
        let reply = ChatMessage(role: "assistant", content: "The **bracket** is now `4 mm`.")
        let displayed = { (message: ChatMessage) in ConversationText.attributedText(for: message).string }
        let matches = ConversationSearch.matches(in: [request, reply], for: "bracket", displayedText: displayed)
        XCTAssertEqual(matches, [ConversationSearchMatch(messageID: request.id, range: NSRange(location: 11, length: 7)),
                                 ConversationSearchMatch(messageID: reply.id, range: NSRange(location: 4, length: 7))])
        XCTAssertEqual(ConversationSearch.matches(in: [request, reply], for: "**", displayedText: displayed).map(\.messageID),
                       [request.id, request.id], "A request shows its markdown as typed; a reply hides it.")
        XCTAssertEqual(ConversationSearch.matches(in: [reply], for: "now 4 mm", displayedText: displayed).count, 1,
                       "Matches run across formatting.")
    }

    func testRepeatedTextYieldsNonOverlappingMatches() {
        let message = ChatMessage(role: "assistant", content: "aaaa")
        XCTAssertEqual(ConversationSearch.matches(in: [message], for: "aa", displayedText: \.content).count, 2)
    }

    /// A response that shows every kind of title, in a library that holds
    /// the documents it lists.
    private func titled() throws -> (messages: [ChatMessage], library: ProjectLibrary, ids: [String: UUID]) {
        func attachment(_ name: String, image: Bool = false) -> SourceAttachment {
            SourceAttachment(name: name, path: "/tmp/\(name)", content: "bracket", sha256: "", imageData: image ? Data([1]) : nil)
        }
        func demonstration(_ title: String) -> ProjectDemonstration {
            ProjectDemonstration(title: title, revisionID: UUID(), scriptedAspects: [],
                                 steps: [ProjectDemonstrationStep(caption: "The bracket.", transition: 0, hold: 1)])
        }
        var library = ProjectLibrary()
        let folder = try library.addFolder(named: "Bracket datasheets", in: nil, by: .user)
        let datasheet = try library.addDocument(named: "Bracket datasheet.pdf", data: Data("%PDF".utf8), in: folder, by: .agent)
        let notes = try library.addDocument(named: "Notes.md", data: Data("bracket".utf8), in: nil, by: .agent)
        let removed = try library.addDocument(named: "Old bracket.md", data: Data("old".utf8), in: nil, by: .agent)
        library.remove([removed])
        let photo = attachment("bracket photo.png", image: true), source = attachment("bracket.scad"), other = attachment("lid.py")
        let request = ChatMessage(role: "user", content: "Make the bracket thicker.", attachments: [photo, source, other],
                                  demonstrations: [demonstration("Never shown bracket")], libraryDocumentIDs: [datasheet])
        let reply = ChatMessage(role: "assistant", content: "The bracket is thicker.", attachments: [attachment("bracket render.txt")],
                                demonstrations: [demonstration("Thickness"), demonstration("How the bracket bears on the BRACKET rail")],
                                libraryDocumentIDs: [notes, folder, removed, datasheet])
        return ([request, reply], library, ["source": source.id, "render": reply.attachments![0].id, "notes": notes,
                                             "datasheet": datasheet, "request": request.id, "reply": reply.id])
    }

    func testMatchesFindTheTitlesBelowAMessagesTextInTheOrderItDrawsThem() throws {
        let (messages, library, ids) = try titled()
        let matches = ConversationSearch.matches(in: messages, for: "bracket", library: library, displayedText: \.content)
        let request = try XCTUnwrap(ids["request"]), reply = try XCTUnwrap(ids["reply"])
        XCTAssertEqual(matches, [
            ConversationSearchMatch(messageID: request, range: NSRange(location: 9, length: 7)),
            // An image shows no name, and only a response shows demonstrations and documents.
            ConversationSearchMatch(messageID: request, element: .attachment(try XCTUnwrap(ids["source"])), range: NSRange(location: 0, length: 7)),
            ConversationSearchMatch(messageID: reply, range: NSRange(location: 4, length: 7)),
            ConversationSearchMatch(messageID: reply, element: .attachment(try XCTUnwrap(ids["render"])), range: NSRange(location: 0, length: 7)),
            ConversationSearchMatch(messageID: reply, element: .demonstration(1), range: NSRange(location: 8, length: 7)),
            ConversationSearchMatch(messageID: reply, element: .demonstration(1), range: NSRange(location: 29, length: 7)),
            // A folder and a deleted document are not listed.
            ConversationSearchMatch(messageID: reply, element: .document(try XCTUnwrap(ids["datasheet"])), range: NSRange(location: 0, length: 7))
        ])
        XCTAssertEqual(ConversationSearch.matches(in: messages, for: "notes.md", library: library, displayedText: \.content),
                       [ConversationSearchMatch(messageID: reply, element: .document(try XCTUnwrap(ids["notes"])), range: NSRange(location: 0, length: 8))])
        XCTAssertEqual(ConversationSearch.matches(in: messages, for: "thickness", library: library, displayedText: \.content).map(\.element),
                       [.demonstration(0)])
        XCTAssertTrue(ConversationSearch.matches(in: messages, for: "old bracket", library: library, displayedText: \.content).isEmpty)
        XCTAssertTrue(ConversationSearch.matches(in: messages, for: "photo", library: library, displayedText: \.content).isEmpty)

        // A document matches by the name the library gives it now.
        var renamed = library
        try renamed.rename(try XCTUnwrap(ids["notes"]), to: "Bracket notes.md")
        XCTAssertEqual(ConversationSearch.matches(in: messages, for: "bracket", library: renamed, displayedText: \.content).map(\.element).suffix(2),
                       [.document(try XCTUnwrap(ids["notes"])), .document(try XCTUnwrap(ids["datasheet"]))])
        XCTAssertTrue(ConversationSearch.matches(in: messages, for: "notes.md", library: ProjectLibrary(), displayedText: \.content).isEmpty)

        let repeated = ChatMessage(role: "assistant", content: "", demonstrations: [ProjectDemonstration(
            title: "aaaa", revisionID: UUID(), scriptedAspects: [], steps: [])])
        XCTAssertEqual(ConversationSearch.matches(in: [repeated], for: "aa", displayedText: \.content).map(\.range),
                       [NSRange(location: 0, length: 2), NSRange(location: 2, length: 2)])
        for query in ["", " ", "\n\t"] {
            XCTAssertTrue(ConversationSearch.matches(in: messages, for: query, library: library, displayedText: \.content).isEmpty)
        }
    }

    func testHighlightsGroupAMessagesMatchesByWhereTheyAre() throws {
        let (messages, library, ids) = try titled()
        let reply = try XCTUnwrap(ids["reply"])
        let matches = ConversationSearch.matches(in: messages, for: "bracket", library: library, displayedText: \.content)
            .filter { $0.messageID == reply }
        let current = matches[3]
        let highlights = ConversationSearchHighlights.byElement(matches, current: current)
        XCTAssertEqual(highlights[.text], ConversationSearchHighlights(ranges: [NSRange(location: 4, length: 7)]))
        XCTAssertEqual(highlights[.demonstration(1)],
                       ConversationSearchHighlights(ranges: [NSRange(location: 8, length: 7), NSRange(location: 29, length: 7)],
                                                    current: NSRange(location: 29, length: 7)))
        XCTAssertNil(highlights[.demonstration(0)])
        XCTAssertEqual(highlights.count, 4)
        XCTAssertEqual(highlights.demonstrationTitles, [1: try XCTUnwrap(highlights[.demonstration(1)])])
        let datasheet = try XCTUnwrap(ids["datasheet"])
        XCTAssertEqual(highlights.documentNames, [datasheet: ConversationSearchHighlights(ranges: [NSRange(location: 0, length: 7)])])
        // The current match of another message is not one of this message's.
        let elsewhere = ConversationSearchMatch(messageID: UUID(), range: NSRange(location: 4, length: 7))
        XCTAssertNil(ConversationSearchHighlights.byElement(matches, current: elsewhere)[.text]?.current)
        XCTAssertTrue(ConversationSearchHighlights.byElement(nil, current: nil).isEmpty)
    }

    func testAStackedTitlesRowIsRevealedAtItsPlaceInTheStack() {
        XCTAssertEqual(ConversationSearch.verticalFraction(ofRow: 0, among: 1), 0.5)
        XCTAssertEqual(ConversationSearch.verticalFraction(ofRow: 0, among: 4), 0.125)
        XCTAssertEqual(ConversationSearch.verticalFraction(ofRow: 3, among: 4), 0.875)
        XCTAssertEqual(ConversationSearch.verticalFraction(ofRow: 7, among: 4), 1)
        XCTAssertEqual(ConversationSearch.verticalFraction(ofRow: 0, among: 0), 0)
    }

    func testATitleStartsBeforeAMatchItCouldNotOtherwiseShow() {
        let title = "Exploded view of the hinge and the latch that holds the lid"
        let text = title as NSString
        let latch = text.range(of: "latch"), hinge = text.range(of: "hinge")
        let highlights = ConversationSearchHighlights(ranges: [hinge, latch], current: latch)
        XCTAssertEqual(ConversationSearchTitle.Shown(title, highlights).text, title)
        XCTAssertEqual(ConversationSearchTitle.Shown(title, highlights).highlights, highlights)

        // It starts with the word before the match, behind an ellipsis.
        let start = ConversationSearchTitle.contextStart(in: text, before: latch)
        XCTAssertEqual(text.substring(from: start), "the latch that holds the lid")
        let shown = ConversationSearchTitle.Shown(title, highlights, from: start)
        XCTAssertEqual(shown.text, "…the latch that holds the lid")
        XCTAssertEqual(shown.highlights, ConversationSearchHighlights(ranges: [NSRange(location: 5, length: 5)],
                                                                      current: NSRange(location: 5, length: 5)),
                       "Matches move with the text, and those before it are left out.")
        XCTAssertEqual((shown.text as NSString).substring(with: NSRange(location: 5, length: 5)), "latch")
        // A match cut by the start keeps the part that shows.
        let cut = ConversationSearchTitle.Shown(title, highlights, from: hinge.location + 2)
        XCTAssertEqual(cut.highlights.ranges.first, NSRange(location: 1, length: 3))

        XCTAssertEqual(ConversationSearchTitle.contextStart(in: text, before: text.range(of: "atch")), latch.location,
                       "A match inside a word starts at its word.")
        XCTAssertEqual(ConversationSearchTitle.contextStart(in: text, before: text.range(of: "Exploded")), 0)
        XCTAssertEqual(ConversationSearchTitle.contextStart(in: text, before: text.range(of: "view")), 0)
        // A word reaching further back than the context would start cut.
        let name = "enclosure-lid-reference-dimensions-with-the-latch-pocket.scad" as NSString
        XCTAssertEqual(ConversationSearchTitle.contextStart(in: name, before: name.range(of: "latch")), name.range(of: "latch").location)
        XCTAssertEqual(ConversationSearchTitle.contextStart(in: name, before: name.range(of: "lid")), 0)
    }

    func testBlankQueriesDoNotSearch() {
        let message = ChatMessage(role: "assistant", content: "Two words")
        for query in ["", " ", "\n\t"] {
            XCTAssertFalse(ConversationSearch.isActive(query))
            XCTAssertTrue(ConversationSearch.matches(in: [message], for: query, displayedText: \.content).isEmpty)
        }
        XCTAssertEqual(ConversationSearch.matches(in: [message], for: " w", displayedText: \.content).count, 1,
                       "Surrounding spaces remain part of a nonblank query.")
    }

    func testSteppingWrapsAtBothEnds() {
        XCTAssertEqual(ConversationSearch.step(from: 0, count: 3, forward: true), 1)
        XCTAssertEqual(ConversationSearch.step(from: 2, count: 3, forward: true), 0)
        XCTAssertEqual(ConversationSearch.step(from: 0, count: 3, forward: false), 2)
        XCTAssertEqual(ConversationSearch.step(from: -1, count: 3, forward: true), 0)
        XCTAssertEqual(ConversationSearch.step(from: 0, count: 0, forward: true), 0)
    }

    func testVerticalFractionFollowsWrappedLinesRatherThanCharacterOffsets() {
        // A long wrapped paragraph followed by many short lines puts the
        // first short line well past half the characters but near the
        // middle of the text's height.
        let paragraph = String(repeating: "wrapped prose ", count: 120)
        let lines = (1...40).map { "line \($0)" }.joined(separator: "\n")
        let content = paragraph + "\nmarker\n" + lines + "\nfinal"
        let text = ConversationText.plain(content)
        func fraction(_ found: String) -> CGFloat {
            ConversationSearch.verticalFraction(of: (content as NSString).range(of: found), in: text, width: 300)
        }
        let start = fraction("wrapped"), marker = fraction("marker"), end = fraction("final")
        XCTAssertLessThan(start, 0.05)
        XCTAssertGreaterThan(end, 0.95)
        let characterFraction = CGFloat(content.distance(from: content.startIndex, to: content.range(of: "marker")!.lowerBound)) /
            CGFloat(content.count)
        XCTAssertLessThan(marker, characterFraction - 0.15, "Short lines occupy more height than their characters suggest.")
        XCTAssertGreaterThan(marker, start)
        XCTAssertLessThan(marker, end)
        XCTAssertEqual(ConversationSearch.verticalFraction(of: (content as NSString).range(of: "final"), in: text, width: 0), 0)
    }

    @MainActor
    func testControllerHidingEndsTheSearchAndSteppingNeedsVisibleMatches() {
        let search = ConversationSearchController()
        XCTAssertFalse(search.isVisible, "The search bar is hidden by default.")
        search.query = "bracket"
        search.matchCount = 2
        search.step(forward: true)
        XCTAssertNil(search.stepRequest, "A hidden search has nothing to step through.")

        search.toggle()
        XCTAssertTrue(search.isVisible)
        XCTAssertEqual(search.focusRequest, 1)
        XCTAssertTrue(search.canStep)
        search.step(forward: false)
        XCTAssertEqual(search.stepRequest?.forward, false)
        let previous = search.stepRequest
        search.step(forward: false)
        XCTAssertNotEqual(search.stepRequest, previous, "Each request is distinct, including repeated directions.")
        search.show()
        XCTAssertTrue(search.isVisible)
        XCTAssertEqual(search.focusRequest, 2, "Find refocuses a visible search field.")
        XCTAssertEqual(search.query, "bracket", "Find keeps the current search text.")

        search.matchCount = 0
        XCTAssertFalse(search.canStep, "Find Next and Find Previous need matches.")
        search.matchCount = 2
        search.index = 1
        search.toggle()
        XCTAssertFalse(search.isVisible)
        XCTAssertEqual(search.query, "")
        XCTAssertEqual(search.index, 0)
        XCTAssertNil(search.stepRequest)
        XCTAssertFalse(search.isActive)
    }

    @MainActor
    func testSearchFieldRevealsAndStepsThroughMatchesWithoutFollowingNewMessages() async throws {
        TestScreen.hold()
        let search = ConversationSearchController()
        let fixture = try Fixture(search: search)
        defer { fixture.close() }
        let scroll = try await conversationScroll(in: fixture.host)
        await settle(fixture.host)
        XCTAssertNil(existingSearchField(in: fixture.host), "The search bar is hidden by default.")
        try await scrollToBottom(scroll, host: fixture.host)
        let bottom = distanceFromTop(scroll)
        XCTAssertGreaterThan(bottom, 1_000, "The fixture conversation must be taller than its pane.")

        // Find (and the header toggle) shows the bar and focuses its field,
        // even while the composer has focus.
        let composer = try XCTUnwrap(descendants(fixture.host).compactMap { $0 as? NSTextView }
            .first { $0.isEditable && !$0.isFieldEditor })
        XCTAssertTrue(fixture.window.makeFirstResponder(composer))
        search.show()
        let field = try await searchField(in: fixture.host)
        try await waitForFocus(on: field, in: fixture.window, host: fixture.host)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("bracket", replacementRange: editor.selectedRange())
        try await waitForScroll(scroll, host: fixture.host, description: "the first match near the top") { $0 < 300 }
        XCTAssertEqual(search.matchCount, 3)
        XCTAssertTrue(search.canStep)
        try capture(fixture.host, to: "/tmp/lad-conversation-search.png")

        // Shift-Return wraps back to the last match, at the end of a long
        // final message.
        try press(.return, shift: true, in: fixture.window)
        try await waitForScroll(scroll, host: fixture.host, description: "the final match") { $0 > bottom - 200 }
        let final = try XCTUnwrap(scroll.documentView)
        let visible = scroll.documentVisibleRect
        XCTAssertLessThan(final.isFlipped ? final.bounds.maxY - visible.maxY : visible.minY - final.bounds.minY, 200,
                          "Revealing a match at the end of a tall message must show the message's last lines.")

        // Return wraps forward to the first match, then reaches the middle one.
        try press(.return, in: fixture.window)
        try await waitForScroll(scroll, host: fixture.host, description: "the wrapped first match") { $0 < 300 }
        try press(.return, in: fixture.window)
        try await waitForScroll(scroll, host: fixture.host, description: "the middle match") { $0 > 300 && $0 < bottom - 1_000 }
        try press(.return, shift: true, in: fixture.window)
        try await waitForScroll(scroll, host: fixture.host, description: "the previous first match") { $0 < 300 }
        XCTAssertTrue(fixture.window.firstResponder === field.currentEditor(), "Stepping must keep the search field focused.")

        // Find Next and Find Previous step without moving focus, wrapping
        // at either end.
        XCTAssertTrue(fixture.window.makeFirstResponder(composer))
        search.step(forward: false)
        try await waitForScroll(scroll, host: fixture.host, description: "the wrapped final match") { $0 > bottom - 200 }
        search.step(forward: true)
        try await waitForScroll(scroll, host: fixture.host, description: "the next wrapped first match") { $0 < 300 }
        search.step(forward: true)
        try await waitForScroll(scroll, host: fixture.host, description: "the next middle match") { $0 > 300 && $0 < bottom - 1_000 }
        XCTAssertTrue(fixture.window.firstResponder === composer, "Find Next must not move focus.")
        search.step(forward: false)
        try await waitForScroll(scroll, host: fixture.host, description: "the first match again") { $0 < 300 }

        // Find refocuses a visible field without losing its text.
        search.show()
        try await waitForFocus(on: field, in: fixture.window, host: fixture.host)
        XCTAssertEqual(field.stringValue, "bracket")

        // A found match stays in place while the conversation continues.
        fixture.state.messages.append(ChatMessage(role: "assistant", content: "A new update arrives."))
        await settle(fixture.host, for: .milliseconds(600))
        XCTAssertLessThan(distanceFromTop(scroll), 300)

        try press(.escape, in: fixture.window)
        let hideDeadline = ContinuousClock.now + .seconds(3)
        while existingSearchField(in: fixture.host) != nil, ContinuousClock.now < hideDeadline { await settle(fixture.host) }
        XCTAssertNil(existingSearchField(in: fixture.host), "Escape hides the search bar.")
        XCTAssertFalse(search.isVisible)
        XCTAssertEqual(search.query, "", "Hiding ends the search.")
        XCTAssertFalse(search.canStep)
        XCTAssertLessThan(distanceFromTop(scroll), 300, "Hiding the search keeps the reader's place.")
        fixture.state.messages.append(ChatMessage(role: "assistant", content: "Another update arrives."))
        try await waitForScroll(scroll, host: fixture.host, description: "the latest message") { $0 > bottom - 50 }
        XCTAssertEqual(fixture.state.prompt, fixture.draft, "Searching must not change the composer draft.")
    }

    /// Stepping also reaches the titles below a message's text and scrolls
    /// each into view: an attached file's name, a demonstration's title and
    /// a library document's name.
    @MainActor
    func testSteppingReachesAndRevealsFoundTitles() async throws {
        TestScreen.hold()
        let search = ConversationSearchController()
        let responseID = UUID()
        // Blank Braille patterns to find: their highlight as the current
        // match is the conversation's only unbroken run of its color.
        let blank = String(repeating: "\u{2800}", count: 4)
        let fixture = try Fixture(search: search) { state, directory in
            // A displayed version, whose demonstrations' controls are enabled.
            let parts = [PartNode(id: "base", name: "Base", solidIndices: [0])]
            let mesh = PreviewMesh(vertices: [[0, 0, 0], [0.2, 0, 0], [0, 0.2, 0]], triangles: [[0, 1, 2]], edges: [],
                                   bounds: [0, 0, 0, 0.2, 0.2, 0.2], volume: 0.008, area: 0.24, solids: 1, faces: 1, buildSeconds: 0,
                                   threads: 1, stepPath: directory.appendingPathComponent("model.step").path, triangleSolids: [0],
                                   edgeSolids: [], parts: parts)
            state.newProjectWithSubmittedRequest()
            let revision = ProjectRevision(model: ModelSpec(title: "Lid", summary: "A lid", units: "mm", script: "result = None"),
                                           preview: mesh, parts: parts)
            state.revisions = [revision]
            state.selectedRevisionID = revision.id
            XCTAssertTrue(state.loadStoredRevision())
            func demonstration(_ title: String) -> ProjectDemonstration {
                ProjectDemonstration(title: title, revisionID: revision.id, scriptedAspects: [],
                                     steps: [ProjectDemonstrationStep(caption: "The lid.", transition: 0, hold: 2),
                                             ProjectDemonstrationStep(caption: "Closed.", transition: 0, hold: 2)])
            }
            var library = ProjectLibrary()
            let notes = try library.addDocument(named: "Hinge notes.md", data: Data("Notes".utf8), in: nil, by: .agent)
            let datasheet = try library.addDocument(named: "Latch \(blank) datasheet.pdf", data: Data("%PDF".utf8), in: nil, by: .agent)
            try state.libraryConnection().update(library)
            let filler = String(repeating: "The enclosure keeps its wall thickness and fillet radius. ", count: 6)
            func fillers(_ range: ClosedRange<Int>) -> [ChatMessage] {
                range.map { ChatMessage(role: $0.isMultiple(of: 2) ? "user" : "assistant", content: "Step \($0). \(filler)") }
            }
            let source = SourceAttachment(name: "latch \(blank).scad", path: "/tmp/latch.scad", content: "cube(10);", sha256: "")
            state.messages = [ChatMessage(role: "user", content: "Design a lid for the enclosure.", attachments: [source])]
                + fillers(1...9)
                + [ChatMessage(id: responseID, role: "assistant", content: "Two demonstrations show the lid.", phase: "response",
                               demonstrations: [demonstration("Hinge opens fully"), demonstration("How the \(blank) latch engages")])]
                + fillers(10...19)
                + [ChatMessage(role: "assistant", content: "The lid is complete.", phase: "final_answer",
                               libraryDocumentIDs: [notes, datasheet])]
        }
        defer { fixture.close() }
        XCTAssertTrue(fixture.state.canStartDemonstration(responseMessageID: responseID, index: 1))
        let scroll = try await conversationScroll(in: fixture.host)
        await settle(fixture.host)
        try await scrollToBottom(scroll, host: fixture.host)
        let bottom = distanceFromTop(scroll)
        XCTAssertGreaterThan(bottom, 2_000, "The fixture conversation must be much taller than its pane.")

        // The first match is the attached file's name, at the top.
        search.show()
        search.query = blank
        try await waitForScroll(scroll, host: fixture.host, description: "the attached file near the top") { $0 < 300 }
        XCTAssertEqual(search.matchCount, 3, "Only the three titles hold the text.")
        XCTAssertEqual(search.index, 0)
        try await assertCurrentMatchShows(blank, NSFont.systemFont(ofSize: 10), in: scroll, of: fixture.host, "An attached file's name")

        search.step(forward: true)
        try await waitForScroll(scroll, host: fixture.host, description: "the demonstration in the middle") { $0 > 600 && $0 < bottom - 600 }
        XCTAssertEqual(search.index, 1)
        let title = NSFont.systemFont(ofSize: 12, weight: .medium)
        try await assertCurrentMatchShows(blank, title, in: scroll, of: fixture.host, "A demonstration's title")

        search.step(forward: true)
        try await waitForScroll(scroll, host: fixture.host, description: "the document at the end") { $0 > bottom - 200 }
        XCTAssertEqual(search.index, 2)
        try await assertCurrentMatchShows(blank, title, in: scroll, of: fixture.host, "A library document's name")

        // Stepping wraps through the titles as through text.
        search.step(forward: true)
        try await waitForScroll(scroll, host: fixture.host, description: "the wrapped first title") { $0 < 300 }
        XCTAssertEqual(search.index, 0)
        search.step(forward: false)
        try await waitForScroll(scroll, host: fixture.host, description: "the wrapped last title") { $0 > bottom - 200 }
        XCTAssertEqual(search.index, 2)
        try await assertCurrentMatchShows(blank, title, in: scroll, of: fixture.host, "The document's name again")
    }

    /// The conversation shows the current match's color in an unbroken run
    /// as long as the blank text found, as only the current match's
    /// highlight is. Drawn at 1x and at 2x, whichever the display is.
    @MainActor
    private func assertCurrentMatchShows(_ blank: String, _ font: NSFont, in scroll: NSScrollView, of host: NSView, _ what: String,
                                         file: StaticString = #filePath, line: UInt = #line) async throws {
        let width = (blank as NSString).size(withAttributes: [.font: font]).width
        /// The longest run of the current match's color across the conversation, in points.
        func longestRun(scale: CGFloat) throws -> CGFloat {
            let space = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)).colorSpace
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int((host.bounds.width * scale).rounded(.up)),
                pixelsHigh: Int((host.bounds.height * scale).rounded(.up)), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?.retagging(with: space))
            bitmap.size = host.bounds.size
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let frame = host.convert(scroll.bounds, from: scroll)
            let top = host.isFlipped ? frame.minY : host.bounds.height - frame.maxY
            let accent = try XCTUnwrap(NSColor(Palette.accent).usingColorSpace(space))
            let wanted = [accent.redComponent, accent.greenComponent, accent.blueComponent].map { Int(($0 * 255).rounded()) }
            let data = try XCTUnwrap(bitmap.bitmapData), bytes = bitmap.bitsPerPixel / 8
            let first = bitmap.bitmapFormat.contains(.alphaFirst) ? 1 : 0
            var best = 0
            for y in max(0, Int(top * scale))..<min(bitmap.pixelsHigh, Int((top + frame.height) * scale)) {
                var run = 0
                for x in max(0, Int(frame.minX * scale))..<min(bitmap.pixelsWide, Int(frame.maxX * scale)) {
                    let offset = y * bitmap.bytesPerRow + x * bytes + first
                    run = (0..<3).allSatisfy { abs(Int(data[offset + $0]) - wanted[$0]) <= 3 } ? run + 1 : 0
                    best = max(best, run)
                }
            }
            return CGFloat(best) / scale
        }
        for scale: CGFloat in [1, 2] {
            var longest: CGFloat = 0
            let deadline = ContinuousClock.now + .seconds(3)
            repeat {
                await settle(host)
                longest = try longestRun(scale: scale)
            } while (longest < width * 0.6 || longest > width * 1.3) && ContinuousClock.now < deadline
            XCTAssertGreaterThan(longest, width * 0.6, "\(what) shows its current match in view at \(Int(scale))x.", file: file, line: line)
            XCTAssertLessThan(longest, width * 1.3, "\(what) shows its current match alone at \(Int(scale))x.", file: file, line: line)
        }
    }

    private func messageContent(_ match: ConversationSearchMatch, _ messages: [ChatMessage]) -> String {
        (messages.first { $0.id == match.messageID }!.content as NSString).substring(with: match.range)
    }

    private enum Key {
        case `return`, escape
    }

    /// Dequeues a real key event so it is the application's current event,
    /// as during an ordinary key press, and sends it to the focused field.
    @MainActor
    private func press(_ key: Key, shift: Bool = false, in window: NSWindow) throws {
        let (characters, code): (String, UInt16) = key == .return ? ("\r", 36) : ("\u{1b}", 53)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? .shift : [],
                                                   timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: window.windowNumber, context: nil, characters: characters,
                                                   charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        NSApp.postEvent(event, atStart: true)
        let dequeued = try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: .default, dequeue: true))
        XCTAssertEqual(dequeued.keyCode, code)
        window.sendEvent(dequeued)
    }

    @MainActor
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    @MainActor
    private func settle(_ host: NSView, for duration: Duration = .milliseconds(30)) async {
        host.layoutSubtreeIfNeeded()
        host.window?.displayIfNeeded()
        try? await Task.sleep(for: duration)
    }

    @MainActor
    private func existingSearchField(in host: NSView) -> NSTextField? {
        descendants(host).compactMap { $0 as? NSTextField }.first { $0.placeholderString == "Search conversation" }
    }

    @MainActor
    private func searchField(in host: NSView) async throws -> NSTextField {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let field = existingSearchField(in: host) { return field }
            await settle(host)
        }
        XCTFail("Showing the search must add its field.")
        throw XCTSkip("No conversation search field.")
    }

    @MainActor
    private func waitForFocus(on field: NSTextField, in window: NSWindow, host: NSView) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while field.currentEditor() == nil || window.firstResponder !== field.currentEditor(), ContinuousClock.now < deadline {
            await settle(host)
        }
        XCTAssertTrue(field.currentEditor() != nil && window.firstResponder === field.currentEditor(),
                      "Find must focus the search field.")
    }

    /// The conversation is the tall scroll area in the right-hand column.
    @MainActor
    private func conversationScroll(in host: NSView) async throws -> NSScrollView {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let scroll = descendants(host).compactMap({ $0 as? NSScrollView }).first(where: {
                let frame = host.convert($0.bounds, from: $0)
                return !$0.isHiddenOrHasHiddenAncestor && frame.minX > host.bounds.width - 560 && frame.height > 250 &&
                    ($0.documentView?.bounds.height ?? 0) > frame.height
            }) { return scroll }
            await settle(host)
        }
        XCTFail("The conversation has no scroll area.")
        throw XCTSkip("No conversation scroll area.")
    }

    @MainActor
    private func distanceFromTop(_ scroll: NSScrollView) -> CGFloat {
        guard let document = scroll.documentView else { return 0 }
        let visible = scroll.documentVisibleRect
        return document.isFlipped ? visible.minY - document.bounds.minY : document.bounds.maxY - visible.maxY
    }

    @MainActor
    private func scrollToBottom(_ scroll: NSScrollView, host: NSView) async throws {
        let document = try XCTUnwrap(scroll.documentView)
        let y = document.isFlipped ? document.bounds.maxY - scroll.contentSize.height : document.bounds.minY
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
        await settle(host)
    }

    @MainActor
    private func waitForScroll(_ scroll: NSScrollView, host: NSView, description: String,
                               _ condition: (CGFloat) -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(distanceFromTop(scroll)), ContinuousClock.now < deadline { await settle(host) }
        XCTAssertTrue(condition(distanceFromTop(scroll)),
                      "Expected the conversation to show \(description); offset \(distanceFromTop(scroll)).")
    }

    @MainActor
    private func capture(_ host: NSView, to path: String) throws {
        host.layoutSubtreeIfNeeded()
        host.window?.displayIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }

    @MainActor
    private struct Fixture {
        let state: AppState
        let host: NSHostingView<WorkspaceView>
        let window: NSWindow
        let directory: URL
        let preferences: TestPreferences
        let previousPolicy: NSApplication.ActivationPolicy
        let draft = "An unsent draft stays put."

        /// A conversation with text to find, or with `prepare` the design
        /// that it makes of a new one.
        init(search: ConversationSearchController, prepare: ((AppState, URL) throws -> Void)? = nil) throws {
            guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required for the conversation UI.") }
            let application = NSApplication.shared
            previousPolicy = application.activationPolicy()
            _ = application.setActivationPolicy(.regular)
            application.finishLaunching()
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("LAD-conversation-search-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            preferences = TestPreferences(codex: directory.appendingPathComponent("missing-codex").path)
            if let prepare {
                state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), python: "/missing/python",
                                 thumbnailRenderer: { _, _ in throw CancellationError() }, defaults: preferences.defaults)
                try prepare(state, directory)
            } else {
                let filler = String(repeating: "The enclosure keeps its wall thickness and fillet radius. ", count: 6)
                var messages = [ChatMessage(role: "user", content: "Design a mounting bracket with two holes.")]
                // Three matches: first, middle and last, so previous and next
                // differ from every match.
                for index in 1...14 {
                    let note = index == 7 ? "The bracket holes stay aligned. " : ""
                    messages.append(ChatMessage(role: index.isMultiple(of: 2) ? "user" : "assistant",
                                                content: "Step \(index). \(note)\(filler)"))
                }
                let tail = (1...60).map { "Detail \($0): \(filler)" }.joined(separator: "\n")
                messages.append(ChatMessage(role: "assistant", content: tail + "\nThe bracket is complete.", phase: "final_answer"))
                var project = LADProject(messages: messages, revisions: [], selectedRevisionID: nil,
                                         projectID: UUID(), projectName: "Conversation search check")
                project.draftPrompt = draft
                let source = directory.appendingPathComponent("Conversation search check.lad")
                try ProjectStore.write(project, to: source)
                state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), defaults: preferences.defaults)
                state.loadProject(project, from: source)
            }
            host = NSHostingView(rootView: WorkspaceView(state: state, conversationSearch: search))
            host.frame = NSRect(x: 0, y: 0, width: 1280, height: 800)
            host.appearance = NSAppearance(named: .darkAqua)
            window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1280, height: 800),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "LAD conversation search check"
            window.isReleasedWhenClosed = false
            window.contentView = host
            application.unhide(nil)
            application.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            window.makeKey()
            window.displayIfNeeded()
        }

        func close() {
            state.cancel()
            window.orderOut(nil)
            window.contentView = nil
            window.close()
            preferences.remove()
            _ = NSApplication.shared.setActivationPolicy(previousPolicy)
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
