import AppKit
import XCTest
@testable import LAD

final class LADHelpWindowTests: XCTestCase {
    @MainActor
    func testHelpWindowIsLazyAndRepeatedOpeningReusesOneNonmodalWindow() throws {
        TestScreen.hold()
        try requireWindowServer()
        let controller = LADHelpWindowController()
        XCTAssertNil(controller.window, "Help must create a window only when requested.")
        defer { controller.close() }

        controller.showWindow(nil)
        let window = try XCTUnwrap(controller.window)
        XCTAssertTrue(controller.isWindowLoaded)
        XCTAssertTrue(window.isVisible)
        XCTAssertNotNil(window.contentView)
        XCTAssertNil(window.parent, "App help must not be attached to a design window.")
        XCTAssertNil(NSApplication.shared.modalWindow)
        XCTAssertEqual(window.level, .normal)
        XCTAssertFalse(window.isRestorable, "Opening Help must not restore it automatically on the next launch.")
        XCTAssertEqual(window.tabbingMode, .disallowed)
        XCTAssertTrue(window.styleMask.contains([.titled, .closable, .resizable, .miniaturizable]))

        for _ in 0..<3 {
            controller.showWindow(nil)
            XCTAssertTrue(controller.window === window, "Repeated Help commands must focus the existing window.")
            XCTAssertTrue(window.isVisible)
        }
    }

    @MainActor
    func testClosingAndReopeningHelpPreservesTheProjectWindow() throws {
        TestScreen.hold()
        try requireWindowServer()
        let owner = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 720, height: 520),
                             styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        owner.isReleasedWhenClosed = false
        owner.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 520))
        owner.makeKeyAndOrderFront(nil)
        let ownerFrame = owner.frame
        let controller = LADHelpWindowController()
        defer { controller.close(); owner.close() }

        controller.showWindow(nil)
        let help = try XCTUnwrap(controller.window)
        XCTAssertTrue((owner.childWindows ?? []).isEmpty)
        help.setFrameOrigin(NSPoint(x: help.frame.minX + 24, y: help.frame.minY + 18))
        XCTAssertEqual(owner.frame, ownerFrame, "Moving Help must not move the open design.")

        help.performClose(nil)
        XCTAssertFalse(help.isVisible)
        XCTAssertTrue(owner.isVisible, "Closing Help must leave the open design available.")
        XCTAssertEqual(owner.frame, ownerFrame)

        controller.showWindow(nil)
        XCTAssertTrue(controller.window === help, "A closed Help window must remain reusable.")
        XCTAssertTrue(help.isVisible)
        XCTAssertTrue(owner.isVisible)
        XCTAssertEqual(owner.frame, ownerFrame)
    }

    @MainActor
    func testHelpCommandRestoresItsMinimizedWindow() async throws {
        TestScreen.hold()
        try requireWindowServer()
        let controller = LADHelpWindowController()
        defer { controller.close() }
        controller.showWindow(nil)
        let window = try XCTUnwrap(controller.window)

        window.miniaturize(nil)
        try await waitUntil { window.isMiniaturized }
        controller.showWindow(nil)
        try await waitUntil { !window.isMiniaturized && window.isVisible }
        XCTAssertTrue(controller.window === window,
                      "Requesting Help while it is minimized must restore that window rather than create another one.")
        XCTAssertNil(NSApplication.shared.modalWindow)
    }

    /// Help is dark, also while the system's appearance is light.
    @MainActor
    func testHelpDrawsLightTextOnDarkInALightSystem() async throws {
        TestScreen.hold()
        try requireWindowServer()
        let appearance = NSApplication.shared.appearance
        NSApplication.shared.appearance = NSAppearance(named: .aqua)
        defer { NSApplication.shared.appearance = appearance }
        let controller = LADHelpWindowController()
        defer { controller.close() }
        controller.showWindow(nil)
        // The whole window, with its title bar.
        let view = try XCTUnwrap(controller.window?.contentView?.superview)
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))

        for scale: CGFloat in [1, 2] {
            let space = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds)).colorSpace
            let image = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int((view.bounds.width * scale).rounded(.up)),
                pixelsHigh: Int((view.bounds.height * scale).rounded(.up)), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?.retagging(with: space))
            image.size = view.bounds.size
            view.cacheDisplay(in: view.bounds, to: image)
            /// The brightest pixel of an area in points from the window's top left.
            func brightest(_ area: CGRect) throws -> CGFloat {
                var brightest: CGFloat = 0
                for y in Int(area.minY * scale)..<Int(area.maxY * scale) {
                    for x in Int(area.minX * scale)..<Int(area.maxX * scale) {
                        let color = try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                        XCTAssertEqual(color.alphaComponent, 1, accuracy: 0.01, "The window draws at \(x), \(y).")
                        brightest = max(brightest, min(color.redComponent, color.greenComponent, color.blueComponent))
                    }
                }
                return brightest
            }
            XCTAssertLessThan(try brightest(CGRect(x: 380, y: 8, width: 40, height: 16)), 0.3, "The title bar is dark at \(Int(scale))x.")
            XCTAssertLessThan(try brightest(CGRect(x: 4, y: 200, width: 12, height: 100)), 0.3, "The background is dark at \(Int(scale))x.")
            XCTAssertGreaterThan(try brightest(CGRect(x: 30, y: 50, width: 112, height: 22)), 0.7, "The heading is light at \(Int(scale))x.")
        }
    }

    @MainActor
    private func requireWindowServer() throws {
        _ = NSApplication.shared
        guard !NSScreen.screens.isEmpty else {
            throw XCTSkip("A window server is required to verify Help window lifecycle.")
        }
    }

    @MainActor
    private func waitUntil(file: StaticString = #filePath, line: UInt = #line,
                           _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(condition(), "Expected the native window transition to finish.", file: file, line: line)
    }
}
