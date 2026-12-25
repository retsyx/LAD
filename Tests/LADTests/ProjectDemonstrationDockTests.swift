import AppKit
import SwiftUI
import XCTest
@testable import LAD

/// The demonstration's control at the bottom of the viewport, as it is drawn
/// in its window.
final class ProjectDemonstrationDockTests: XCTestCase {
    /// A single step says its caption just as a step of several does, on a
    /// control that covers no more of the design.
    @MainActor
    func testASingleStepShowsItsCaptionLikeAStepOfSeveral() async throws {
        TestScreen.hold()
        let captions = [
            "The lid slides on the base.",
            "The lid slides along the base until its front edge meets the stop, leaving 2 mm for the seal and the hook.",
            String(String(repeating: "The hook on the underside passes the catch and holds the lid shut. ", count: 3).prefix(200)),
            "The lid slides on the base.\nThe hook holds it.",
        ]
        let (state, revisionID) = try loadedState()
        func respond(_ caption: String?, steps: Int) -> UUID {
            let step = ProjectDemonstrationStep(caption: caption, transition: 0, hold: 60)
            let response = ChatMessage(role: "assistant", content: "Here.", phase: "response", demonstrations: [
                ProjectDemonstration(title: "How the lid closes", revisionID: revisionID, scriptedAspects: [],
                                     steps: Array(repeating: step, count: steps)),
            ])
            state.messages += [ChatMessage(role: "user", content: "Show how the lid closes."), response]
            return response.id
        }
        let shown = captions.map { (caption: $0, one: respond($0, steps: 1), several: respond($0, steps: 4)) }
        let silent = respond(nil, steps: 1)

        for (width, look) in [(1080, NSAppearance.Name.darkAqua), (1900, .aqua)] as [(CGFloat, NSAppearance.Name)] {
            let host = NSHostingView(rootView: WorkspaceView(state: state))
            let window = NSWindow(contentRect: NSRect(x: 60, y: 120, width: width, height: 700), styleMask: [.titled],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: look)
            window.contentView = host
            window.orderFrontRegardless()
            defer { window.close() }

            for scale in [1, 2] as [CGFloat] {
                for (caption, one, several) in shown {
                    let context = "\(caption.count) characters, \(Int(width)) points wide, \(Int(scale))x"
                    let expected = try await dock(showing: several, of: state, in: host, scale: scale)
                    let single = try await dock(showing: one, of: state, in: host, scale: scale)
                    let words = try XCTUnwrap(single.caption, "No caption, \(context)"), like = try XCTUnwrap(expected.caption, context)
                    for (edge, other) in [(words.minX, like.minX), (words.minY, like.minY), (words.maxX, like.maxX), (words.maxY, like.maxY)] {
                        XCTAssertEqual(edge, other, accuracy: 1, "The caption is laid out alike, \(context)")
                    }
                    XCTAssertEqual(Double(single.captionInk), Double(expected.captionInk), accuracy: Double(expected.captionInk) * 0.05, context)
                    XCTAssertNotNil(single.title, "The title and the stop button stay below the caption, \(context)")
                    XCTAssertTrue(expected.outline.insetBy(dx: -1, dy: -1).contains(single.outline),
                                  "\(single.outline) covers more than \(expected.outline), \(context)")
                }
                let pill = try await dock(showing: silent, of: state, in: host, scale: scale)
                XCTAssertEqual(pill.outline.height, 30, accuracy: 0.5, "A step that says nothing keeps the small control.")
                XCTAssertNil(pill.caption)
            }
        }
        state.endDemonstrationPlayback()
        await state.prepareToQuit()
    }

    /// However many steps a demonstration has, each can be chosen, and the
    /// title and every button stay in the panel. Few steps have a bar each.
    @MainActor
    func testStepsLeaveRoomForTheTitleAndButtons() async throws {
        TestScreen.hold()
        let (state, revisionID) = try loadedState()
        let step = ProjectDemonstrationStep(caption: "The lid slides on the base.", transition: 0, hold: 60)
        func respond(steps: Int, several: Bool) -> UUID {
            let demonstration = ProjectDemonstration(title: "How the lid closes on its base", revisionID: revisionID, scriptedAspects: [],
                                                     steps: Array(repeating: step, count: steps))
            let other = ProjectDemonstration(id: "other", title: "The hook", revisionID: revisionID, scriptedAspects: [], steps: [step])
            let response = ChatMessage(role: "assistant", content: "Here.", phase: "response", demonstrations: several ? [demonstration, other] : [demonstration])
            state.messages += [ChatMessage(role: "user", content: "Show how the lid closes."), response]
            return response.id
        }
        let shown = [4, 8, 9, 20, 50, 64].flatMap { count in [false, true].map { (count: count, several: $0, id: respond(steps: count, several: $0)) } }
        // The narrowest viewport, and one wider than the panel gets.
        for width in [1080, 1900] as [CGFloat] {
            let host = NSHostingView(rootView: WorkspaceView(state: state))
            let window = FixedSizeWindow(contentRect: NSRect(x: 60, y: 120, width: width, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFrontRegardless()
            defer { window.close() }
            for (count, several, id) in shown {
                let context = "\(count) steps\(several ? " of one of several" : ""), \(Int(width)) points wide"
                var bars = [ClosedRange<CGFloat>](), panel = CGRect.zero
                for scale in [1, 2] as [CGFloat] {
                    // At its end every step is filled.
                    XCTAssertTrue(state.showDemonstration(responseMessageID: id, at: 60 * Double(count)))
                    let drawing = try await draw(host, scale: scale), viewport = drawing.viewport
                    panel = try XCTUnwrap(drawing.box(drawing.dockArea, where: Drawing.isAgent), "No control is drawn, \(context)").0
                    XCTAssertEqual(panel.width, min(viewport.width - 60, 620), accuracy: 1, context)
                    XCTAssertEqual(panel.midX, viewport.midX, accuracy: 1, context)
                    // Buttons are 26 points wide, and the panel's edge 12 from the last.
                    let row = CGRect(x: panel.minX, y: panel.maxY - 35, width: panel.width, height: 26)
                    func part(_ start: CGFloat, _ width: CGFloat) -> CGRect { CGRect(x: start, y: row.minY, width: width, height: row.height) }
                    for (name, center) in [("Previous", panel.minX + 25), ("Next", panel.minX + 89), ("Keep", panel.maxX - 55), ("Stop", panel.maxX - 25)] {
                        let icon = try XCTUnwrap(drawing.box(part(center - 13, 26), where: Drawing.isText), "\(name), \(context)").0
                        XCTAssertEqual(icon.midX, center, accuracy: 1.5, "\(name), \(context)")
                    }
                    bars = drawing.runs(from: panel.minX + 104, to: panel.maxX - 4, y: panel.maxY - 22, where: Drawing.isAgent)
                    XCTAssertTrue(bars.count == count || bars.count == 1, "\(bars.count) bars, \(context)")
                    let last = try XCTUnwrap(bars.last).upperBound
                    let texts = try XCTUnwrap(drawing.box(part(last + 1, panel.maxX - 72 - last), where: Drawing.isMuted), context).0
                    XCTAssertGreaterThan(texts.minX, last + 8, "The steps leave the count alone, \(context)")
                    // The count alone is up to 42 points wide.
                    XCTAssertGreaterThan(texts.width, 85, "The title follows the count, \(context)")
                    if count == 4, !several {
                        for (bar, next) in zip(bars, bars.dropFirst()) { XCTAssertEqual(next.lowerBound - bar.upperBound, 4, accuracy: 1, context) }
                        for bar in bars { XCTAssertEqual(bar.upperBound - bar.lowerBound, 40, accuracy: 1, context) }
                    }
                }
                // Each step where it is drawn, or its share of the one bar.
                let all = bars[0].lowerBound...(bars.last ?? bars[0]).upperBound, y = panel.maxY - 22
                for index in count > 20 && several ? [0, count / 2, count - 1] : Array(0..<count) {
                    let x = bars.count == count ? (bars[index].lowerBound + bars[index].upperBound) / 2
                        : all.lowerBound + (all.upperBound - all.lowerBound) * (CGFloat(index) + 0.5) / CGFloat(count)
                    try await click(CGPoint(x: x, y: y), in: host) { state.demonstrationDisplay?.frame.step == index }
                    XCTAssertEqual(state.demonstrationDisplay?.frame.step, index, context)
                }
                guard !several else { continue }
                try await click(CGPoint(x: panel.maxX - 130, y: y), in: host) { state.conversationFocus?.messageID == id }
                XCTAssertEqual(state.conversationFocus?.messageID, id, "Show response, \(context)")
                try await click(CGPoint(x: panel.maxX - 25, y: y), in: host) { state.demonstrationDisplay == nil }
                XCTAssertNil(state.demonstrationDisplay, "Stop, \(context)")
            }
            state.stopDemonstration()
        }
        await state.prepareToQuit()
    }

    /// Stop stays under the pointer where it is drawn, below the caption.
    @MainActor
    func testStopWorksBelowASingleStepsCaption() async throws {
        TestScreen.hold()
        let (state, revisionID) = try loadedState()
        let response = ChatMessage(role: "assistant", content: "Here.", phase: "response", demonstrations: [
            ProjectDemonstration(title: "How the lid closes", revisionID: revisionID, scriptedAspects: [],
                                 steps: [ProjectDemonstrationStep(caption: "The lid slides on the base.", transition: 0, hold: 60)]),
        ])
        state.messages = [ChatMessage(role: "user", content: "Show how the lid closes."), response]
        let host = NSHostingView(rootView: WorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 60, y: 120, width: 1080, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }

        let dock = try await dock(showing: response.id, of: state, in: host, scale: 2)
        XCTAssertNotNil(dock.caption)
        let title = try XCTUnwrap(dock.title)
        // The cross is the last thing in the row.
        try await click(CGPoint(x: title.maxX - 3, y: title.midY), in: host) { state.demonstrationDisplay == nil }
        XCTAssertNil(state.demonstrationDisplay)
        await state.prepareToQuit()
    }

    @MainActor
    private func loadedState() throws -> (AppState, UUID) {
        let fixture = try DemonstrationToolFixture(jointed: false)
        addTeardownBlock { fixture.remove() }
        let directory = fixture.directory.appendingPathComponent("save")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), python: "/missing/python",
                             thumbnailRenderer: { _, _ in throw CancellationError() }, defaults: TestPreferences(codex: "/missing/codex").defaults)
        state.newProjectWithSubmittedRequest()
        let revision = ProjectRevision(model: fixture.model, preview: fixture.preview, parts: fixture.parts)
        state.revisions = [revision]
        state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        return (state, revision.id)
    }

    /// Where the control's parts are drawn, in the host's points.
    private struct Dock {
        var outline: CGRect
        var caption: CGRect?
        var captionInk: Int
        var title: CGRect?
    }

    @MainActor
    private func dock(showing responseID: UUID, of state: AppState, in host: NSView, scale: CGFloat) async throws -> Dock {
        XCTAssertTrue(state.showDemonstration(responseMessageID: responseID))
        let drawing = try await draw(host, scale: scale), area = drawing.dockArea
        let outline = try XCTUnwrap(drawing.box(area, where: Drawing.isAgent), "No control is drawn.").0
        // The row of controls takes the panel's last 38 points.
        let boundary = max(outline.maxY - 38, area.minY)
        let above = CGRect(x: area.minX, y: area.minY, width: area.width, height: boundary - area.minY)
        let row = CGRect(x: area.minX, y: boundary, width: area.width, height: outline.maxY - boundary)
        let caption = drawing.box(above, where: Drawing.isText)
        return Dock(outline: outline, caption: caption?.0, captionInk: caption?.1 ?? 0, title: drawing.box(row, where: Drawing.isText)?.0)
    }

    /// The window as drawn, in the host's points.
    private struct Drawing {
        var bitmap: NSBitmapImageRep
        var scale: CGFloat
        var viewport: CGRect

        /// The lower half of the viewport, above its bar of pickers.
        var dockArea: CGRect { CGRect(x: viewport.minX, y: viewport.maxY - 280, width: viewport.width, height: 228) }

        static func isText(_ red: Int, _ green: Int, _ blue: Int) -> Bool { min(red, green, blue) > 150 && max(red, green, blue) - min(red, green, blue) < 30 }
        static func isMuted(_ red: Int, _ green: Int, _ blue: Int) -> Bool { min(red, green, blue) > 75 && blue - red < 45 }
        static func isAgent(_ red: Int, _ green: Int, _ blue: Int) -> Bool { blue - red > 60 }

        /// The pixels in `area` that match, and how many.
        func box(_ area: CGRect, where matches: (Int, Int, Int) -> Bool) -> (CGRect, Int)? {
            guard let data = bitmap.bitmapData else { return nil }
            var box = CGRect.null, count = 0
            for y in Int(area.minY * scale)..<Int(area.maxY * scale) { for x in Int(area.minX * scale)..<Int(area.maxX * scale) {
                let pixel = data + y * bitmap.bytesPerRow + x * bitmap.samplesPerPixel
                guard matches(Int(pixel[0]), Int(pixel[1]), Int(pixel[2])) else { continue }
                box = box.union(CGRect(x: CGFloat(x) / scale, y: CGFloat(y) / scale, width: 1 / scale, height: 1 / scale))
                count += 1
            } }
            return count > 0 ? (box, count) : nil
        }

        /// The stretches of matching pixels in the row at `y`.
        func runs(from start: CGFloat, to end: CGFloat, y: CGFloat, where matches: (Int, Int, Int) -> Bool) -> [ClosedRange<CGFloat>] {
            guard let data = bitmap.bitmapData else { return [] }
            var runs = [ClosedRange<CGFloat>](), first: Int?
            for x in Int(start * scale)...Int(end * scale) {
                let pixel = data + Int(y * scale) * bitmap.bytesPerRow + x * bitmap.samplesPerPixel
                let inside = x < Int(end * scale) && matches(Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
                if inside, first == nil { first = x }
                if !inside, let start = first { runs.append(CGFloat(start) / scale...CGFloat(x) / scale); first = nil }
            }
            return runs
        }
    }

    @MainActor
    private func draw(_ host: NSView, scale: CGFloat) async throws -> Drawing {
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            host.window?.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        func find(_ view: NSView) -> CADSceneView? { (view as? CADSceneView) ?? view.subviews.lazy.compactMap(find).first }
        let viewport = try XCTUnwrap(find(host))
        let space = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)).colorSpace
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width * scale), pixelsHigh: Int(host.bounds.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)?.retagging(with: space))
        bitmap.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return Drawing(bitmap: bitmap, scale: scale, viewport: host.convert(viewport.bounds, from: viewport))
    }

    /// Clicks at `point` of the host and waits for `done`.
    @MainActor
    private func click(_ point: CGPoint, in host: NSView, until done: () -> Bool) async throws {
        let window = try XCTUnwrap(host.window), location = host.convert(point, to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        for _ in 0..<100 where !done() { try await Task.sleep(for: .milliseconds(20)) }
    }
}
