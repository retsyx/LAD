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
        let point = host.convert(NSPoint(x: title.maxX - 3, y: title.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        for _ in 0..<100 where state.demonstrationDisplay != nil { try await Task.sleep(for: .milliseconds(20)) }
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
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            host.window?.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        func find(_ view: NSView) -> CADSceneView? { (view as? CADSceneView) ?? view.subviews.lazy.compactMap(find).first }
        let viewport = try XCTUnwrap(find(host)), area = host.convert(viewport.bounds, from: viewport)
        let space = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)).colorSpace
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width * scale), pixelsHigh: Int(host.bounds.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)?.retagging(with: space))
        bitmap.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.bitmapData)
        // The lower half of the viewport, above its bar of pickers.
        let columns = Int(area.minX * scale)..<Int(area.maxX * scale), rows = Int((area.maxY - 280) * scale)..<Int((area.maxY - 52) * scale)
        func box(_ rows: Range<Int>, where matches: (Int, Int, Int) -> Bool) -> (CGRect, Int)? {
            var box = CGRect.null, count = 0
            for y in rows { for x in columns {
                let pixel = data + y * bitmap.bytesPerRow + x * bitmap.samplesPerPixel
                guard matches(Int(pixel[0]), Int(pixel[1]), Int(pixel[2])) else { continue }
                box = box.union(CGRect(x: CGFloat(x) / scale, y: CGFloat(y) / scale, width: 1 / scale, height: 1 / scale))
                count += 1
            } }
            return count > 0 ? (box, count) : nil
        }
        func isText(_ red: Int, _ green: Int, _ blue: Int) -> Bool { min(red, green, blue) > 150 && max(red, green, blue) - min(red, green, blue) < 30 }
        let outline = try XCTUnwrap(box(rows) { red, _, blue in blue - red > 60 }, "No control is drawn.").0
        // The row of controls takes the panel's last 38 points.
        let boundary = Int((outline.maxY - 38) * scale), last = Int(outline.maxY * scale)
        let caption = boundary > rows.lowerBound ? box(rows.lowerBound..<boundary, where: isText) : nil
        return Dock(outline: outline, caption: caption?.0, captionInk: caption?.1 ?? 0, title: box(max(boundary, rows.lowerBound)..<last, where: isText)?.0)
    }
}
