import AppKit
import SceneKit
import simd
import SwiftUI
import XCTest
@testable import LAD

final class ViewportSectionOverlapTests: XCTestCase {
    @MainActor
    func testSectionsThroughManyRoundContoursHatchTheirOverlaps() async throws {
        let enclosure = SectionTestParts.enclosure(120), plate = SectionTestParts.plate(holes: 150)
        for (name, parts, overlaps, clear) in [("enclosure", enclosure.parts, enclosure.overlaps, enclosure.clear),
                                               ("plate", plate.parts, plate.overlaps, plate.clear)] {
            let preview = parts.preview(name)
            for (direction, mode) in [(ViewportCommand.Action.right, ViewportDisplayMode.edges), (.left, .edges), (.right, .shaded),
                                      (.right, .translucent), (.right, .wireframe)] {
                let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 1_000, height: 900))
                view.preparesRendererResources = false
                view.update(mesh: preview, mode: mode, grid: false, command: ViewportCommand(direction), selectedSolids: [],
                            hiddenSolids: [], projection: .isometric, sectionEnabled: true)
                let image = try await capture(view)
                for point in overlaps {
                    XCTAssertGreaterThan(try redness(view, image, at: point), 0.3, "\(name) \(direction) \(mode): overlap at \(point)")
                }
                for point in clear {
                    XCTAssertLessThan(try redness(view, image, at: point), 0.05, "\(name) \(direction) \(mode): clear part at \(point)")
                    guard mode == .edges || mode == .shaded else { continue }
                    XCTAssertEqual(try brightest(view, image, at: point), 0.6, accuracy: 0.06, "\(name) \(direction) \(mode): cut at \(point)")
                }
            }
        }
    }

    /// The overlap and the cuts it lies on are triangles of one plane.
    @MainActor
    func testOverlapsCoverTheCutsTheyLieOnAtEveryAngle() async throws {
        var parts = SectionTestParts()
        parts.add(SectionTestParts.circle(.zero, 20, corners: 90))
        parts.add(SectionTestParts.circle(SIMD2(3, 1), 20, corners: 70, turned: 0.1))
        let preview = parts.preview("deep-overlap")
        let plane = try XCTUnwrap(CADSectionPlane(point: SIMD3(1.3, 0, 0), normal: SIMD3(1, 0, 0), cameraRight: SIMD3(0, 1, 0)))
        for projection in ViewportProjectionMode.allCases {
            for (yaw, elevation) in [(0.0, 0.0), (37, 21), (71, -13), (84, 4), (87, 1)] {
                let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
                view.preparesRendererResources = false
                view.update(mesh: preview, mode: .shaded, grid: false, command: nil, selectedSolids: [], hiddenSolids: [], projection: projection)
                try view.configureAgentView(named: "isometric", camera: CADAgentCamera(yawDegrees: yaw, elevationDegrees: elevation, zoom: 1.2))
                view.configureAgentSection(plane)
                let image = try await capture(view)
                var sampled = 0
                for ring in stride(from: 0.0, through: 17, by: 0.5) {
                    for step in 0..<90 {
                        let angle = Double(step) * 4 * .pi / 180
                        let place = view.projectPoint(SCNVector3(1.3, 1.5 + ring * cos(angle), 0.5 + ring * sin(angle)))
                        let color = try XCTUnwrap(image.colorAt(x: Int(place.x), y: image.pixelsHigh - 1 - Int(place.y))?.usingColorSpace(.sRGB))
                        XCTAssertGreaterThan(color.redComponent - max(color.greenComponent, color.blueComponent), 0.2,
                                             "\(projection), yaw \(yaw): \(place)")
                        sampled += 1
                    }
                }
                XCTAssertGreaterThan(sampled, 2_000)
            }
        }
    }

    /// Zoomed in until the display's straight sides stray from the round ones by many pixels.
    @MainActor
    func testRoundPartsAreRedWhereTheyOverlapAndNotWhereTheyTouch() async throws {
        let bore = 5.0
        for fit in [-0.004, 0, 0.02] {
            var parts = RoundTestParts()
            parts.add(RoundTestParts.sleeve(bore: bore, 8, -5...5), corners: 48)
            parts.add(RoundTestParts.shaft(bore + fit / 2, -7...7), corners: 48, turned: 0.05)
            let preview = parts.preview("round-\(fit)")
            for (across, name) in [(true, "right"), (false, "top")] {
                for step in 0..<6 {
                    let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 480, height: 400))
                    view.preparesRendererResources = false
                    view.update(mesh: preview, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [], projection: .isometric)
                    // Across, places around the axis. Along it, cuts ever farther from it.
                    let angle = Double(step) * (across ? 1.07 : 0.2), out = SIMD3(0, cos(angle), across ? sin(angle) : 0)
                    let center = SIMD3(across ? 1 : 0.7 * Double(step), 0, across ? 0 : bore * sin(angle))
                    let contact = center + (across ? bore : bore * cos(angle)) * simd_normalize(out)
                    let normal = across ? SIMD3(1.0, 0, 0) : SIMD3(0, 0, 1)
                    try view.configureAgentView(named: name, camera: CADAgentCamera(target: [contact.x, contact.y, contact.z], zoom: 40))
                    view.configureAgentSection(try XCTUnwrap(CADSectionPlane(point: center, normal: normal, cameraRight: SIMD3(0, 1, 0))))
                    let image = try await capture(view)
                    func isRed(_ x: Int, _ y: Int) throws -> Bool {
                        let color = try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                        return color.redComponent - max(color.greenComponent, color.blueComponent) > 0.15
                    }
                    let message = "\(fit) \(name) \(step)"
                    guard fit > 0 else {
                        for y in 0..<image.pixelsHigh { for x in 0..<image.pixelsWide where try isRed(x, y) { return XCTFail("\(message): red at \(x), \(y)") } }
                        continue
                    }
                    // Along the line through the contact, red is as wide as the overlap.
                    let way = simd_normalize(out), samples = 400, reach = 0.05
                    let red = try (0..<samples).filter { sample in
                        let place = contact + reach * (2 * (Double(sample) + 0.5) / Double(samples) - 1) * way
                        let shown = view.projectPoint(SCNVector3(place.x, place.y, place.z))
                        return try isRed(Int(shown.x), image.pixelsHigh - 1 - Int(shown.y))
                    }.count
                    let from = view.projectPoint(SCNVector3(contact.x, contact.y, contact.z)), to = view.projectPoint(SCNVector3(contact + way))
                    let pixel = 1 / hypot(to.x - from.x, to.y - from.y)
                    XCTAssertLessThan(pixel, 0.002, message)
                    let half = across ? fit / 2 : (pow(bore + fit / 2, 2) - pow(center.z, 2)).squareRoot() - bore * cos(angle)
                    XCTAssertEqual(Double(red) * 2 * reach / Double(samples), half, accuracy: 0.1 * half + 1.5 * pixel, message)
                }
            }
        }
    }

    @MainActor
    func testAViewSaysWhileItCannotMarkOverlaps() async throws {
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 480, height: 480))
        view.preparesRendererResources = false
        let preview = SectionTestParts.gratings().preview("gratings")
        var reports = [Bool]()
        view.onSectionOverlapsChanged = { [unowned view] in reports.append(view.marksSectionOverlaps) }
        func show(hidden: Set<Int> = [], section: Bool = true) async throws -> NSBitmapImageRep {
            view.update(mesh: preview, mode: .edges, grid: false, command: ViewportCommand(.right), selectedSolids: [], hiddenSolids: hidden,
                        projection: .isometric, sectionEnabled: section)
            return try await capture(view)
        }
        _ = try await show(section: false)
        XCTAssertTrue(view.marksSectionOverlaps)
        XCTAssertNil(view.agentCaptureMetadata["sectionOverlaps"])

        let image = try await show()
        XCTAssertFalse(view.marksSectionOverlaps)
        let report = try XCTUnwrap(view.agentCaptureMetadata["sectionOverlaps"] as? String)
        XCTAssertTrue(report.hasPrefix("Not marked"), report)
        // The cut of both gratings stays.
        XCTAssertGreaterThan(try brightest(view, image, at: SIMD2(601, 600), radius: 6), 0.5)

        _ = try await show(hidden: [1])
        XCTAssertTrue(view.marksSectionOverlaps, "One grating alone overlaps nothing.")
        XCTAssertNil(view.agentCaptureMetadata["sectionOverlaps"])
        _ = try await show()
        XCTAssertFalse(view.marksSectionOverlaps)
        _ = try await show(section: false)
        XCTAssertTrue(view.marksSectionOverlaps)
        XCTAssertEqual(reports, [true, false, true, false, true])
    }

    /// The notice as the window ships it, below the viewport's toggles.
    @MainActor
    func testTheWindowSaysThatOverlapsAreNotMarked() async throws {
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required to show the design.") }
        TestScreen.hold()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-section-notice-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (appearance, width) in [(NSAppearance.Name.darkAqua, 1_280.0), (.aqua, 980)] {
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), defaults: TestPreferences().defaults)
            let host = NSHostingView(rootView: WorkspaceView(state: state))
            host.sizingOptions = []
            host.appearance = NSAppearance(named: appearance)
            let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: width, height: 760), styleMask: [.titled, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }

            state.mesh = SectionTestParts.gratings().preview("gratings")
            try await waitUntil("the viewport shows the design") { state.viewportView?.hasRenderableGeometry == true }
            let view = try XCTUnwrap(state.viewportView)
            let origin = host.convert(NSPoint(x: view.bounds.minX, y: view.isFlipped ? view.bounds.minY : view.bounds.maxY), from: view)
            // Toggles are 38 points square, 8 apart, 22 from the viewport's corner.
            let top = host.isFlipped ? origin.y : host.bounds.height - origin.y
            func clickSectionToggle() throws {
                let place = NSPoint(x: origin.x + 41, y: host.isFlipped ? top + 41 : host.bounds.height - top - 41)
                func event(_ type: NSEvent.EventType) throws -> NSEvent {
                    try XCTUnwrap(NSEvent.mouseEvent(with: type, location: host.convert(place, to: nil), modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                        clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
                }
                let down = try event(.leftMouseDown), up = try event(.leftMouseUp)
                // These events stay inside this test application's native event loop.
                NSApplication.shared.postEvent(up, atStart: true)
                NSApplication.shared.sendEvent(down)
                if let release = NSApplication.shared.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) {
                    NSApplication.shared.sendEvent(release)
                }
            }
            /// The notice's text pixels and those of its panel, in the row below the toggles.
            func notice(scale: CGFloat) throws -> (text: Int, panel: Int) {
                let image = try self.image(of: host, scale: scale)
                func red(_ x: CGFloat, _ y: CGFloat) throws -> CGFloat {
                    try XCTUnwrap(image.colorAt(x: Int((origin.x + x) * scale), y: Int((top + y) * scale))).redComponent
                }
                // A toggle's own panel, and the viewport between two toggles.
                let panelRed = try red(27, 41), emptyRed = try red(64, 41)
                XCTAssertGreaterThan(panelRed, emptyRed + 0.02)
                var text = 0, panel = 0
                for y in Int((top + 114) * scale)..<Int((top + 142) * scale) {
                    for x in Int((origin.x + 22) * scale)..<Int((origin.x + 220) * scale) {
                        let color = try XCTUnwrap(image.colorAt(x: x, y: y)).redComponent
                        if color > 0.4 { text += 1 } else if abs(color - panelRed) < (panelRed - emptyRed) / 4 { panel += 1 }
                    }
                }
                return (text, panel)
            }
            for scale in [1.0, 2.0] { XCTAssertEqual(try notice(scale: scale).text, 0) }
            try clickSectionToggle()
            try await waitUntil("the section shows") { view.agentCaptureMetadata["sectionPlane"] != nil && !view.isPreparingCaptureResources }
            try await waitUntil("the notice shows") { try notice(scale: 1).text > 0 }
            for scale in [1.0, 2.0] {
                let shown = try notice(scale: scale)
                XCTAssertGreaterThan(shown.text, Int(150 * scale * scale))
                XCTAssertGreaterThan(shown.panel, Int(2_500 * scale * scale))
            }
            state.hiddenSolids = [1]
            try await waitUntil("the notice leaves with the crossing part") { try notice(scale: 1).text == 0 }
            state.hiddenSolids = []
            try await waitUntil("the notice returns with it") { try notice(scale: 1).text > 0 }
            try clickSectionToggle()
            try await waitUntil("the notice leaves with the section") { try notice(scale: 1).text == 0 }
        }
    }

    @MainActor
    private func capture(_ view: CADSceneView) async throws -> NSBitmapImageRep {
        let png = try await CADAgentRenderer.capturePNG(view: view)
        return try XCTUnwrap(NSBitmapImageRep(data: png))
    }

    /// How red the reddest pixel is around a point of the cut, which covers more than one hatch line.
    @MainActor
    private func redness(_ view: CADSceneView, _ image: NSBitmapImageRep, at point: SIMD2<Double>) throws -> CGFloat {
        try pixels(view, image, around: point, radius: 3).map { $0.redComponent - max($0.greenComponent, $0.blueComponent) }.max() ?? 0
    }

    @MainActor
    private func brightest(_ view: CADSceneView, _ image: NSBitmapImageRep, at point: SIMD2<Double>, radius: Int = 5) throws -> CGFloat {
        try pixels(view, image, around: point, radius: radius).map(\.redComponent).max() ?? 0
    }

    @MainActor
    private func pixels(_ view: CADSceneView, _ image: NSBitmapImageRep, around point: SIMD2<Double>, radius: Int) throws -> [NSColor] {
        let place = view.projectPoint(SCNVector3(0, point.x, point.y))
        let x = Int(place.x.rounded()), y = image.pixelsHigh - Int(place.y.rounded())
        return try (y - radius...y + radius).flatMap { row in
            try (x - radius...x + radius).map { try XCTUnwrap(image.colorAt(x: $0, y: row)?.usingColorSpace(.sRGB)) }
        }
    }

    /// The window's contents drawn whole at a scale, with rows from their top.
    @MainActor
    private func image(of host: NSView, scale: CGFloat) throws -> NSBitmapImageRep {
        host.layoutSubtreeIfNeeded()
        let space = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)).colorSpace
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width * scale),
            pixelsHigh: Int(host.bounds.height * scale), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?.retagging(with: space))
        bitmap.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    @MainActor
    private func waitUntil(_ description: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while try !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting until \(description)", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
