import AppKit
import simd
import XCTest
@testable import LAD

/// A section handle under the resting pointer stays highlighted while the
/// view zooms, as long as a click there would take the handle.
final class ViewportSectionHoverTests: XCTestCase {
    @MainActor
    func testAHandleUnderThePointerStaysHighlightedThroughAZoom() async throws {
        let host = try Host()
        defer { host.close() }
        for gesture in Gesture.allCases {
            for handle in [nil] + CADSectionHandle.allCases.map(Optional.some) {
                try await host.showSection()
                let manipulator = try XCTUnwrap(host.manipulator)
                let point = try handle.map(host.tip) ?? host.hub()
                host.window.pointer = NSPoint(x: point.x, y: point.y)
                manipulator.mouseMoved(with: try host.moved())
                XCTAssertEqual(manipulator.hoveredHandle, handle)
                XCTAssertEqual(manipulator.isHubHovered, handle == nil)
                // The zoom keeps what lies under the pointer near its place.
                for amount in [0.03, 0.03, -0.03, -0.03] {
                    let distance = host.view.cameraRig.distance
                    try host.send(gesture, amount: amount)
                    XCTAssertEqual(NSApplication.shared.currentEvent?.type, gesture.type)
                    XCTAssertNotEqual(host.view.cameraRig.distance, distance, "\(gesture) must zoom.")
                    let message = "\(gesture) over \(handle.map { "\($0)" } ?? "the hub")"
                    XCTAssertEqual(manipulator.hoveredHandle, handle, message)
                    XCTAssertEqual(manipulator.isHubHovered, handle == nil, message)
                }
            }
        }
    }

    /// Whatever a zoom brings under the resting pointer or takes away from
    /// it, the highlight is the one a move of the mouse there gives.
    @MainActor
    func testAZoomHighlightsWhatItBringsUnderThePointer() async throws {
        let host = try Host()
        defer { host.close() }
        for gesture in Gesture.allCases {
            try await host.showSection()
            let manipulator = try XCTUnwrap(host.manipulator)
            let hub = try host.hub()
            // Beside the design, where the zoom moves the hub.
            host.window.pointer = NSPoint(x: hub.x + 60, y: hub.y + 90)
            manipulator.mouseMoved(with: try host.moved())
            var seen = [[Bool]]()
            for amount in Array(repeating: -0.1, count: 25) + Array(repeating: 0.1, count: 25) {
                try host.send(gesture, amount: amount)
                let zoomed = (manipulator.hoveredHandle, manipulator.isHubHovered)
                manipulator.mouseMoved(with: try host.moved())
                XCTAssertEqual(zoomed.0, manipulator.hoveredHandle, "\(gesture)")
                XCTAssertEqual(zoomed.1, manipulator.isHubHovered, "\(gesture)")
                let state = [zoomed.0 != nil, zoomed.1]
                if state != seen.last { seen.append(state) }
            }
            XCTAssertGreaterThan(seen.count, 2, "\(gesture) must pass a handle: \(seen)")
        }
    }

    @MainActor
    func testAControlOverTheHandleKeepsItFromBeingHighlightedThroughAZoom() async throws {
        let host = try Host()
        defer { host.close() }
        try await host.showSection()
        let manipulator = try XCTUnwrap(host.manipulator)
        let hub = try host.hub()
        host.window.pointer = NSPoint(x: hub.x, y: hub.y)
        let cover = NSButton(frame: NSRect(x: hub.x - 20, y: hub.y - 12, width: 40, height: 24))
        host.window.contentView?.addSubview(cover)
        for gesture in Gesture.allCases {
            manipulator.mouseMoved(with: try host.moved())
            XCTAssertFalse(manipulator.isHubHovered)
            // The event itself goes to the view the pointer is over.
            try host.send(gesture, amount: 0.1, to: host.view)
            XCTAssertFalse(manipulator.isHubHovered, "\(gesture)")
        }
        cover.removeFromSuperview()
        try host.send(.wheel, amount: 0.1)
        XCTAssertTrue(manipulator.isHubHovered)
    }

    // MARK: Support

    private enum Gesture: CaseIterable {
        case wheel, trackpad, pinch

        var type: NSEvent.EventType { self == .pinch ? .magnify : .scrollWheel }
    }

    /// A viewport with its section handles in a window that stays off screen.
    @MainActor
    private final class Host {
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let window: PointerWindow

        init() throws {
            _ = try XCTUnwrap(MTLCreateSystemDefaultDevice())
            _ = NSApplication.shared
            view.preparesRendererResources = false
            window = PointerWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let content = NSView(frame: view.frame)
            window.contentView = content
            content.addSubview(view)
        }

        func close() {
            window.contentView = nil
            window.close()
        }

        var manipulator: CADSectionManipulator? { view.subviews.lazy.compactMap { $0 as? CADSectionManipulator }.first }

        func showSection() async throws {
            let mesh = BoxPreview.make([[-50, -40, 0, 50, 40, 6]], path: "/tmp/section-hover.step")
            for section in [false, true] {
                view.update(mesh: mesh, mode: .edges, grid: false, command: section ? nil : ViewportCommand(.isometric), selectedSolids: [],
                            hiddenSolids: [], sectionEnabled: section)
                let ready = try await view.waitForCaptureResources(until: .now + .seconds(10))
                XCTAssertTrue(ready)
            }
        }

        func hub() throws -> SIMD2<Double> {
            try view.cameraRig.projection(width: 640, height: 480).project(XCTUnwrap(view.sectionPlane).origin).screen
        }

        func tip(_ handle: CADSectionHandle) throws -> SIMD2<Double> {
            let index = try XCTUnwrap(CADSectionHandle.allCases.firstIndex(of: handle))
            let element = try XCTUnwrap(manipulator?.accessibilityChildren()?[index] as? NSAccessibilityElement)
            let frame = window.convertFromScreen(element.accessibilityFrame())
            return SIMD2(frame.midX, frame.midY)
        }

        func moved() throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: window.pointer, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
        }

        /// Zooms in by a positive amount, with the event as the application's
        /// current one, and sends it to the view AppKit finds under the
        /// pointer unless given another. A CGEvent has no window, and where
        /// AppKit puts its location in the window is not the same on every
        /// Mac, so the event is placed at the pointer by where AppKit puts two others.
        func send(_ gesture: Gesture, amount: Double, to target: NSView? = nil) throws {
            let made: CGEvent?
            switch gesture {
            case .wheel, .trackpad:
                made = CGEvent(scrollWheelEvent2Source: nil, units: gesture == .wheel ? .line : .pixel, wheelCount: 1,
                               wheel1: Int32((amount / (gesture == .wheel ? 0.055 : 0.008)).rounded()), wheel2: 0, wheel3: 0)
            case .pinch:
                made = CGEvent(source: nil)
                made?.type = try XCTUnwrap(CGEventType(rawValue: 29))
                made?.setIntegerValueField(try XCTUnwrap(CGEventField(rawValue: 110)), value: 8)
                made?.setDoubleValueField(try XCTUnwrap(CGEventField(rawValue: 113)), value: amount)
            }
            let event = try XCTUnwrap(made)
            event.location = .zero
            let origin = try XCTUnwrap(NSEvent(cgEvent: event)).locationInWindow
            event.location = CGPoint(x: 1, y: 1)
            let unit = try XCTUnwrap(NSEvent(cgEvent: event)).locationInWindow
            event.location = CGPoint(x: (window.pointer.x - origin.x) / (unit.x - origin.x),
                                     y: (window.pointer.y - origin.y) / (unit.y - origin.y))
            NSApplication.shared.postEvent(try XCTUnwrap(NSEvent(cgEvent: event)), atStart: true)
            let current = try XCTUnwrap(NSApplication.shared.nextEvent(matching: [.scrollWheel, .magnify], until: Date(), inMode: .default, dequeue: true))
            let mapping = "\(gesture) at \(current.locationInWindow), not the pointer \(window.pointer); \(origin) and \(unit) for (0, 0) and (1, 1)"
            XCTAssertEqual(current.locationInWindow.x, window.pointer.x, accuracy: 0.01, mapping)
            XCTAssertEqual(current.locationInWindow.y, window.pointer.y, accuracy: 0.01, mapping)
            let content = try XCTUnwrap(window.contentView)
            let receiver = try XCTUnwrap(target ?? content.hitTest(window.pointer))
            if target == nil { XCTAssertTrue(receiver === view, "A zoom passes through the handles.") }
            if gesture == .pinch { receiver.magnify(with: current) } else { receiver.scrollWheel(with: current) }
        }
    }
}

/// Is key, with the pointer where a test puts it.
private final class PointerWindow: NSWindow {
    var pointer = NSPoint.zero
    override var isKeyWindow: Bool { true }
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
}
