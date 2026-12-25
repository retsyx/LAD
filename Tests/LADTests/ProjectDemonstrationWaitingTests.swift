import AppKit
import SwiftUI
import XCTest
@testable import LAD

/// A demonstration of a version that has to be built waits for it, and its
/// row in the conversation follows however the wait ends.
final class ProjectDemonstrationWaitingTests: XCTestCase {
    /// The ways a wait ends without its version, by what the user does.
    @MainActor
    private static let ends: [(name: String, end: (AppState, Design) async throws -> Void)] = [
        ("the build fails", { state, _ in
            for _ in 0..<1_000 where state.isWorking { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNotNil(state.error)
        }),
        ("Stop in the row", { state, _ in state.endDemonstrationPlayback() }),
        ("LAD's work is stopped", { state, _ in state.cancel() }),
        ("another version is chosen", { state, design in state.selectRevision(design.shownID) }),
        ("the version is built again", { state, _ in state.rebuild() }),
        ("the 3D printing version is shown", { state, _ in state.printVersionView = true }),
        ("the 3D printing layout is shown", { state, _ in state.printLayoutView = true }),
        ("the design is closed", { state, _ in state.newProject() }),
    ]

    @MainActor
    func testARowStopsWaitingHoweverTheWaitEnds() async throws {
        for (name, end) in Self.ends {
            for responseID in [\Design.singleID, \Design.severalID] {
                let design = try Design(script: "result = None", python: "/missing/python")
                defer { design.remove() }
                let state = design.state, id = design[keyPath: responseID]
                state.startDemonstration(responseMessageID: id)
                XCTAssertTrue(state.isDemonstrationLive(responseMessageID: id), "It waits for its version.")
                XCTAssertNil(state.demonstrationDisplay)
                XCTAssertTrue(state.isWorking)
                let redrawn = expectation(description: "The row follows when \(name).")
                withObservationTracking { _ = state.isDemonstrationLive(responseMessageID: id) } onChange: { redrawn.fulfill() }

                try await end(state, design)
                XCTAssertFalse(state.isDemonstrationLive(responseMessageID: id), name)
                await fulfillment(of: [redrawn], timeout: 1)

                // Nothing of the wait is left to start by itself later.
                state.printVersionView = false
                state.printLayoutView = false
                if state.selectedRevisionID == design.builtID { try design.giveVersionItsGeometry() }
                if state.selectedRevisionID != nil { XCTAssertTrue(state.loadStoredRevision()) }
                await Task.yield()
                XCTAssertNil(state.demonstrationDisplay, name)
                XCTAssertFalse(state.isDemonstrationLive(responseMessageID: id), name)
                await state.prepareToQuit()
            }
        }
    }

    /// A 3D printing view ends a demonstration that waits for its version as
    /// it ends one already playing: the user stays on that version, also when
    /// Stop ends the demonstration played again later.
    @MainActor
    func testA3DPrintingViewEndsAWaitLikeAPlayingDemonstration() async throws {
        for (name, view) in [("version", \AppState.printVersionView), ("layout", \AppState.printLayoutView)] {
            for responseID in [\Design.singleID, \Design.severalID] {
                for plays in [false, true] {
                    let context = "\(plays ? "Playing" : "Waiting"), 3D printing \(name)"
                    let design = try Design(script: "result = None", python: "/missing/python")
                    defer { design.remove() }
                    let state = design.state, id = design[keyPath: responseID]
                    if plays { try design.giveVersionItsGeometry() }
                    state.startDemonstration(responseMessageID: id)
                    XCTAssertEqual(state.demonstrationDisplay != nil, plays, context)
                    XCTAssertTrue(state.isDemonstrationLive(responseMessageID: id), context)

                    state[keyPath: view] = true
                    XCTAssertFalse(state.isDemonstrationLive(responseMessageID: id), context)
                    XCTAssertEqual(state.selectedRevisionID, design.builtID, context)
                    for _ in 0..<1_000 where state.isWorking { try await Task.sleep(for: .milliseconds(10)) }
                    state[keyPath: view] = false
                    if !plays {
                        try design.giveVersionItsGeometry()
                        XCTAssertTrue(state.loadStoredRevision())
                    }
                    XCTAssertNil(state.demonstrationDisplay, context)

                    state.startDemonstration(responseMessageID: id)
                    XCTAssertEqual(state.demonstrationDisplay?.responseMessageID, id, context)
                    state.endDemonstrationPlayback()
                    XCTAssertEqual(state.selectedRevisionID, design.builtID, context)
                    await state.prepareToQuit()
                }
            }
        }
    }

    /// The view that Stop gives back once the user's version is built again
    /// is given up with a 3D printing view, not kept for a much later build.
    @MainActor
    func testA3DPrintingViewLeavesNoViewToGiveBackLater() async throws {
        for (name, view) in [("version", \AppState.printVersionView), ("layout", \AppState.printLayoutView)] {
            let design = try Design(script: "result = cq.Workplane().box(4, 4, 2)", python: nil)
            defer { design.remove() }
            let state = design.state
            func build() async throws {
                for _ in 0..<3_000 where state.isWorking { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertFalse(state.isWorking, name)
                XCTAssertNil(state.error, name)
                XCTAssertNotNil(state.mesh, name)
            }
            try design.demonstrate(design.shownID)
            state.selectRevision(design.builtID)
            try await build()
            let viewport = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            viewport.update(mesh: state.mesh, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [])
            state.viewportView = viewport
            state.startDemonstration(responseMessageID: design.severalID)
            XCTAssertNotNil(state.demonstrationDisplay, name)

            try design.dropGeometry(of: design.builtID)
            state.endDemonstrationPlayback()
            XCTAssertEqual(state.selectedRevisionID, design.builtID, name)
            XCTAssertTrue(state.isWorking, "The user's version is built again.")
            state[keyPath: view] = true
            try await build()
            for _ in 0..<3_000 where state.isPreparingPrintView { try await Task.sleep(for: .milliseconds(10)) }
            state[keyPath: view] = false

            state.rebuild()
            try await build()
            XCTAssertEqual(state.viewportCommand?.action, .fit, name)
            await state.prepareToQuit()
        }
    }

    /// Stop while a demonstration still waits, in its row or for all of LAD's
    /// work, returns to the user's version and view, as it does once the
    /// demonstration plays.
    @MainActor
    func testStopWhileWaitingReturnsToTheUsersVersionAndView() async throws {
        for (responseID, stop) in [(\Design.singleID, { $0.endDemonstrationPlayback() }), (\Design.severalID, { $0.endDemonstrationPlayback() }),
                                   (\Design.severalID, { $0.stopGeneration() })] as [(KeyPath<Design, UUID>, @MainActor (AppState) -> Void)] {
            let design = try Design(script: "result = None", python: "/missing/python")
            defer { design.remove() }
            let state = design.state, id = design[keyPath: responseID]
            let viewport = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            viewport.update(mesh: state.mesh, mode: .edges, grid: false, command: ViewportCommand(.left), selectedSolids: [], hiddenSolids: [])
            state.viewportView = viewport
            let camera = viewport.userCameraRig
            state.selectParts([1])
            state.startDemonstration(responseMessageID: id)
            XCTAssertTrue(state.isDemonstrationLive(responseMessageID: id))

            let messages = state.messages.count
            stop(state)
            XCTAssertFalse(state.isDemonstrationLive(responseMessageID: id))
            XCTAssertFalse(state.isWorking, "Nothing waits for that version any more.")
            XCTAssertEqual(state.messages.count, messages, "No request was stopped.")
            XCTAssertEqual(state.selectedRevisionID, design.shownID)
            XCTAssertNotNil(state.mesh)
            XCTAssertEqual(state.selectedSolids, [1])
            XCTAssertEqual(state.viewportCommand?.action, .view(camera, section: nil))
            XCTAssertNil(state.error)
            await state.prepareToQuit()
        }
    }

    /// A queued request that starts once the version is built keeps that
    /// build when the wait ends.
    @MainActor
    func testStopWhileWaitingKeepsTheVersionAQueuedRequestWaitsFor() async throws {
        let design = try Design(script: "import time\ntime.sleep(600)", python: nil)
        defer { design.remove() }
        let state = design.state
        state.startDemonstration(responseMessageID: design.severalID)
        state.prompt = "Make it taller"
        state.submit()
        XCTAssertEqual(state.queuedRequests.count, 1, state.error ?? "")
        state.resumeQueue()
        state.endDemonstrationPlayback()
        XCTAssertFalse(state.isDemonstrationLive(responseMessageID: design.severalID))
        XCTAssertEqual(state.selectedRevisionID, design.builtID)
        XCTAssertTrue(state.isWorking)
        XCTAssertFalse(state.queuePaused)

        // Stop for all of LAD's work ends the build and pauses the queue.
        state.stopGeneration()
        XCTAssertFalse(state.isWorking)
        XCTAssertTrue(state.queuePaused)
        await state.prepareToQuit()
    }

    /// Play tries again on a version that could not be built, and Stop still
    /// returns to the version the user had before.
    @MainActor
    func testPlayTriesAgainAfterAFailedBuild() async throws {
        for responseID in [\Design.singleID, \Design.severalID] {
            let design = try Design(script: "result = None", python: "/missing/python")
            defer { design.remove() }
            let state = design.state, id = design[keyPath: responseID]
            func waitForBuild() async throws {
                for _ in 0..<1_000 where state.isWorking { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertFalse(state.isWorking)
            }
            state.startDemonstration(responseMessageID: id)
            try await waitForBuild()
            XCTAssertTrue(state.canStartDemonstration(responseMessageID: id))

            state.error = nil
            state.startDemonstration(responseMessageID: id)
            XCTAssertTrue(state.isWorking, "The version is built again.")
            XCTAssertTrue(state.isDemonstrationLive(responseMessageID: id))
            try await waitForBuild()
            XCTAssertNotNil(state.error, "What failed again is reported again.")
            XCTAssertFalse(state.isDemonstrationLive(responseMessageID: id))

            try design.giveVersionItsGeometry()
            state.startDemonstration(responseMessageID: id)
            XCTAssertEqual(state.demonstrationDisplay?.responseMessageID, id)
            state.endDemonstrationPlayback()
            XCTAssertEqual(state.selectedRevisionID, design.shownID)
            await state.prepareToQuit()
        }
    }

    /// The rows as they are drawn while versions are really built: one whose
    /// program fails, one that is still running when the user stops waiting,
    /// and one that is displayed.
    @MainActor
    func testRowsAreDrawnAsTheirDemonstrationsWait() async throws {
        TestScreen.hold()
        for (script, end) in [
            ("raise ValueError('no lid')", nil),
            ("import time\ntime.sleep(600)", { state, _ in state.endDemonstrationPlayback() }),
            ("import time\ntime.sleep(600)", { state, _ in state.cancel() }),
            ("import time\ntime.sleep(600)", { state, design in state.selectRevision(design.shownID) }),
            ("result = cq.Workplane().box(4, 4, 2)", nil),
        ] as [(String, (@MainActor (AppState, Design) -> Void)?)] {
            let design = try Design(script: script, python: nil)
            defer { design.remove() }
            let state = design.state
            let host = NSHostingView(rootView: WorkspaceView(state: state))
            // Tall enough for both rows above a failed build's error, without scrolling.
            let window = KeyWindow(contentRect: NSRect(x: 60, y: 120, width: 1080, height: 940), styleMask: [.titled],
                                   backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            window.orderFrontRegardless()
            defer { window.close() }

            let builds = script.contains("box")
            for (row, id) in [design.singleID, design.severalID].enumerated() {
                let context = "\(row == 0 ? "One step" : "Several steps"), \(script)"
                try await assertLiveRows([], in: host, "Before it plays. \(context)")
                state.startDemonstration(responseMessageID: id)
                if builds || end != nil { try await assertLiveRows([row], in: host, "While it waits. \(context)") }
                if let end { end(state, design) } else {
                    for _ in 0..<3_000 where state.isWorking { try await Task.sleep(for: .milliseconds(10)) }
                    XCTAssertFalse(state.isWorking, context)
                }
                XCTAssertEqual(state.demonstrationDisplay?.responseMessageID, builds ? id : nil, "\(context) \(state.error ?? "")")
                try await assertLiveRows(builds ? [row] : [], in: host, "Once the wait is over. \(context)")
                state.endDemonstrationPlayback()
                state.selectRevision(design.shownID)
                if builds, let index = state.revisions.firstIndex(where: { $0.id == design.builtID }) {
                    state.revisions[index].preview = nil
                }
            }
            await state.prepareToQuit()
        }
    }

    /// Which of the conversation's two rows are drawn as shown or about to
    /// be: with the agent-colored outline around the whole row.
    @MainActor
    private func assertLiveRows(_ expected: [Int], in host: NSView, _ message: String,
                                file: StaticString = #filePath, line: UInt = #line) async throws {
        var drawn: [Int]?, lines: [String] = []
        for _ in 0..<40 where drawn != expected {
            host.layoutSubtreeIfNeeded()
            host.window?.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
            (drawn, lines) = try liveRows(in: host, scale: 1)
            if drawn == expected { (drawn, lines) = try liveRows(in: host, scale: 2) }
        }
        XCTAssertEqual(drawn, expected, "\(message) Found \(lines).", file: file, line: line)
        struct WrongRows: Error {}
        // Going on would only keep the screen from other tests.
        if drawn != expected { throw WrongRows() }
    }

    /// The live rows, nil unless both rows are drawn, and where agent-colored lines are.
    @MainActor
    private func liveRows(in host: NSView, scale: CGFloat) throws -> (live: [Int]?, lines: [String]) {
        func scrolls(_ view: NSView) -> [NSScrollView] { [view as? NSScrollView].compactMap { $0 } + view.subviews.flatMap(scrolls) }
        // In an active window the header's button and the reply box's buttons
        // and text cursor are blue too, so only the conversation counts.
        let conversation = try XCTUnwrap(scrolls(host).map { host.convert($0.contentView.bounds, from: $0.contentView) }
            .filter { $0.minX > host.bounds.midX }.max { $0.height < $1.height }).intersection(host.bounds)
        let space = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)).colorSpace
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width * scale), pixelsHigh: Int(host.bounds.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)?.retagging(with: space))
        bitmap.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.bitmapData)
        // Agent-colored lines, those of a dimmed row included, joined into rows.
        // The agent's cyan has green as well as blue well above red. The
        // muted gray of the conversation's labels has blue alone, about 25
        // above red in an sRGB window.
        var rows: [(top: Int, bottom: Int, left: Int, right: Int)] = []
        for y in Int(conversation.minY * scale)..<Int(conversation.maxY * scale) {
            let line = (Int(conversation.minX * scale)..<Int(conversation.maxX * scale)).filter { x in
                let pixel = data + y * bitmap.bytesPerRow + x * bitmap.samplesPerPixel
                return Int(pixel[1]) - Int(pixel[0]) > 25 && Int(pixel[2]) - Int(pixel[0]) > 25
            }
            guard let left = line.first, let right = line.last else { continue }
            if let last = rows.last, CGFloat(y - last.bottom) < 8 * scale {
                rows[rows.count - 1] = (last.top, y, min(last.left, left), max(last.right, right))
            } else { rows.append((y, y, left, right)) }
        }
        return (rows.count == 2 ? rows.indices.filter { CGFloat(rows[$0].right - rows[$0].left) > 150 * scale } : nil,
                rows.map { "x \($0.left)-\($0.right) y \($0.top)-\($0.bottom)" })
    }

    /// A design showing one version, with a demonstration of one step and
    /// one of several of another that has to be built.
    @MainActor
    final class Design {
        let state: AppState
        let shownID: UUID, builtID: UUID
        let singleID = UUID(), severalID = UUID()
        private let fixture: DemonstrationToolFixture

        init(script: String, python: String?) throws {
            fixture = try DemonstrationToolFixture(jointed: false)
            let directory = fixture.directory.appendingPathComponent("save")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), python: python,
                             thumbnailRenderer: { _, _ in throw CancellationError() }, geometryCache: nil,
                             defaults: TestPreferences(codex: "/missing/codex").defaults)
            state.newProjectWithSubmittedRequest()
            let shown = ProjectRevision(model: fixture.model, preview: fixture.preview, parts: fixture.parts)
            let built = ProjectRevision(model: ModelSpec(title: "Lid", summary: "A lid", units: "mm", script: script))
            shownID = shown.id
            builtID = built.id
            state.revisions = [shown, built]
            state.selectedRevisionID = shownID
            XCTAssertTrue(state.loadStoredRevision())
            // Short enough for both rows to be in view.
            state.messages += [(singleID, 1), (severalID, 3)].map { id, steps in
                ChatMessage(id: id, role: "assistant", content: "Here it is.", phase: "response", demonstrations: [
                    ProjectDemonstration(title: "The lid", revisionID: builtID, scriptedAspects: [],
                                         steps: Array(repeating: ProjectDemonstrationStep(transition: 0, hold: 60), count: steps)),
                ])
            }
        }

        func giveVersionItsGeometry() throws {
            let index = try XCTUnwrap(state.revisions.firstIndex { $0.id == builtID })
            state.revisions[index].preview = fixture.preview
        }

        func dropGeometry(of revisionID: UUID) throws {
            let index = try XCTUnwrap(state.revisions.firstIndex { $0.id == revisionID })
            state.revisions[index].preview = nil
        }

        /// Both demonstrations show another version.
        func demonstrate(_ revisionID: UUID) throws {
            for id in [singleID, severalID] {
                let index = try XCTUnwrap(state.messages.firstIndex { $0.id == id })
                state.messages[index].demonstrations?[0].revisionID = revisionID
            }
        }

        func remove() {
            state.cancel()
            fixture.remove()
        }
    }
}
