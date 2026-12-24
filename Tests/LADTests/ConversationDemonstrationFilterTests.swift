import AppKit
import SwiftUI
import XCTest
@testable import LAD

/// The conversation lists the design's demonstrations alone, by version,
/// while its header's filter is on.
final class ConversationDemonstrationFilterTests: XCTestCase {
    // MARK: Catalog

    func testTheCatalogListsEachVersionsDemonstrationsInConversationOrder() {
        let first = ProjectRevision(model: Self.model), second = ProjectRevision(model: Self.model, name: "Hinge rework")
        let third = ProjectRevision(model: Self.model)
        let made = UUID(), answered = UUID(), reworked = UUID()
        let messages = [
            ChatMessage(role: "user", content: "Design a lid."),
            ChatMessage(id: made, role: "assistant", content: "The lid.", phase: "response",
                        demonstrations: [Self.demonstration("Hinge opens", on: first.id), Self.demonstration("Latch engages", on: first.id)]),
            ChatMessage(role: "user", content: "Rework the hinge."),
            ChatMessage(id: reworked, role: "assistant", content: "Reworked.", phase: "response",
                        demonstrations: [Self.demonstration("New hinge", on: second.id)]),
            // An answer about the first version, asked after the second was made.
            ChatMessage(role: "user", content: "How much clearance did the first latch have?"),
            ChatMessage(id: answered, role: "assistant", content: "2 mm.", phase: "response",
                        demonstrations: [Self.demonstration("Clearance at the latch", on: first.id)]),
            ChatMessage(role: "assistant", content: "Working…", phase: "commentary"),
        ]
        let catalog = ProjectDemonstrationCatalog(messages: messages, revisions: [first, second, third])
        XCTAssertEqual(catalog.versions.map(\.revisionID), [first.id, second.id], "Versions are in history order; one without demonstrations is not listed.")
        XCTAssertEqual(catalog.versions.map(\.name), ["v1", "Hinge rework"])
        XCTAssertEqual(catalog.versions[0].entries.map(\.demonstration.title), ["Hinge opens", "Latch engages", "Clearance at the latch"],
                       "A version's demonstrations follow the conversation, then their response's order.")
        XCTAssertEqual(catalog.versions[0].entries.map(\.responseMessageID), [made, made, answered])
        XCTAssertEqual(catalog.versions[0].entries.map(\.index), [0, 1, 0])
        XCTAssertEqual(catalog.versions[1].entries.map(\.id), [.init(responseMessageID: reworked, index: 0)])
        XCTAssertEqual(catalog.entries.map(\.demonstration.title), ["Hinge opens", "Latch engages", "Clearance at the latch", "New hinge"])
        XCTAssertFalse(catalog.isEmpty)

        // A version keeps its place in the history under any name.
        var renamed = [first, second, third]
        renamed[0].name = "Zeroth"
        renamed[1].name = nil
        XCTAssertEqual(ProjectDemonstrationCatalog(messages: messages, revisions: renamed).versions.map(\.name), ["Zeroth", "v2"])
    }

    func testTheCatalogLeavesOutWhatHasNoVersionOrNoResponse() {
        let kept = ProjectRevision(model: Self.model)
        let orphan = Self.demonstration("Shows a version that is gone", on: UUID())
        let messages = [
            ChatMessage(role: "assistant", content: "Gone.", phase: "response", demonstrations: [orphan, Self.demonstration("Kept", on: kept.id)]),
            // Only responses carry demonstrations.
            ChatMessage(role: "user", content: "Mine.", demonstrations: [Self.demonstration("A request's", on: kept.id)]),
            ChatMessage(role: "assistant", content: "None.", phase: "response", demonstrations: []),
        ]
        let catalog = ProjectDemonstrationCatalog(messages: messages, revisions: [kept])
        XCTAssertEqual(catalog.entries.map(\.demonstration.title), ["Kept"])
        XCTAssertEqual(catalog.entries.map(\.index), [1], "An entry keeps its place among its response's demonstrations.")
        XCTAssertTrue(ProjectDemonstrationCatalog(messages: [messages[0]], revisions: []).isEmpty)
        XCTAssertTrue(ProjectDemonstrationCatalog(messages: [], revisions: [kept]).isEmpty)
        XCTAssertTrue(ProjectDemonstrationCatalog().isEmpty)
    }

    func testSearchFindsTheListedTitlesInListOrder() {
        let first = ProjectRevision(model: Self.model), second = ProjectRevision(model: Self.model)
        let made = UUID(), answered = UUID(), reworked = UUID()
        let messages = [
            ChatMessage(id: made, role: "assistant", content: "A latch for the lid.", phase: "response",
                        demonstrations: [Self.demonstration("Hinge opens", on: first.id), Self.demonstration("Latch to latch", on: first.id)]),
            ChatMessage(id: reworked, role: "assistant", content: "Reworked the latch.", phase: "response",
                        demonstrations: [Self.demonstration("The new LATCH", on: second.id)]),
            ChatMessage(id: answered, role: "assistant", content: "2 mm.", phase: "response",
                        demonstrations: [Self.demonstration("Clearance at the látch", on: first.id)]),
        ]
        let catalog = ProjectDemonstrationCatalog(messages: messages, revisions: [first, second])
        let matches = ConversationSearch.matches(in: catalog, for: "latch")
        XCTAssertEqual(matches.map(\.messageID), [made, made, answered, reworked],
                       "Matches follow the list, not the conversation, and leave out the messages' text.")
        XCTAssertEqual(matches.map(\.element), [.demonstration(1), .demonstration(1), .demonstration(0), .demonstration(0)])
        XCTAssertEqual(matches.map(\.range), [NSRange(location: 0, length: 5), NSRange(location: 9, length: 5),
                                              NSRange(location: 17, length: 5), NSRange(location: 8, length: 5)])
        XCTAssertTrue(ConversationSearch.matches(in: catalog, for: " ").isEmpty)
        XCTAssertTrue(ConversationSearch.matches(in: ProjectDemonstrationCatalog(), for: "latch").isEmpty)

        let highlights = ConversationSearchHighlights.byEntry(matches, current: matches[1])
        XCTAssertEqual(highlights[.init(responseMessageID: made, index: 1)],
                       ConversationSearchHighlights(ranges: [matches[0].range, matches[1].range], current: matches[1].range))
        XCTAssertEqual(highlights[.init(responseMessageID: reworked, index: 0)], ConversationSearchHighlights(ranges: [matches[3].range]))
        XCTAssertNil(highlights[.init(responseMessageID: made, index: 0)])
        XCTAssertEqual(highlights.count, 3)
    }

    // MARK: Fixture

    private static let model = ModelSpec(title: "Lid", summary: "A lid", units: "mm", script: "result = None")

    private static func demonstration(_ title: String, on revisionID: UUID, steps: Int = 2) -> ProjectDemonstration {
        ProjectDemonstration(title: title, revisionID: revisionID, scriptedAspects: [],
                             steps: (0..<steps).map { ProjectDemonstrationStep(caption: "Step \($0 + 1).", transition: 0, hold: 2) })
    }

    /// A version whose design shows without a worker.
    private static func revision(named name: String? = nil, in directory: URL) -> ProjectRevision {
        let parts = [PartNode(id: "base", name: "Base", solidIndices: [0])]
        let mesh = PreviewMesh(vertices: [[0, 0, 0], [0.2, 0, 0], [0, 0.2, 0]], triangles: [[0, 1, 2]], edges: [],
                               bounds: [0, 0, 0, 0.2, 0.2, 0.2], volume: 0.008, area: 0.24, solids: 1, faces: 1, buildSeconds: 0,
                               threads: 1, stepPath: directory.appendingPathComponent("\(UUID().uuidString).step").path,
                               triangleSolids: [0], edgeSolids: [], parts: parts)
        return ProjectRevision(model: model, preview: mesh, parts: parts, name: name)
    }

    private static let filler = String(repeating: "The enclosure keeps its wall thickness and fillet radius. ", count: 6)

    private static func fillers(_ range: ClosedRange<Int>) -> [ChatMessage] {
        range.map { ChatMessage(role: $0.isMultiple(of: 2) ? "user" : "assistant", content: "Step \($0). \(filler)") }
    }

    /// A design window showing a design that `prepare` makes of a new one.
    @MainActor
    fileprivate final class Fixture {
        let state: AppState
        let search = ConversationSearchController()
        let filter = ConversationDemonstrationFilter()
        let host: NSHostingView<WorkspaceView>
        let window: NSWindow
        let directory: URL
        let preferences: TestPreferences
        let geometry: CADGeometryCache
        let previousPolicy: NSApplication.ActivationPolicy

        init(width: CGFloat = 1280, prepare: (AppState, URL) throws -> Void) throws {
            guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required for the conversation UI.") }
            let application = NSApplication.shared
            previousPolicy = application.activationPolicy()
            _ = application.setActivationPolicy(.regular)
            application.finishLaunching()
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("LAD-demonstration-filter-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            preferences = TestPreferences(codex: directory.appendingPathComponent("missing-codex").path)
            geometry = CADGeometryCache(directory: directory.appendingPathComponent("geometry", isDirectory: true))
            state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), python: "/missing/python",
                             thumbnailRenderer: { _, _ in throw CancellationError() }, geometryCache: geometry,
                             defaults: preferences.defaults)
            state.newProjectWithSubmittedRequest()
            try prepare(state, directory)
            host = NSHostingView(rootView: WorkspaceView(state: state, conversationSearch: search, demonstrationFilter: filter))
            host.frame = NSRect(x: 0, y: 0, width: width, height: 800)
            host.appearance = NSAppearance(named: .darkAqua)
            window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: width, height: 800),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "LAD demonstration filter check"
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
            try? FileManager.default.removeItem(at: directory)
            _ = NSApplication.shared.setActivationPolicy(previousPolicy)
        }

        /// Keeps geometry a version of the model loads without a worker.
        func cacheGeometry(of model: ModelSpec) async throws {
            let artifacts = try EngineBuildArtifacts.create(in: directory, token: UUID(), containsSTEP: false)
            let brep = artifacts.folder.appendingPathComponent("model.brep")
            try Data("DBRep_DrawableShape\n\nCASCADE Topology V3\n".utf8).write(to: brep)
            let preview = PreviewMesh(vertices: [[0, 0, 0], [0.2, 0, 0], [0, 0.2, 0]], triangles: [[0, 1, 2]], edges: [[0, 0, 0, 0.2, 0, 0]],
                                      bounds: [0, 0, 0, 0.2, 0.2, 0.2], volume: 0.008, area: 0.24, solids: 1, faces: 1, buildSeconds: 0,
                                      threads: 1, stepPath: artifacts.folder.appendingPathComponent("model.step").path,
                                      triangleSolids: [0], edgeSolids: [0], parts: [PartNode(id: "base", name: "Base", solidIndices: [0])],
                                      brepPath: brep.path, normals: [[0, 0, 1], [0, 0, 1], [0, 0, 1]],
                                      validatedHash: String(repeating: "a", count: 64), buildArtifacts: artifacts)
            await geometry.store(preview, for: model, python: state.python).value
            let kept = await geometry.preview(for: model, python: state.python)
            XCTAssertNotNil(kept)
        }

        func settle(for duration: Duration = .milliseconds(30)) async {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try? await Task.sleep(for: duration)
        }

        /// Waits for a condition, laying the window out meanwhile.
        func wait(_ what: String, seconds: Double = 3, file: StaticString = #filePath, line: UInt = #line,
                  until condition: () throws -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while try !condition(), ContinuousClock.now < deadline { await settle() }
            XCTAssertTrue(try condition(), what, file: file, line: line)
        }

        private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

        /// The scroll areas of the conversation column, in the order the
        /// column holds them: the conversation's, then the demonstrations'
        /// while they are listed alone.
        var scrolls: [NSScrollView] {
            descendants(host).compactMap { $0 as? NSScrollView }.filter {
                let frame = host.convert($0.bounds, from: $0)
                return !$0.isHiddenOrHasHiddenAncestor && frame.minX > host.bounds.width - 560 && frame.height > 250
            }
        }

        func conversation() async throws -> NSScrollView {
            let deadline = ContinuousClock.now + .seconds(5)
            while scrolls.isEmpty, ContinuousClock.now < deadline { await settle() }
            return try XCTUnwrap(scrolls.first, "The conversation has no scroll area.")
        }

        /// The conversation column in the window's view, from the top of
        /// its header to the bottom of the window.
        func column() async throws -> NSRect {
            let scroll = try await conversation()
            let area = host.convert(scroll.bounds, from: scroll)
            return NSRect(x: area.minX, y: 0, width: area.width, height: host.bounds.height)
        }

        /// The request editor, once it shows `text`.
        func composer(showing text: String) async throws -> PromptTextView {
            let deadline = ContinuousClock.now + .seconds(3)
            var editor: PromptTextView?
            repeat {
                await settle()
                editor = descendants(host).compactMap { $0 as? PromptTextView }.first { $0.string == text }
            } while editor == nil && ContinuousClock.now < deadline
            return try XCTUnwrap(editor, "The request editor does not show “\(text)”.")
        }

        func returnKey() throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        }

        func distanceFromEnd(_ scroll: NSScrollView) -> CGFloat {
            guard let document = scroll.documentView else { return .infinity }
            return max(0, document.bounds.height - scroll.contentSize.height) - distanceFromTop(scroll)
        }

        func distanceFromTop(_ scroll: NSScrollView) -> CGFloat {
            guard let document = scroll.documentView else { return 0 }
            let visible = scroll.documentVisibleRect
            return document.isFlipped ? visible.minY - document.bounds.minY : document.bounds.maxY - visible.maxY
        }

        func scroll(_ scroll: NSScrollView, toDistanceFromTop distance: CGFloat) async {
            guard let document = scroll.documentView else { return }
            let distance = min(distance, max(0, document.bounds.height - scroll.contentSize.height))
            let y = document.isFlipped ? document.bounds.minY + distance : document.bounds.maxY - distance - scroll.contentSize.height
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            await settle()
        }

        /// The window's view drawn whole at a scale, with rows from its top.
        func image(scale: CGFloat) throws -> NSBitmapImageRep {
            host.layoutSubtreeIfNeeded()
            let space = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)).colorSpace
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int((host.bounds.width * scale).rounded(.up)),
                pixelsHigh: Int((host.bounds.height * scale).rounded(.up)), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?.retagging(with: space))
            bitmap.size = host.bounds.size
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return bitmap
        }

        /// Clicks a point of the window's view, given from its top left.
        func click(_ point: CGPoint) throws {
            let inHost = NSPoint(x: point.x, y: host.isFlipped ? point.y : host.bounds.height - point.y)
            let location = host.convert(inHost, to: nil)
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            }
            let down = try event(.leftMouseDown), up = try event(.leftMouseUp)
            // These events stay inside this test application's native event loop.
            NSApplication.shared.postEvent(up, atStart: true)
            NSApplication.shared.sendEvent(down)
            if let release = NSApplication.shared.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) {
                NSApplication.shared.sendEvent(release)
            }
        }
    }


    /// Three versions, the second named, with eight demonstrations among
    /// four responses of a conversation taller than its pane: two for the
    /// first version, three for the second, one more for the first from a
    /// later answer, and two for the third, which is displayed. A request
    /// taller than the pane follows the first response.
    private struct Design {
        var revisions: [UUID] = []
        var responses: [UUID] = (0..<4).map { _ in UUID() }
        /// The demonstrations in the order listed, by response and place.
        var listed: [(response: Int, index: Int)] { [(0, 0), (0, 1), (2, 0), (1, 0), (1, 1), (1, 2), (3, 0), (3, 1)] }

        @MainActor
        mutating func make(in state: AppState, _ directory: URL, titles: [[String]]? = nil) {
            let all = [ConversationDemonstrationFilterTests.revision(in: directory),
                       ConversationDemonstrationFilterTests.revision(named: "Hinge rework", in: directory),
                       ConversationDemonstrationFilterTests.revision(in: directory)]
            revisions = all.map(\.id)
            state.revisions = all
            state.selectedRevisionID = all[2].id
            XCTAssertTrue(state.loadStoredRevision())
            let titles = titles ?? [["Hinge opens fully", "How the latch engages"],
                                    ["Section through the reworked hinge pin", "Exploded view", "Where the pin sits"],
                                    ["Clearance at the first latch"],
                                    ["The finished lid closes", "Latch release"]]
            func response(_ number: Int, _ content: String, on revision: Int, phase: String = "response") -> ChatMessage {
                ChatMessage(id: responses[number], role: "assistant", content: content, phase: phase,
                            demonstrations: titles[number].enumerated().map {
                                // The last of the second version's is a single step.
                                ConversationDemonstrationFilterTests.demonstration(
                                    $0.element, on: revisions[revision], steps: number == 1 && $0.offset == 2 ? 1 : 2)
                            })
            }
            state.messages = [ChatMessage(role: "user", content: "Design a lid for the enclosure."),
                              response(0, "Two demonstrations show the lid.", on: 0),
                              // A request taller than the pane.
                              ChatMessage(role: "user", content: String(repeating: ConversationDemonstrationFilterTests.filler, count: 7))]
                + ConversationDemonstrationFilterTests.fillers(1...4) + [response(1, "The hinge is reworked.", on: 1)]
                + ConversationDemonstrationFilterTests.fillers(5...8) + [response(2, "The first latch cleared the frame by 2 mm.", on: 0)]
                + ConversationDemonstrationFilterTests.fillers(9...12) + [response(3, "The lid is complete.", on: 2, phase: "final_answer")]
        }
    }

    // MARK: Window

    /// Showing a version for one of its demonstrations, from its response's
    /// control or among the demonstrations listed alone, leaves the
    /// conversation where the user is reading, also when that version is
    /// first loaded, and so does Stop's return to the version before.
    @MainActor
    func testShowingAnotherVersionsDemonstrationKeepsTheReadersPlace() async throws {
        TestScreen.hold()
        var design = Design()
        let fixture = try Fixture { state, directory in design.make(in: state, directory) }
        defer { fixture.close() }
        let state = fixture.state
        let conversation = try await fixture.conversation()
        try await fixture.cacheGeometry(of: Self.model)
        let column = try await fixture.column(), area = fixture.host.convert(conversation.bounds, from: conversation)
        let top = fixture.host.isFlipped ? area.minY : fixture.host.bounds.height - area.maxY
        let shown = CGRect(x: column.minX, y: top, width: column.width, height: area.height)
        /// The play icons the pane shows whole, top to bottom.
        func plays() throws -> [CGRect] {
            Self.rows(try fixture.image(scale: 2).points(showing: NSColor(Palette.agent), in: shown.insetBy(dx: 0, dy: 12)))
        }
        /// The version is loaded when it is next shown, as after opening the design.
        func unload(_ version: Int) {
            guard let index = state.revisions.firstIndex(where: { $0.id == design.revisions[version] }) else { return }
            state.revisions[index].preview = nil
        }
        // The second version's response, with its three demonstrations.
        await fixture.scroll(conversation, toDistanceFromTop: 420)
        while try plays().count < 3, fixture.distanceFromEnd(conversation) > 300 {
            await fixture.scroll(conversation, toDistanceFromTop: fixture.distanceFromTop(conversation) + 150)
        }
        let place = fixture.distanceFromTop(conversation)
        XCTAssertGreaterThan(fixture.distanceFromEnd(conversation), 300, "The response is far from the conversation's end.")

        for loads in [true, false] {
            let how = loads ? "loaded first" : "already loaded"
            /// Clicks, and waits until the design shows the version.
            func show(_ version: Int, _ what: String, by act: () throws -> Void) async throws {
                if loads { unload(version) }
                try act()
                XCTAssertEqual(state.selectedRevisionID, design.revisions[version], "\(what), \(how)")
                XCTAssertEqual(state.isWorking, loads, "\(what), \(how)")
                // The conversation takes note of the work before it ends.
                fixture.host.layoutSubtreeIfNeeded()
                try await fixture.wait("\(what), \(how), shows its version.") { !state.isWorking && state.mesh != nil }
                XCTAssertNil(state.error)
                await fixture.settle(for: .milliseconds(500))
                XCTAssertEqual(fixture.distanceFromTop(conversation), place, accuracy: 0.5,
                               "\(what), \(how), leaves the conversation where it was.")
            }
            let icons = try plays()
            XCTAssertEqual(icons.count, 3)
            guard icons.count == 3 else { return }
            try await show(1, "A response's demonstration") { try fixture.click(CGPoint(x: icons[0].midX, y: icons[0].midY)) }
            XCTAssertTrue(state.isDemonstrationLive(responseMessageID: design.responses[1], index: 0))
            try await show(2, "Stop") { state.endDemonstrationPlayback() }

            fixture.filter.isOn = true
            try await fixture.wait("The demonstrations are listed.") { fixture.scrolls.count == 2 }
            await fixture.settle(for: .milliseconds(200))
            let rows = try plays()
            let chips = Self.rows(try fixture.image(scale: 2).points(showing: Self.blend(Palette.accent, 0.1, over: Palette.panel), in: shown))
            XCTAssertEqual(rows.count, 8)
            XCTAssertEqual(chips.count, 3)
            guard rows.count == 8, chips.count == 3 else { return }
            try await show(0, "A listed demonstration") { try fixture.click(CGPoint(x: rows[0].midX, y: rows[0].midY)) }
            XCTAssertTrue(state.isDemonstrationLive(responseMessageID: design.responses[0], index: 0))
            try await show(1, "A listed version") { try fixture.click(CGPoint(x: chips[1].midX, y: chips[1].midY)) }
            try await show(2, "Another listed version") { try fixture.click(CGPoint(x: chips[2].midX, y: chips[2].midY)) }
            fixture.filter.isOn = false
            try await fixture.wait("The conversation shows again.") { fixture.scrolls.count == 1 }
            await fixture.settle(for: .milliseconds(200))
            XCTAssertEqual(fixture.distanceFromTop(conversation), place, accuracy: 0.5)
        }

        // Playing a demonstration of a version that could not be built tries
        // to build it again, once more without an engine.
        let failing = try XCTUnwrap(state.revisions.firstIndex { $0.id == design.revisions[0] })
        state.revisions[failing].preview = nil
        state.revisions[failing].model = ModelSpec(title: "Lid", summary: "A lid", units: "mm", script: "result = 1")
        for attempt in 1...2 {
            state.startDemonstration(responseMessageID: design.responses[0])
            XCTAssertEqual(state.selectedRevisionID, design.revisions[0])
            XCTAssertTrue(state.isWorking, "Attempt \(attempt) builds the version.")
            fixture.host.layoutSubtreeIfNeeded()
            try await fixture.wait("Attempt \(attempt) fails.", seconds: 10) { !state.isWorking && state.error != nil }
            await fixture.settle(for: .milliseconds(500))
            XCTAssertEqual(fixture.distanceFromTop(conversation), place, accuracy: 0.5, "Attempt \(attempt) leaves the conversation where it was.")
            state.error = nil
            await fixture.settle(for: .milliseconds(300))
            XCTAssertEqual(fixture.distanceFromTop(conversation), place, accuracy: 0.5)
        }

        // A request still shows at the conversation's end, which then stays
        // in view as work begins and ends, and as messages arrive.
        state.messages.append(ChatMessage(role: "user", content: "Round the lid's corners."))
        try await fixture.wait("A request shows at the conversation's end.") { fixture.distanceFromEnd(conversation) < 20.5 }
        await fixture.settle(for: .milliseconds(400))
        let height = conversation.documentView?.bounds.height ?? 0
        unload(1)
        state.selectRevision(design.revisions[1])
        fixture.host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(conversation.documentView?.bounds.height ?? 0, height, "Loading a version shows its progress.")
        try await fixture.wait("The version shows.") { !state.isWorking && state.mesh != nil }
        await fixture.settle(for: .milliseconds(500))
        XCTAssertLessThan(fixture.distanceFromEnd(conversation), 20.5, "The end stays in view as a version loads.")
        state.isWorking = true
        try await fixture.wait("The end stays in view as work begins.") { fixture.distanceFromEnd(conversation) < 20.5 }
        state.messages.append(ChatMessage(role: "assistant", content: Self.filler, phase: "commentary"))
        try await fixture.wait("The end stays in view as a message arrives.") { fixture.distanceFromEnd(conversation) < 20.5 }
        state.isWorking = false
        await fixture.settle(for: .milliseconds(500))
        XCTAssertLessThan(fixture.distanceFromEnd(conversation), 20.5, "The end stays in view as work ends.")
    }

    /// A design opened in the window shows its conversation's end, also one
    /// with as many messages as the design before.
    @MainActor
    func testAnotherDesignOpensAtItsConversationsEnd() async throws {
        TestScreen.hold()
        var design = Design()
        let fixture = try Fixture { state, directory in design.make(in: state, directory) }
        defer { fixture.close() }
        let state = fixture.state
        let conversation = try await fixture.conversation()
        await fixture.scroll(conversation, toDistanceFromTop: 420)
        var messages = state.messages
        for index in messages.indices { messages[index].id = UUID() }
        let other = LADProject(messages: messages, revisions: state.revisions, selectedRevisionID: design.revisions[2],
                               projectID: UUID(), projectName: "Another lid")
        state.loadProject(other, from: fixture.directory.appendingPathComponent("Another lid.lad"))
        try await fixture.wait("The opened design shows its conversation's end.") { fixture.distanceFromEnd(conversation) < 20.5 }
        await fixture.settle(for: .milliseconds(500))
        XCTAssertLessThan(fixture.distanceFromEnd(conversation), 20.5)
    }

    /// The header's button turns the conversation into the demonstrations
    /// by version and back, leaving the conversation where it was.
    @MainActor
    func testTheHeaderButtonListsTheDemonstrationsByVersionAndBack() async throws {
        TestScreen.hold()
        var design = Design()
        let fixture = try Fixture { state, directory in design.make(in: state, directory) }
        defer { fixture.close() }
        let conversation = try await fixture.conversation()
        // The tall request fills the pane.
        await fixture.scroll(conversation, toDistanceFromTop: 420)
        let place = fixture.distanceFromTop(conversation)
        XCTAssertEqual(place, 420, accuracy: 1)
        let column = try await fixture.column(), area = fixture.host.convert(conversation.bounds, from: conversation)
        let top = fixture.host.isFlipped ? area.minY : fixture.host.bounds.height - area.maxY
        let list = CGRect(x: column.minX, y: top, width: column.width, height: area.height)
        let agent = NSColor(Palette.agent), panel = NSColor(Palette.panel)
        // A request's background, and a version chip's, on the pane.
        let request = Self.blend(Palette.raised, 0.65, over: Palette.panel), chip = Self.blend(Palette.accent, 0.1, over: Palette.panel)
        /// The share of an area's pixels showing a color.
        func share(of color: NSColor, in area: CGRect, of image: NSBitmapImageRep) -> Double {
            Double(image.points(showing: color, in: area).count) / Double(max(1, image.points(in: area) { _ in true }.count))
        }

        var button = CGRect.zero
        for scale: CGFloat in [1, 2] {
            let image = try fixture.image(scale: scale)
            let buttons = try fixture.headerButtons(in: image, above: top)
            XCTAssertEqual(buttons.count, 4, "The header has four buttons at \(Int(scale))x.")
            guard buttons.count == 4 else { return }
            button = buttons[1]
            XCTAssertEqual(try fixture.looks(of: buttons, in: image), [.muted, .muted, .muted, .muted],
                           "No header button is in the accent color while off at \(Int(scale))x.")
            XCTAssertGreaterThan(share(of: request, in: list.insetBy(dx: 24, dy: 0), of: image), 0.6,
                                 "A request fills the conversation's pane at \(Int(scale))x.")
        }

        try fixture.click(CGPoint(x: button.midX, y: button.midY))
        try await fixture.wait("Clicking the button lists the demonstrations.") { fixture.filter.isOn && fixture.scrolls.count == 2 }
        await fixture.settle(for: .milliseconds(200))
        for scale: CGFloat in [1, 2] {
            let image = try fixture.image(scale: scale)
            let buttons = try fixture.headerButtons(in: image, above: top)
            XCTAssertEqual(try fixture.looks(of: buttons, in: image), [.muted, .accent, .muted, .muted],
                           "Only the demonstrations button is in the accent color at \(Int(scale))x.")

            // Three versions' chips at the list's leading edge.
            let chips = Self.rows(image.points(showing: chip, in: list))
            XCTAssertEqual(chips.count, 3, "Each version has its chip at \(Int(scale))x.")
            for found in chips { XCTAssertEqual(found.minX, column.minX + 20, accuracy: 1.5, "A chip starts at the list's edge at \(Int(scale))x.") }
            // Eight rows' play icons, each in its row's leading control.
            let plays = Self.rows(image.points(showing: agent, in: list))
            XCTAssertEqual(plays.count, 8, "Each demonstration has its row at \(Int(scale))x.")
            guard chips.count == 3, plays.count == 8 else { continue }
            for play in plays { XCTAssertEqual(play.midX, column.minX + 36, accuracy: 1.5, "A row's play icon is in its control at \(Int(scale))x.") }
            // The first chip is below the rule; rows are 30 points tall and
            // 4 apart, 8 below their chip, and groups 20 apart.
            XCTAssertEqual(chips[0].midY, top + 68.5, accuracy: 3, "The first chip is below the rule at \(Int(scale))x.")
            let groups = [0..<3, 3..<6, 6..<8]
            for (group, rows) in groups.enumerated() {
                XCTAssertEqual(plays[rows.lowerBound].midY - chips[group].midY, 30.5, accuracy: 1.5, "Rows follow their chip at \(Int(scale))x.")
                for row in rows.dropFirst() {
                    XCTAssertEqual(plays[row].midY - plays[row - 1].midY, 34, accuracy: 1, "Rows are stacked at \(Int(scale))x.")
                }
                if group > 0 {
                    XCTAssertEqual(chips[group].midY - plays[rows.lowerBound - 1].midY, 42.5, accuracy: 1.5, "Groups are apart at \(Int(scale))x.")
                }
            }
            // Beside each chip the list is bare, where the request behind
            // it would show: none of the conversation is drawn.
            for found in chips {
                let beside = CGRect(x: found.maxX + 12, y: found.minY, width: column.maxX - 24 - found.maxX - 12, height: found.height)
                XCTAssertTrue(image.points(showing: request, in: beside).isEmpty, "No request shows behind the list at \(Int(scale))x.")
                XCTAssertEqual(share(of: panel, in: beside, of: image), 1, accuracy: 0.001, "The list is bare beside a chip at \(Int(scale))x.")
            }
        }
        XCTAssertEqual(fixture.distanceFromTop(conversation), place, accuracy: 0.5)

        try fixture.click(CGPoint(x: button.midX, y: button.midY))
        try await fixture.wait("Clicking the button again shows the conversation.") { !fixture.filter.isOn && fixture.scrolls.count == 1 }
        await fixture.settle(for: .milliseconds(200))
        XCTAssertEqual(fixture.distanceFromTop(conversation), place, accuracy: 0.5, "The conversation is where the user left it.")
        let image = try fixture.image(scale: 2)
        XCTAssertGreaterThan(share(of: request, in: list.insetBy(dx: 24, dy: 0), of: image), 0.6)
        XCTAssertEqual(try fixture.look(of: button, in: image), .muted)
    }

    /// A design without demonstrations has nothing to list: its button is
    /// dimmed and does nothing, and the filter is off. It is off for each
    /// design the window comes to show.
    @MainActor
    func testTheFilterIsOffWithoutDemonstrationsAndForAnotherDesign() async throws {
        TestScreen.hold()
        var design = Design()
        let fixture = try Fixture { state, directory in
            let only = Self.revision(in: directory)
            state.revisions = [only]
            state.selectedRevisionID = only.id
            XCTAssertTrue(state.loadStoredRevision())
            state.messages = [ChatMessage(role: "user", content: "Design a lid.")] + Self.fillers(1...3)
        }
        defer { fixture.close() }
        let conversation = try await fixture.conversation()
        await fixture.settle(for: .milliseconds(200))
        let area = fixture.host.convert(conversation.bounds, from: conversation)
        let top = fixture.host.isFlipped ? area.minY : fixture.host.bounds.height - area.maxY
        var button = CGRect.zero
        for scale: CGFloat in [1, 2] {
            let image = try fixture.image(scale: scale)
            let buttons = try fixture.headerButtons(in: image, above: top)
            XCTAssertEqual(buttons.count, 4)
            guard buttons.count == 4 else { return }
            button = buttons[1]
            XCTAssertEqual(try fixture.looks(of: buttons, in: image), [.muted, .dimmed, .muted, .muted],
                           "The demonstrations button alone is dimmed at \(Int(scale))x.")
        }
        try fixture.click(CGPoint(x: button.midX, y: button.midY))
        await fixture.settle(for: .milliseconds(200))
        XCTAssertFalse(fixture.filter.isOn, "A disabled button does nothing.")
        fixture.filter.isOn = true
        try await fixture.wait("The filter turns itself off with nothing to list.") { !fixture.filter.isOn }
        XCTAssertEqual(fixture.scrolls.count, 1)

        // With demonstrations the button works, until they are gone.
        design.make(in: fixture.state, fixture.directory)
        await fixture.settle(for: .milliseconds(200))
        XCTAssertEqual(try fixture.look(of: button, in: try fixture.image(scale: 2)), .muted)
        try fixture.click(CGPoint(x: button.midX, y: button.midY))
        try await fixture.wait("The button lists the demonstrations.") { fixture.filter.isOn && fixture.scrolls.count == 2 }
        XCTAssertEqual(try fixture.look(of: button, in: try fixture.image(scale: 2)), .accent)
        fixture.state.messages.removeAll { $0.demonstrations != nil }
        try await fixture.wait("The filter turns off once nothing is listed.") { !fixture.filter.isOn && fixture.scrolls.count == 1 }

        // Another design in the window starts with the filter off, whether
        // or not it has demonstrations.
        design.make(in: fixture.state, fixture.directory)
        fixture.filter.isOn = true
        try await fixture.wait("The demonstrations are listed again.") { fixture.scrolls.count == 2 }
        let other = LADProject(messages: fixture.state.messages, revisions: fixture.state.revisions,
                               selectedRevisionID: design.revisions[2], projectID: UUID(), projectName: "Another lid")
        fixture.state.loadProject(other, from: fixture.directory.appendingPathComponent("Another lid.lad"))
        try await fixture.wait("An opened design shows its conversation.") { !fixture.filter.isOn && fixture.scrolls.count == 1 }
        XCTAssertFalse(fixture.state.demonstrationCatalog.isEmpty, "The opened design has demonstrations to list.")
        fixture.filter.isOn = true
        try await fixture.wait("The opened design's demonstrations are listed.") { fixture.scrolls.count == 2 }
        fixture.state.newProject()
        try await fixture.wait("A new design shows its conversation.") { !fixture.filter.isOn && fixture.scrolls.count == 1 }
    }

    /// A row plays its demonstration as its response's control does, and a
    /// version's chip shows that version, both staying among the demonstrations.
    @MainActor
    func testARowPlaysAndAChipShowsItsVersionAmongTheDemonstrations() async throws {
        TestScreen.hold()
        var design = Design()
        let fixture = try Fixture { state, directory in design.make(in: state, directory) }
        defer { fixture.close() }
        let state = fixture.state
        let conversation = try await fixture.conversation()
        let column = try await fixture.column(), area = fixture.host.convert(conversation.bounds, from: conversation)
        let top = fixture.host.isFlipped ? area.minY : fixture.host.bounds.height - area.maxY
        let list = CGRect(x: column.minX, y: top, width: column.width, height: area.height)
        fixture.filter.isOn = true
        try await fixture.wait("The demonstrations are listed.") { fixture.scrolls.count == 2 }
        await fixture.settle(for: .milliseconds(200))
        let image = try fixture.image(scale: 2)
        let plays = Self.rows(image.points(showing: NSColor(Palette.agent), in: list))
        let chips = Self.rows(image.points(showing: Self.blend(Palette.accent, 0.1, over: Palette.panel), in: list))
        XCTAssertEqual(plays.count, 8)
        XCTAssertEqual(chips.count, 3)
        guard plays.count == 8, chips.count == 3 else { return }

        // The seventh row is the displayed version's first demonstration.
        let shown = design.listed[6]
        try fixture.click(CGPoint(x: plays[6].midX, y: plays[6].midY))
        try await fixture.wait("A row's play button plays its demonstration.") {
            state.isDemonstrationLive(responseMessageID: design.responses[shown.response], index: shown.index)
        }
        XCTAssertEqual(state.demonstrationDisplay?.isPlaying, true)
        XCTAssertTrue(fixture.filter.isOn)
        // The row is live: its control widens into pause and stop.
        await fixture.settle(for: .milliseconds(400))
        let live = Self.rows(try fixture.image(scale: 2).points(showing: NSColor(Palette.agent), in: list))
        let controls = try XCTUnwrap(live.min { abs($0.midY - plays[6].midY) < abs($1.midY - plays[6].midY) })
        XCTAssertGreaterThan(controls.width, plays[6].width + 10, "The playing row shows pause and stop.")
        XCTAssertEqual(live.count, 9, "The playing row alone shows its progress under its controls.")
        // Its title plays or pauses it too, as in its response.
        try fixture.click(CGPoint(x: plays[6].midX + 80, y: plays[6].midY))
        try await fixture.wait("A row's title pauses its playing demonstration.") { state.demonstrationDisplay?.isPlaying == false }

        // A row of another version shows that version to play, as its response's control does.
        let other = design.listed[0]
        try fixture.click(CGPoint(x: plays[0].midX, y: plays[0].midY))
        try await fixture.wait("A row of another version plays on that version.") {
            state.selectedRevisionID == design.revisions[0] &&
                state.isDemonstrationLive(responseMessageID: design.responses[other.response], index: other.index)
        }
        state.endDemonstrationPlayback()
        try await fixture.wait("Stop returns to the version shown before.") { state.selectedRevisionID == design.revisions[2] }

        // The second version's chip shows it.
        try fixture.click(CGPoint(x: chips[1].midX, y: chips[1].midY))
        try await fixture.wait("A version's chip shows the version.") { state.selectedRevisionID == design.revisions[1] }
        XCTAssertTrue(fixture.filter.isOn, "Showing a version stays among the demonstrations.")
        XCTAssertEqual(fixture.scrolls.count, 2)
        XCTAssertNil(state.conversationFocus, "Showing a version from its chip reveals no request.")

        // While the agent works the chips wait, since showing a version ends the work.
        state.isWorking = true
        await fixture.settle(for: .milliseconds(200))
        try fixture.click(CGPoint(x: chips[0].midX, y: chips[0].midY))
        await fixture.settle(for: .milliseconds(200))
        XCTAssertEqual(state.selectedRevisionID, design.revisions[1])
        XCTAssertTrue(state.isWorking)
        state.isWorking = false
    }

    /// A row's button shows its response in the conversation, and so does
    /// any other reveal of a message.
    @MainActor
    func testShowingAResponseLeavesTheDemonstrationsForTheConversation() async throws {
        TestScreen.hold()
        var design = Design()
        let fixture = try Fixture { state, directory in design.make(in: state, directory) }
        defer { fixture.close() }
        let state = fixture.state
        let conversation = try await fixture.conversation()
        let column = try await fixture.column(), area = fixture.host.convert(conversation.bounds, from: conversation)
        let top = fixture.host.isFlipped ? area.minY : fixture.host.bounds.height - area.maxY
        let list = CGRect(x: column.minX, y: top, width: column.width, height: area.height)
        await fixture.scroll(conversation, toDistanceFromTop: 0)
        fixture.filter.isOn = true
        try await fixture.wait("The demonstrations are listed.") { fixture.scrolls.count == 2 }
        await fixture.settle(for: .milliseconds(200))
        let plays = Self.rows(try fixture.image(scale: 2).points(showing: NSColor(Palette.agent), in: list))
        XCTAssertEqual(plays.count, 8)
        guard plays.count == 8 else { return }

        // The button at the end of the sixth row, the second version's last.
        let row = design.listed[5]
        try fixture.click(CGPoint(x: column.maxX - 20 - 4 - 11, y: plays[5].midY))
        try await fixture.wait("A row's button shows the conversation.") { !fixture.filter.isOn && fixture.scrolls.count == 1 }
        XCTAssertEqual(state.conversationFocus?.messageID, design.responses[row.response])
        XCTAssertEqual(state.conversationFocus?.reveals, true)
        try await fixture.wait("The conversation scrolls to the response.") { fixture.distanceFromTop(conversation) > 600 }
        XCTAssertNil(state.demonstrationDisplay, "Showing a response plays nothing.")
        // The response is marked: its border is the accent color.
        await fixture.settle(for: .milliseconds(300))
        XCTAssertFalse(try fixture.image(scale: 2).points(showing: NSColor(Palette.accent), in: list).isEmpty)

        // A request shown with its version keeps the list; a revealed one leaves it.
        fixture.filter.isOn = true
        try await fixture.wait("The demonstrations are listed again.") { fixture.scrolls.count == 2 }
        let request = try XCTUnwrap(state.messages.first { $0.role == "user" }?.id)
        state.revisions[0].userMessageID = request
        state.selectRevisionRevealingRequest(design.revisions[0])
        try await fixture.wait("Revealing a version's request shows the conversation.") { !fixture.filter.isOn && fixture.scrolls.count == 1 }
        try await fixture.wait("The conversation scrolls to the request.") { fixture.distanceFromTop(conversation) < 100 }

        // The dock's Show Response does too.
        fixture.filter.isOn = true
        try await fixture.wait("The demonstrations are listed once more.") { fixture.scrolls.count == 2 }
        state.selectRevision(design.revisions[2])
        XCTAssertTrue(state.showDemonstration(responseMessageID: design.responses[3]))
        state.revealDemonstrationResponse()
        try await fixture.wait("Show Response shows the conversation.") { !fixture.filter.isOn && fixture.scrolls.count == 1 }
        XCTAssertEqual(state.conversationFocus?.messageID, design.responses[3])
        state.revealDemonstrationResponse(messageID: request)
        XCTAssertEqual(state.conversationFocus?.messageID, design.responses[3], "Only a response with demonstrations is revealed as one.")
    }

    /// A request the user sends shows in the conversation, whether it starts
    /// or waits in the queue. Saving a queued request's edit sends nothing,
    /// and a queued request that starts by itself leaves the demonstrations
    /// listed.
    @MainActor
    func testSendingARequestLeavesTheDemonstrationsForTheConversation() async throws {
        TestScreen.hold()
        var design = Design()
        let fixture = try Fixture { state, directory in design.make(in: state, directory) }
        defer { fixture.close() }
        let state = fixture.state
        let conversation = try await fixture.conversation()
        /// Presses Return in the request editor once it shows `text`.
        func pressReturn(with text: String) async throws {
            state.prompt = text
            try await fixture.composer(showing: text).keyDown(with: try fixture.returnKey())
        }
        func list(_ what: String) async throws {
            fixture.filter.isOn = true
            try await fixture.wait(what) { fixture.filter.isOn && fixture.scrolls.count == 2 }
        }

        // While the agent works, a sent request waits in the queue.
        state.isWorking = true
        try await list("The demonstrations are listed.")
        try await pressReturn(with: "Add a gasket groove.")
        XCTAssertEqual(state.queuedRequests.map(\.content), ["Add a gasket groove."])
        try await fixture.wait("A request sent to the queue shows the conversation.") { !fixture.filter.isOn && fixture.scrolls.count == 1 }

        // Saving the queued request's edit sends nothing.
        try await list("The demonstrations are listed again.")
        let queued = try XCTUnwrap(state.queuedRequests.first?.id)
        state.beginEditingQueuedRequest(id: queued)
        XCTAssertEqual(state.editingQueuedRequestID, queued)
        try await pressReturn(with: "Add a gasket groove 2 mm deep.")
        XCTAssertNil(state.editingQueuedRequestID)
        XCTAssertEqual(state.queuedRequests.map(\.content), ["Add a gasket groove 2 mm deep."])
        await fixture.settle(for: .milliseconds(200))
        XCTAssertTrue(fixture.filter.isOn, "Saving a queued request's edit leaves the demonstrations listed.")
        XCTAssertEqual(fixture.scrolls.count, 2)

        // The queued request starts by itself once the agent is done.
        // The fixture's design left its queue paused.
        state.resumeQueue()
        XCTAssertEqual(state.queuedRequests.count, 1, "The queue waits for the agent.")
        state.isWorking = false
        try await fixture.wait("The queued request starts.") {
            state.messages.contains { $0.role == "user" && $0.content == "Add a gasket groove 2 mm deep." }
        }
        await fixture.settle(for: .milliseconds(200))
        XCTAssertTrue(fixture.filter.isOn, "A queued request that starts by itself leaves the demonstrations listed.")
        XCTAssertEqual(fixture.scrolls.count, 2)

        // A request that starts at once shows at the conversation's end.
        try await fixture.wait("The started request ends without an agent.", seconds: 10) { !state.isWorking }
        state.error = nil
        await fixture.scroll(conversation, toDistanceFromTop: 420)
        XCTAssertTrue(fixture.filter.isOn)
        try await pressReturn(with: "Round the lid's corners.")
        XCTAssertEqual(state.messages.last { $0.role == "user" }?.content, "Round the lid's corners.")
        try await fixture.wait("A sent request shows the conversation.") { !fixture.filter.isOn && fixture.scrolls.count == 1 }
        // The conversation rests with its last message above its 20-point
        // margin, also above the error of a request that fails without an agent.
        try await fixture.wait("The conversation shows the request at its end.") { fixture.distanceFromEnd(conversation) < 20.5 }
        await fixture.settle(for: .milliseconds(200))
        let column = try await fixture.column(), area = fixture.host.convert(conversation.bounds, from: conversation)
        let top = fixture.host.isFlipped ? area.minY : fixture.host.bounds.height - area.maxY
        let shown = CGRect(x: column.minX, y: top, width: column.width, height: area.height)
        let request = Self.blend(Palette.raised, 0.65, over: Palette.panel)
        for scale: CGFloat in [1, 2] {
            let image = try fixture.image(scale: scale)
            let buttons = try fixture.headerButtons(in: image, above: top)
            XCTAssertEqual(try fixture.looks(of: buttons, in: image), [.muted, .muted, .muted, .muted],
                           "The demonstrations button is off at \(Int(scale))x.")
            XCTAssertFalse(image.points(showing: request, in: shown).isEmpty, "The sent request shows at \(Int(scale))x.")
        }
        // The requests this test started finish saving before the design closes.
        await state.prepareToQuit()
    }

    /// Among the demonstrations, search finds only their titles, in the
    /// order listed, and scrolls the list to each.
    @MainActor
    func testSearchFindsOnlyTheListedTitles() async throws {
        TestScreen.hold()
        // Blank Braille patterns to find: their highlight as the current
        // match is the list's only unbroken run of its color.
        let blank = String(repeating: "\u{2800}", count: 4)
        var responses: [UUID] = []
        let fixture = try Fixture { state, directory in
            // Fourteen versions, each with its response's demonstrations.
            var revisions: [ProjectRevision] = [], messages = [ChatMessage(role: "user", content: "A lid with a latch \(blank).")]
            for number in 0..<14 {
                let revision = Self.revision(in: directory), response = UUID()
                revisions.append(revision)
                responses.append(response)
                let titles = number == 1 ? ["Hinge", "Latch \(blank) engages"] : number == 12 ? ["Lid", "Closed", "Latch \(blank) release"]
                    : ["Version \(number + 1) opens", "Version \(number + 1) closes"]
                messages.append(ChatMessage(id: response, role: "assistant", content: "Version \(number + 1) has a latch \(blank).",
                                            phase: "response", demonstrations: titles.map { Self.demonstration($0, on: revision.id) }))
            }
            // An answer about the second version comes last in the conversation.
            responses.append(UUID())
            messages.append(ChatMessage(id: responses[14], role: "assistant", content: "It did.", phase: "response",
                                        demonstrations: [Self.demonstration("The second \(blank) latch", on: revisions[1].id)]))
            state.revisions = revisions
            state.selectedRevisionID = revisions[13].id
            XCTAssertTrue(state.loadStoredRevision())
            state.messages = messages
        }
        defer { fixture.close() }
        let search = fixture.search
        let conversation = try await fixture.conversation()
        let column = try await fixture.column()
        search.show()
        search.query = blank
        try await fixture.wait("The conversation's search finds its text and titles.") { search.matchCount == 18 }
        await fixture.settle(for: .milliseconds(200))
        let area = fixture.host.convert(conversation.bounds, from: conversation)
        let top = fixture.host.isFlipped ? area.minY : fixture.host.bounds.height - area.maxY
        let shown = CGRect(x: column.minX, y: top, width: column.width, height: area.height)
        search.step(forward: true)
        try await fixture.wait("Search steps through the conversation.") { search.index == 1 }

        // Among the demonstrations it starts again, with their titles alone.
        fixture.filter.isOn = true
        try await fixture.wait("Search finds only the listed titles.") { search.matchCount == 3 && fixture.scrolls.count == 2 }
        let list = try XCTUnwrap(fixture.scrolls.first { $0 !== conversation })
        XCTAssertGreaterThan(list.documentView?.bounds.height ?? 0, list.contentSize.height + 600, "The list is much taller than its pane.")
        XCTAssertEqual(search.index, 0, "Search starts again from the first listed title.")
        let title = NSFont.systemFont(ofSize: 12, weight: .medium)
        try await assertCurrentMatchShows(blank, title, in: shown, of: fixture, "The first listed title")
        XCTAssertLessThan(fixture.distanceFromTop(list), 200)

        // The second version's later answer is listed with it, before the thirteenth's.
        search.step(forward: true)
        try await fixture.wait("Search steps to the next listed title.") { search.index == 1 }
        try await assertCurrentMatchShows(blank, title, in: shown, of: fixture, "A later answer's title")
        XCTAssertLessThan(fixture.distanceFromTop(list), 200)
        search.step(forward: true)
        try await fixture.wait("Search scrolls the list to a title further down.") { search.index == 2 && fixture.distanceFromTop(list) > 600 }
        try await assertCurrentMatchShows(blank, title, in: shown, of: fixture, "A title further down the list")
        search.step(forward: true)
        try await fixture.wait("Stepping wraps to the first listed title.") { search.index == 0 && fixture.distanceFromTop(list) < 200 }
        search.step(forward: false)
        try await fixture.wait("Stepping wraps back to the last listed title.") { search.index == 2 && fixture.distanceFromTop(list) > 600 }

        // Back in the conversation it searches all of it, from its first match.
        fixture.filter.isOn = false
        try await fixture.wait("Search finds the conversation again.") { search.matchCount == 18 && fixture.scrolls.count == 1 }
        XCTAssertEqual(search.index, 0)
        try await fixture.wait("The conversation shows its first match.") { fixture.distanceFromTop(conversation) < 200 }

        // Turning the filter on during a search scrolls the list to its first match.
        search.query = "release"
        try await fixture.wait("Search finds a title in the conversation.") { search.matchCount == 1 }
        fixture.filter.isOn = true
        try await fixture.wait("The list shows its first match.") { fixture.scrolls.count == 2 }
        let again = try XCTUnwrap(fixture.scrolls.first { $0 !== conversation })
        try await fixture.wait("The list scrolls to its only match.") { search.matchCount == 1 && fixture.distanceFromTop(again) > 600 }

        // A response revealed during a search shows, not the search's first
        // match, which is at the conversation's top.
        search.query = blank
        try await fixture.wait("Search finds the listed titles again.") { search.matchCount == 3 }
        fixture.state.revealDemonstrationResponse(messageID: responses[9])
        try await fixture.wait("Revealing a response shows the conversation.") { !fixture.filter.isOn && fixture.scrolls.count == 1 }
        try await fixture.wait("Search finds the conversation from its first match.") { search.matchCount == 18 && search.index == 0 }
        try await fixture.wait("The conversation shows the revealed response.") { fixture.distanceFromTop(conversation) > 500 }
        await fixture.settle(for: .milliseconds(600))
        XCTAssertGreaterThan(fixture.distanceFromTop(conversation), 500, "The search does not scroll away from the revealed response.")
    }

    /// The area shows the current match's color in an unbroken run as long
    /// as the blank text found, as only the current match's highlight is.
    /// Drawn at 1x and at 2x, whichever the display is.
    @MainActor
    private func assertCurrentMatchShows(_ blank: String, _ font: NSFont, in area: CGRect, of fixture: Fixture, _ what: String,
                                         file: StaticString = #filePath, line: UInt = #line) async throws {
        let width = (blank as NSString).size(withAttributes: [.font: font]).width
        for scale: CGFloat in [1, 2] {
            var longest: CGFloat = 0
            let deadline = ContinuousClock.now + .seconds(3)
            repeat {
                await fixture.settle()
                longest = try fixture.image(scale: scale).longestRun(of: NSColor(Palette.accent), in: area)
            } while (longest < width * 0.6 || longest > width * 1.3) && ContinuousClock.now < deadline
            XCTAssertGreaterThan(longest, width * 0.6, "\(what) shows its current match in view at \(Int(scale))x.", file: file, line: line)
            XCTAssertLessThan(longest, width * 1.3, "\(what) shows its current match alone at \(Int(scale))x.", file: file, line: line)
        }
    }

    // MARK: Pixels

    /// A color at an opacity on another, as the pane composites them.
    private static func blend(_ color: Color, _ opacity: CGFloat, over backdrop: Color) -> NSColor {
        let top = NSColor(color).usingColorSpace(.sRGB)!, bottom = NSColor(backdrop).usingColorSpace(.sRGB)!
        func mix(_ component: KeyPath<NSColor, CGFloat>) -> CGFloat {
            bottom[keyPath: component] + (top[keyPath: component] - bottom[keyPath: component]) * opacity
        }
        return NSColor(srgbRed: mix(\.redComponent), green: mix(\.greenComponent), blue: mix(\.blueComponent), alpha: 1)
    }

    /// The bounds of each run of points down the image, top to bottom:
    /// points less than 6 apart in height are of one row.
    private static func rows(_ points: [CGPoint]) -> [CGRect] { runs(points, along: \.y, apart: 6) }

    fileprivate static func runs(_ points: [CGPoint], along axis: KeyPath<CGPoint, CGFloat>, apart: CGFloat) -> [CGRect] {
        var runs: [[CGPoint]] = []
        for point in points.sorted(by: { $0[keyPath: axis] < $1[keyPath: axis] }) {
            if let last = runs.last?.last, point[keyPath: axis] - last[keyPath: axis] < apart { runs[runs.count - 1].append(point) }
            else { runs.append([point]) }
        }
        return runs.map { run in
            let xs = run.map(\.x), ys = run.map(\.y)
            return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        }
    }
}

@MainActor
private extension ConversationDemonstrationFilterTests.Fixture {
    /// What the conversation's header draws right of its title, in the band
    /// above the conversation's top: its buttons' bounds, left to right, in
    /// points from the view's top left.
    func headerButtons(in image: NSBitmapImageRep, above top: CGFloat) throws -> [CGRect] {
        let scroll = try XCTUnwrap(scrolls.first)
        let area = host.convert(scroll.bounds, from: scroll)
        let band = CGRect(x: area.minX + 110, y: top - 46, width: area.width - 114, height: 38)
        let backdrop = NSColor(Palette.panel)
        let drawn = image.points(in: band) { !image.shows(backdrop, at: $0, within: 16) }
        return ConversationDemonstrationFilterTests.runs(drawn, along: \.x, apart: 4)
    }

    /// How a header button is drawn: in the accent color while on, muted
    /// while off, and dimmed while disabled.
    enum Look: Equatable { case accent, muted, dimmed, unclear }

    /// The looks of the header's buttons. Only the demonstrations button, the
    /// second, is ever disabled. Others' symbols have thinner strokes, which
    /// at 1x can cover little more than half of any pixel.
    func looks(of buttons: [CGRect], in image: NSBitmapImageRep) throws -> [Look] {
        try buttons.enumerated().map { try look(of: $0.element, in: image, mutedFrom: $0.offset == 1 ? 0.65 : 0.45) }
    }

    /// A header button's look, by the pixel its symbol covers most: thin
    /// strokes cover none whole at 1x, so its color is compared along the
    /// way from the pane's color to each look's.
    func look(of button: CGRect, in image: NSBitmapImageRep, mutedFrom full: Double = 0.65) throws -> Look {
        let pane = image.components(of: NSColor(Palette.panel))
        func offset(_ color: (red: Int, green: Int, blue: Int)) -> SIMD3<Double> {
            SIMD3(Double(color.red - pane.red), Double(color.green - pane.green), Double(color.blue - pane.blue))
        }
        func length(_ vector: SIMD3<Double>) -> Double { (vector * vector).sum().squareRoot() }
        let strongest = try XCTUnwrap(image.points(in: button) { _ in true }.map { offset(image.components(at: $0)) }
            .max { length($0) < length($1) })
        let accent = offset(image.components(of: NSColor(Palette.accent))), muted = offset(image.components(of: NSColor(Palette.muted)))
        /// How far along the way to a color the pixel is, and how far off that way.
        func along(_ color: SIMD3<Double>) -> (share: Double, off: Double) {
            let share = (strongest * color).sum() / (color * color).sum()
            return (share, length(strongest - color * share))
        }
        let toAccent = along(accent), toMuted = along(muted)
        if toAccent.off < toMuted.off { return toAccent.share > 0.6 ? .accent : .unclear }
        // A disabled button draws at half strength by itself, and dimmed at a quarter.
        return toMuted.share > full ? .muted : toMuted.share < 0.4 ? .dimmed : .unclear
    }
}

/// An image of a view drawn whole, with points counted from its top left.
private extension NSBitmapImageRep {
    private var scale: CGFloat { CGFloat(pixelsWide) / size.width }

    private func components(x: Int, y: Int) -> (red: Int, green: Int, blue: Int) {
        let data = bitmapData!
        let offset = y * bytesPerRow + x * bitsPerPixel / 8 + (bitmapFormat.contains(.alphaFirst) ? 1 : 0)
        return (Int(data[offset]), Int(data[offset + 1]), Int(data[offset + 2]))
    }

    /// The color of the pixel whose center is the point.
    func components(at point: CGPoint) -> (red: Int, green: Int, blue: Int) {
        components(x: Int(point.x * scale), y: Int(point.y * scale))
    }

    func components(of color: NSColor) -> (red: Int, green: Int, blue: Int) {
        let color = color.usingColorSpace(colorSpace) ?? color
        return (Int((color.redComponent * 255).rounded()), Int((color.greenComponent * 255).rounded()), Int((color.blueComponent * 255).rounded()))
    }

    /// Whether the pixel whose center is the point shows the color.
    func shows(_ color: NSColor, at point: CGPoint, within tolerance: Int = 3) -> Bool {
        let wanted = components(of: color), shown = components(x: Int(point.x * scale), y: Int(point.y * scale))
        return abs(shown.red - wanted.red) <= tolerance && abs(shown.green - wanted.green) <= tolerance &&
            abs(shown.blue - wanted.blue) <= tolerance
    }

    /// The centers, in points, of the pixels whose centers lie in the area and pass.
    func points(in area: CGRect, where passes: (CGPoint) -> Bool) -> [CGPoint] {
        var points: [CGPoint] = []
        let columns = max(0, Int((area.minX * scale).rounded(.up)))..<min(pixelsWide, Int((area.maxX * scale).rounded(.up)))
        let rows = max(0, Int((area.minY * scale).rounded(.up)))..<min(pixelsHigh, Int((area.maxY * scale).rounded(.up)))
        guard !columns.isEmpty, !rows.isEmpty else { return [] }
        for y in rows {
            for x in columns {
                let center = CGPoint(x: (CGFloat(x) + 0.5) / scale, y: (CGFloat(y) + 0.5) / scale)
                if area.contains(center), passes(center) { points.append(center) }
            }
        }
        return points
    }

    /// The centers, in points, of the area's pixels showing the color.
    func points(showing color: NSColor, in area: CGRect) -> [CGPoint] {
        let wanted = components(of: color)
        return points(in: area) { point in
            let shown = components(x: Int(point.x * scale), y: Int(point.y * scale))
            return abs(shown.red - wanted.red) <= 3 && abs(shown.green - wanted.green) <= 3 && abs(shown.blue - wanted.blue) <= 3
        }
    }

    /// The longest unbroken run of the color along a row of the area, in points.
    func longestRun(of color: NSColor, in area: CGRect) -> CGFloat {
        var best = 0, run = 0, last: CGPoint?
        for point in points(showing: color, in: area) {
            if let last, last.y == point.y, abs(point.x - last.x - 1 / scale) < 0.01 { run += 1 } else { run = 1 }
            best = max(best, run)
            last = point
        }
        return CGFloat(best) / scale
    }
}
