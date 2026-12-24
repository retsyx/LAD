import AppKit
import simd
import XCTest
@testable import LAD

/// The section handles stay where a view of the design shows them, however far
/// the hub is dragged, the offset is typed or the design's parts move.
final class ViewportSectionReachTests: XCTestCase {
    /// A flat, a long and a compact design, one of them far from the origin.
    private static let designs: [[Double]] = [[-50, -40, 0, 50, 40, 6], [0, 0, 0, 200, 12, 9],
                                              [90_000, -70_000, 40_000, 90_030, -69_975, 40_020]]
    private static let views: [ViewportCommand.Action] = [.isometric, .front, .back, .left, .right, .top, .bottom]

    // MARK: The plane

    func testTheHubComesBackToTheNearestPointOfTheCutInReach() throws {
        for bounds in Self.designs {
            let (middle, radius) = sphere(bounds)
            for normal in [SIMD3(1.0, 0, 0), SIMD3(0, 0, -1), simd_normalize(SIMD3(0.3, -0.8, 0.52))] {
                for depth in [0, 0.4, -0.9] {
                    let foot = middle + depth * radius * normal
                    let plane = try XCTUnwrap(CADSectionPlane(point: foot, normal: normal, cameraRight: SIMD3(0.6, 0.48, 0.64)))
                    for angle in stride(from: 0.0, to: 6.2, by: 0.7) {
                        let direction = cos(angle) * plane.horizontal + sin(angle) * plane.vertical
                        let near = try XCTUnwrap(plane.movingHub(to: foot + 0.4 * radius * direction))
                        XCTAssertEqual(near.inReach(of: bounds), near, "A hub in reach stays exactly where it is.")

                        let far = try XCTUnwrap(plane.movingHub(to: foot + 70 * radius * direction))
                        let back = far.inReach(of: bounds)
                        XCTAssertTrue(back.sharesCut(with: far))
                        XCTAssertEqual(far.signedDistance(to: back.origin), 0, accuracy: 1e-8)
                        // The nearest point of the cut in reach lies straight back towards its middle.
                        let expected = foot + (1.05 * 1.05 - depth * depth).squareRoot() * radius * direction
                        XCTAssertEqual(simd_distance(back.origin, expected), 0, accuracy: 1e-7)
                        XCTAssertEqual(back.inReach(of: bounds), back)
                    }
                }
            }
        }
    }

    func testACutThatPassesTheDesignByComesBackToWhereItJustClearsIt() throws {
        for bounds in Self.designs {
            let (middle, radius) = sphere(bounds)
            for normal in [SIMD3(1.0, 0, 0), SIMD3(0, 0, -1), simd_normalize(SIMD3(0.3, -0.8, 0.52))] {
                let start = try XCTUnwrap(CADSectionPlane(point: middle + 0.2 * radius * normal, normal: normal, cameraRight: SIMD3(0.6, 0.48, 0.64)))
                for offset in [1e5, -1e5] {
                    let far = try XCTUnwrap(start.setting(offset, for: .offset))
                    let back = far.inReach(of: bounds)
                    XCTAssertEqual(back.value(for: .offset), offset < 0 ? -1.25 * radius : 0.85 * radius, accuracy: 1e-7)
                    XCTAssertEqual(back.normal, far.normal)
                    XCTAssertEqual(simd_distance(back.origin, middle), 1.05 * radius, accuracy: 1e-7)
                    for corner in corners(bounds) {
                        XCTAssertEqual(back.contains(corner), offset > 0, "It keeps or removes the whole design, as it did farther away.")
                        XCTAssertEqual(far.contains(corner), offset > 0)
                    }
                }
            }
        }
    }

    // MARK: The viewport

    /// Seen edge-on, a sideways drag of the hub runs far along the sightline.
    @MainActor
    func testAHubDraggedInAnEdgeOnViewStaysInEveryOtherView() async throws {
        for bounds in Self.designs {
            for projection in ViewportProjectionMode.allCases {
                for travel in [-300.0, -30, 30, 300] {
                    let host = try Host(bounds: bounds)
                    defer { host.close() }
                    try await host.show(.front, projection: projection)
                    try await host.show(section: true, projection: projection)
                    // Off the middle of the view, where the sightline crosses the cut.
                    try host.typeOffset(String(0.3 * (bounds[3] - bounds[0])))
                    let before = try XCTUnwrap(host.view.sectionPlane)
                    try host.dragHub(by: SIMD2(travel, 0))
                    let after = try XCTUnwrap(host.view.sectionPlane)
                    XCTAssertTrue(after.sharesCut(with: before))
                    for command in Self.views {
                        try await host.show(command, section: true, projection: projection)
                        try await host.show(.fit, section: true, projection: projection)
                        try host.assertHandlesInView("\(projection) \(command), \(bounds), dragged by \(travel)")
                    }
                }
            }
        }
    }

    @MainActor
    func testATypedOffsetEndsWhereTheCutJustClearsTheDesign() async throws {
        for bounds in Self.designs {
            let (_, radius) = sphere(bounds)
            for projection in ViewportProjectionMode.allCases {
                for text in ["100000", "-100000"] {
                    let host = try Host(bounds: bounds)
                    defer { host.close() }
                    try await host.show(.isometric, projection: projection)
                    try await host.show(section: true, projection: projection)
                    // Tilted, so that neither angle is a special one.
                    for (handle, angle) in [(CADSectionHandle.horizontal, "35"), (.vertical, "20")] { try host.type(angle, into: handle) }
                    try host.typeOffset(text)
                    let plane = try XCTUnwrap(host.view.sectionPlane)
                    XCTAssertEqual(abs(plane.value(for: .offset)), 1.05 * radius, accuracy: 1e-6)
                    XCTAssertEqual(try host.readout(.offset), plane.value(for: .offset), accuracy: 5e-4,
                                   "The field shows the offset in effect.")
                    let whole = corners(bounds).allSatisfy(plane.contains), none = !corners(bounds).contains(where: plane.contains)
                    XCTAssertTrue(text == "100000" ? whole : none)
                    // Section View opens the same cut again.
                    try await host.show(section: false, projection: projection)
                    try await host.show(section: true, projection: projection)
                    XCTAssertEqual(host.view.sectionPlane, plane)
                    for command in Self.views {
                        try await host.show(command, section: true, projection: projection)
                        try await host.show(.fit, section: true, projection: projection)
                        try host.assertHandlesInView("\(projection) \(command), \(bounds), \(text)")
                    }
                }
            }
        }
    }

    /// The field follows a drag that meets the limit, and the way back.
    @MainActor
    func testTheOffsetFieldShowsTheOffsetInEffectThroughoutADrag() async throws {
        for projection in ViewportProjectionMode.allCases {
            let host = try Host(bounds: Self.designs[0])
            defer { host.close() }
            let (_, radius) = sphere(Self.designs[0])
            try await host.show(.isometric, projection: projection)
            try await host.show(section: true, projection: projection)
            let start = try XCTUnwrap(host.view.sectionPlane), tip = try host.tip(.offset), hub = try host.hub()
            let direction = simd_normalize(tip - hub)
            try host.mouse(.leftMouseDown, at: tip)
            var offsets = [Double]()
            for travel in [20.0, 60, 150, 400, 900, 400, 60, 20, -400, 20, 0] {
                try host.mouse(.leftMouseDragged, at: tip + travel * direction)
                let offset = try XCTUnwrap(host.view.sectionPlane).value(for: .offset)
                XCTAssertEqual(try host.shownReadout(), offset, accuracy: 5e-4, "\(projection) after \(travel) points")
                offsets.append(offset)
            }
            XCTAssertEqual(offsets[4], 1.05 * radius, accuracy: 1e-6)
            XCTAssertEqual(offsets[8], -1.05 * radius, accuracy: 1e-6)
            XCTAssertEqual(offsets[1], offsets[6], accuracy: 1e-9, "The way back passes the same cuts.")
            XCTAssertEqual(offsets[0], offsets[9], accuracy: 1e-9)
            XCTAssertEqual(offsets[10], start.value(for: .offset), accuracy: 1e-9)
            try host.mouse(.leftMouseUp, at: tip)
        }
    }

    /// Parts that move together leave a cut outside the design, and give it
    /// back as it was when they move apart again.
    @MainActor
    func testTheHandlesFollowADesignThatShrinksAndTheCutReturnsAsItGrows() async throws {
        let apart = [1: [1.0, 0, 0, 400, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]]
        for projection in ViewportProjectionMode.allCases {
            let host = try Host(boxes: [[0, 0, 0, 30, 20, 10], [31, 0, 0, 60, 20, 10]])
            defer { host.close() }
            try await host.show(.isometric, projection: projection, transforms: apart)
            try await host.show(section: true, projection: projection, transforms: apart)
            try host.typeOffset("210")
            let cut = try XCTUnwrap(host.view.sectionPlane)
            XCTAssertEqual(cut.value(for: .offset), 210, accuracy: 1e-9)
            try host.beginEditing(.offset)

            try await host.show(section: true, projection: projection)
            let radius = sphere([0, 0, 0, 60, 20, 10]).radius
            let shown = try XCTUnwrap(host.view.sectionPlane)
            XCTAssertEqual(simd_distance(shown.origin, SIMD3(30, 10, 5)), 1.05 * radius, accuracy: 1e-6)
            XCTAssertEqual(try host.shownReadout(), shown.value(for: .offset), accuracy: 5e-4, "An open field shows the offset in effect.")
            try await host.show(.fit, section: true, projection: projection)
            try host.assertHandlesInView("\(projection) together")

            try await host.show(section: true, projection: projection, transforms: apart)
            XCTAssertEqual(host.view.sectionPlane, cut)
            try await host.show(.fit, section: true, projection: projection, transforms: apart)
            try host.assertHandlesInView("\(projection) apart")
            XCTAssertEqual(try host.readout(.offset), 210, accuracy: 5e-4)
        }
    }

    /// A demonstration's own cut, and an agent's, stay exactly as they are.
    @MainActor
    func testScriptedAndAgentSectionsKeepTheirPlane() async throws {
        let bounds = Self.designs[0]
        let far = try XCTUnwrap(CADSectionPlane(point: SIMD3(900, 10, 400), normal: SIMD3(1, 0, 0), cameraRight: SIMD3(0, 1, 0)))
        let host = try Host(bounds: bounds)
        defer { host.close() }
        try await host.show(.isometric)
        try await host.show(section: true)
        try host.typeOffset("12")
        let users = try XCTUnwrap(host.view.sectionPlane)
        let scripted = CADViewportDemonstrationView(scriptsSection: true, section: far)
        try await host.show(section: true, demonstration: scripted)
        XCTAssertEqual(host.view.sectionPlane, far)
        XCTAssertEqual(host.view.userSectionPlane, users)
        XCTAssertNil(host.manipulator, "A scripted section has no handles.")
        try await host.show(section: true)
        XCTAssertEqual(host.view.sectionPlane, users, "Stop gives back the user's cut.")

        // Keep This View makes it the user's, with handles in reach.
        try await host.show(section: true, demonstration: scripted)
        host.view.adoptDemonstrationView()
        try await host.show(section: true)
        XCTAssertEqual(host.view.sectionPlane, far.inReach(of: bounds))
        try await host.show(.fit, section: true)
        try host.assertHandlesInView("a kept demonstration view")

        let agent = CADSceneView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        agent.preparesRendererResources = false
        agent.update(mesh: host.mesh, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [])
        agent.configureAgentSection(far)
        XCTAssertEqual(agent.sectionPlane, far)
    }

    /// Coming back, a cut beyond the design draws what it drew out there.
    @MainActor
    func testAnOffsetBeyondTheDesignDrawsTheSamePictureInReach() async throws {
        for (text, offset) in [("5000", 5_000.0), ("-5000", -5_000)] {
            for projection in ViewportProjectionMode.allCases {
                let host = try Host(bounds: Self.designs[0])
                defer { host.close() }
                try await host.show(.isometric, projection: projection)
                try await host.show(section: true, projection: projection)
                let start = try XCTUnwrap(host.view.sectionPlane)
                try host.typeOffset(text)
                let ready = try await host.view.waitForCaptureResources(until: .now + .seconds(10))
                XCTAssertTrue(ready)
                let reached = try pixels(host.view)
                host.view.configureAgentSection(try XCTUnwrap(start.setting(offset, for: .offset)))
                let readyFar = try await host.view.waitForCaptureResources(until: .now + .seconds(10))
                XCTAssertTrue(readyFar)
                XCTAssertEqual(host.view.sectionPlane?.value(for: .offset), offset)
                XCTAssertEqual(try pixels(host.view), reached, "\(projection) \(text)")
            }
        }
    }

    // MARK: Support

    /// A viewport with its section handles in a window that stays off screen.
    @MainActor
    private final class Host {
        let mesh: PreviewMesh
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        private let window: NSWindow

        convenience init(bounds: [Double]) throws { try self.init(boxes: [bounds]) }

        init(boxes: [[Double]]) throws {
            _ = try XCTUnwrap(MTLCreateSystemDefaultDevice())
            _ = NSApplication.shared
            mesh = BoxPreview.make(boxes, path: "/tmp/section-reach-\(boxes).step")
            view.preparesRendererResources = false
            window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
        }

        func close() {
            window.contentView = nil
            window.close()
        }

        var manipulator: CADSectionManipulator? { view.subviews.lazy.compactMap { $0 as? CADSectionManipulator }.first }

        func show(_ command: ViewportCommand.Action? = nil, section: Bool = false, projection: ViewportProjectionMode = .perspective,
                  transforms: [Int: [Double]] = [:], demonstration: CADViewportDemonstrationView? = nil) async throws {
            view.update(mesh: mesh, mode: .edges, grid: false, command: command.map { ViewportCommand($0) }, selectedSolids: [],
                        hiddenSolids: [], projection: projection, demonstrationView: demonstration, solidTransforms: transforms,
                        sectionEnabled: section)
            let ready = try await view.waitForCaptureResources(until: .now + .seconds(10))
            XCTAssertTrue(ready)
        }

        func hub() throws -> SIMD2<Double> {
            try view.cameraRig.projection(width: 640, height: 480).project(XCTUnwrap(view.sectionPlane).origin).screen
        }

        func assertHandlesInView(_ message: String, line: UInt = #line) throws {
            let manipulator = try XCTUnwrap(manipulator), hub = try hub()
            XCTAssertFalse(manipulator.isHidden, message, line: line)
            // Room for the hub's own dot at the least.
            XCTAssertTrue(view.bounds.insetBy(dx: 6, dy: 6).contains(NSPoint(x: hub.x, y: hub.y)), "\(message): the hub is at \(hub)", line: line)
            XCTAssertTrue(manipulator.hitTest(NSPoint(x: hub.x, y: hub.y)) === manipulator, message, line: line)
        }

        func tip(_ handle: CADSectionHandle) throws -> SIMD2<Double> {
            let elements = try XCTUnwrap(manipulator?.accessibilityChildren()), index = try XCTUnwrap(CADSectionHandle.allCases.firstIndex(of: handle))
            let frame = window.convertFromScreen(try XCTUnwrap(elements[index] as? NSAccessibilityElement).accessibilityFrame())
            return SIMD2(frame.midX, frame.midY)
        }

        func mouse(_ type: NSEvent.EventType, at point: SIMD2<Double>) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: point.x, y: point.y), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            let manipulator = try XCTUnwrap(manipulator)
            switch type {
            case .leftMouseDown: manipulator.mouseDown(with: event)
            case .leftMouseDragged: manipulator.mouseDragged(with: event)
            default: manipulator.mouseUp(with: event)
            }
        }

        func dragHub(by travel: SIMD2<Double>) throws {
            let hub = try hub()
            try mouse(.leftMouseDown, at: hub)
            try mouse(.leftMouseDragged, at: hub + travel)
            try mouse(.leftMouseUp, at: hub + travel)
        }

        func beginEditing(_ handle: CADSectionHandle) throws {
            let elements = try XCTUnwrap(manipulator?.accessibilityChildren()), index = try XCTUnwrap(CADSectionHandle.allCases.firstIndex(of: handle))
            XCTAssertTrue(try XCTUnwrap(elements[index] as? NSAccessibilityElement).accessibilityPerformPress())
        }

        func shownReadout() throws -> Double {
            let text = try XCTUnwrap(window.firstResponder as? NSTextView).string
            let separator = Locale.current.decimalSeparator ?? "."
            return try XCTUnwrap(Double(text.replacingOccurrences(of: separator, with: ".").replacingOccurrences(of: "\u{2212}", with: "-")), text)
        }

        func readout(_ handle: CADSectionHandle) throws -> Double {
            try beginEditing(handle)
            defer { manipulator?.cancelInteraction() }
            return try shownReadout()
        }

        func type(_ text: String, into handle: CADSectionHandle) throws {
            try beginEditing(handle)
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            editor.insertText(text.replacingOccurrences(of: ".", with: Locale.current.decimalSeparator ?? "."), replacementRange: editor.selectedRange())
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        }

        func typeOffset(_ text: String) throws { try type(text, into: .offset) }
    }

    private func sphere(_ bounds: [Double]) -> (middle: SIMD3<Double>, radius: Double) {
        let low = SIMD3(bounds[0], bounds[1], bounds[2]), high = SIMD3(bounds[3], bounds[4], bounds[5])
        return ((low + high) / 2, simd_length(high - low) / 2)
    }

    private func corners(_ bounds: [Double]) -> [SIMD3<Double>] {
        (0..<8).map { corner in SIMD3(bounds[corner & 1 == 0 ? 0 : 3], bounds[corner & 2 == 0 ? 1 : 4], bounds[corner & 4 == 0 ? 2 : 5]) }
    }

    @MainActor
    private func pixels(_ view: CADSceneView) throws -> Data {
        try XCTUnwrap(CADViewportCapture(view: view, width: 640, height: 480).image().dataProvider?.data) as Data
    }
}
