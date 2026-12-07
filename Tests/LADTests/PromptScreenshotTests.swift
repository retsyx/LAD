import AppKit
import XCTest
@testable import LAD

/// The composer's camera attaches a dragged region of the design window.
final class PromptScreenshotTests: XCTestCase {
    func testDragRegionSpansBothCornersWithinTheWindow() {
        let bounds = NSRect(x: 0, y: 0, width: 400, height: 300)
        XCTAssertEqual(WindowRegionSelection.region(from: NSPoint(x: 300, y: 50), to: NSPoint(x: 100, y: 120), in: bounds),
                       NSRect(x: 100, y: 50, width: 200, height: 70))
        XCTAssertEqual(WindowRegionSelection.region(from: NSPoint(x: 350, y: 250), to: NSPoint(x: 520, y: -40), in: bounds),
                       NSRect(x: 350, y: 0, width: 50, height: 250))
    }

    @available(macOS 14.4, *)
    @MainActor
    func testDraggedRegionIsAttachedAsAScreenshotIncludingLADPanelsOverIt() async throws {
        let fixture = Fixture()
        defer { fixture.close() }
        // A LAD panel over the region appears in the screenshot as on screen.
        let panel = NSWindow(contentRect: NSRect(x: fixture.window.frame.minX + 260, y: fixture.window.frame.minY + 60,
                                                 width: 30, height: 30),
                             styleMask: [.borderless], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .systemGreen
        fixture.window.addChildWindow(panel, ordered: .above)
        defer { panel.close() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-screenshot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory))
        state.newProject()
        try await Task.sleep(for: .milliseconds(300))

        state.attachScreenshot(in: fixture.window)
        let overlay = try await waitFor { fixture.window.childWindows?.first { $0 !== panel } }
        XCTAssertEqual(overlay.frame, fixture.window.frame)
        XCTAssertFalse(overlay.canBecomeKey)
        overlay.sendEvent(mouse(.leftMouseDown, at: NSPoint(x: 100, y: 100), in: overlay))
        overlay.sendEvent(mouse(.leftMouseDragged, at: NSPoint(x: 180, y: 70), in: overlay))
        overlay.sendEvent(mouse(.leftMouseUp, at: NSPoint(x: 300, y: 50), in: overlay))
        XCTAssertEqual(fixture.window.childWindows?.map(ObjectIdentifier.init), [ObjectIdentifier(panel)])
        XCTAssertFalse(overlay.isVisible)

        let attachment = try await waitFor { state.isReadingPromptAttachments ? nil : state.pendingAttachments.first }
        XCTAssertEqual(state.pendingAttachments.count, 1)
        XCTAssertNil(state.error)
        XCTAssertTrue(attachment.isImage)
        XCTAssertEqual(attachment.name, "Screenshot.png")
        let image = try XCTUnwrap(attachment.imageData.flatMap(NSBitmapImageRep.init(data:)))
        let scale = fixture.window.backingScaleFactor
        XCTAssertEqual(image.pixelsWide, Int(200 * scale))
        XCTAssertEqual(image.pixelsHigh, Int(50 * scale))
        // Points from the region's top left: the blue quadrant, the red rest, the panel.
        func color(_ x: CGFloat, _ y: CGFloat) -> NSColor? {
            image.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB)
        }
        let blue = try XCTUnwrap(color(50, 25)), red = try XCTUnwrap(color(130, 25)), green = try XCTUnwrap(color(175, 25))
        XCTAssertGreaterThan(blue.blueComponent, 0.8); XCTAssertLessThan(blue.redComponent, 0.3)
        XCTAssertGreaterThan(red.redComponent, 0.8); XCTAssertLessThan(red.blueComponent, 0.4)
        XCTAssertGreaterThan(green.greenComponent, 0.6); XCTAssertLessThan(green.redComponent, 0.4)
        await state.prepareToQuit()
    }

    @MainActor
    func testEscapeAClickOrClosingTheWindowCancelsTheSelection() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        var results: [NSRect?] = []

        func key(_ characters: String, _ code: UInt16) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: fixture.window.windowNumber, context: nil, characters: characters,
                                           charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        }
        let escaped = WindowRegionSelection.begin(in: fixture.window) { results.append($0) }
        NSApp.sendEvent(try key("a", 0))
        XCTAssertTrue(escaped.overlayWindow.isVisible)
        NSApp.sendEvent(try key("\u{1b}", 53))
        XCTAssertFalse(escaped.overlayWindow.isVisible)
        XCTAssertEqual(fixture.content.keyCodes, [0], "Escape ends the selection and goes no further.")

        let clicked = WindowRegionSelection.begin(in: fixture.window) { results.append($0) }
        clicked.overlayWindow.sendEvent(mouse(.leftMouseDown, at: NSPoint(x: 120, y: 80), in: clicked.overlayWindow))
        clicked.overlayWindow.sendEvent(mouse(.leftMouseUp, at: NSPoint(x: 122, y: 81), in: clicked.overlayWindow))

        WindowRegionSelection.begin(in: fixture.window) { results.append($0) }
        fixture.window.close()

        XCTAssertEqual(results, [nil, nil, nil])
        XCTAssertTrue(fixture.window.childWindows?.isEmpty ?? true)
    }

    @MainActor
    private func mouse(_ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                           pressure: type == .leftMouseUp ? 0 : 1)!
    }

    @MainActor
    private func waitFor<T>(_ value: () -> T?) async throws -> T {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if let value = value() { return value }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try XCTUnwrap(value())
    }

    private final class KeyRecordingView: NSView {
        var keyCodes: [UInt16] = []
        override var acceptsFirstResponder: Bool { true }
        override func keyDown(with event: NSEvent) { keyCodes.append(event.keyCode) }
    }

    /// A key window whose content is red, with a blue bottom-left quadrant.
    @MainActor
    private final class Fixture {
        let window: NSWindow
        let content = KeyRecordingView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))

        init() {
            _ = NSApplication.shared
            window = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 400, height: 300), styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            content.wantsLayer = true
            content.layer?.backgroundColor = NSColor.systemRed.cgColor
            let quadrant = CALayer()
            quadrant.backgroundColor = NSColor.systemBlue.cgColor
            quadrant.frame = CGRect(x: 0, y: 0, width: 200, height: 150)
            content.layer?.addSublayer(quadrant)
            window.contentView = content
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(content)
        }

        func close() {
            window.orderOut(nil)
            window.close()
        }
    }
}
