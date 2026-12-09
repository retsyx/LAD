import AppKit
import ScreenCaptureKit
import UniformTypeIdentifiers

/// A screenshot of a region of a design window, attached to the prompt as an
/// image. ScreenCaptureKit captures LAD's own windows without Screen Recording
/// permission, as composited on screen, so the Metal viewport and LAD panels
/// over the region appear as the person sees them; other apps never do.
@available(macOS 14.4, *)
@MainActor
enum PromptScreenshot {
    /// Lets the person drag out a region of the window, then captures it.
    /// Returns nil when the selection is canceled.
    static func capture(in window: NSWindow) async throws -> PromptImagePayload? {
        guard let region = await WindowRegionSelection.select(in: window) else { return nil }
        return PromptImagePayload(data: try await png(of: region), name: "Screenshot")
    }

    /// Captures LAD's windows within a region in screen coordinates, on the
    /// display holding most of it, at that display's pixel density.
    static func png(of region: NSRect) async throws -> Data {
        let content = try await SCShareableContent.currentProcess
        let processID = ProcessInfo.processInfo.processIdentifier
        guard let application = content.applications.first(where: { $0.processID == processID }),
              let primary = NSScreen.screens.first else { throw unavailable }
        // ScreenCaptureKit places the origin at the primary display's top left.
        let flipped = CGRect(x: region.minX, y: primary.frame.maxY - region.maxY, width: region.width, height: region.height)
        guard let display = content.displays.max(by: { area(flipped.intersection($0.frame)) < area(flipped.intersection($1.frame)) })
        else { throw unavailable }
        let visible = flipped.intersection(display.frame)
        guard area(visible) > 0 else { throw unavailable }
        let filter = SCContentFilter(display: display, including: [application], exceptingWindows: [])
        let scale = CGFloat(filter.pointPixelScale)
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = visible.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        configuration.width = max(1, Int((visible.width * scale).rounded()))
        configuration.height = max(1, Int((visible.height * scale).rounded()))
        configuration.showsCursor = false
        configuration.colorSpaceName = CGColorSpace.sRGB
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        // Encoding a display-sized capture takes long enough to stall the interface.
        return try await Task.detached(priority: .userInitiated) { try pngData(of: image) }.value
    }

    nonisolated static func pngData(of image: CGImage) throws -> Data {
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded, UTType.png.identifier as CFString, 1, nil) else {
            throw unavailable
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw unavailable }
        guard encoded.length <= SourceImport.maximumImageFileBytes else {
            throw LADError.message("The screenshot exceeds the \(SourceImport.maximumImageFileBytes / 1_048_576) MiB image limit. "
                + "Drag a smaller region.")
        }
        return encoded as Data
    }

    private nonisolated static var unavailable: LADError { .message("LAD could not take the screenshot.") }

    private static func area(_ rect: CGRect) -> CGFloat { rect.isNull ? 0 : rect.width * rect.height }
}

/// A drag over a borderless child window chooses the region. The drag reaches
/// none of the window's controls, and the window stays key, keeping its active
/// appearance for the capture. Escape, closing the window or leaving it cancels.
@MainActor
final class WindowRegionSelection {
    /// Regions smaller than this in either direction are treated as a click.
    static let minimumSide: CGFloat = 4
    private static var current: WindowRegionSelection?

    private weak var window: NSWindow?
    private let overlay: WindowRegionOverlayWindow
    private var completion: ((NSRect?) -> Void)?
    private var keyMonitor: Any?
    private var observers: [NSObjectProtocol] = []

    /// The selected region in screen coordinates, aligned to the window's pixels.
    static func select(in window: NSWindow) async -> NSRect? {
        var selection: WindowRegionSelection?
        let region = await withCheckedContinuation { continuation in
            selection = begin(in: window) { continuation.resume(returning: $0) }
        }
        // The overlay outlives the mouse-up that ended the selection, which
        // it is still dispatching when the selection finishes.
        withExtendedLifetime(selection) {}
        return region
    }

    @discardableResult
    static func begin(in window: NSWindow, completion: @escaping (NSRect?) -> Void) -> WindowRegionSelection {
        current?.finish(nil)
        let selection = WindowRegionSelection(window: window, completion: completion)
        current = selection
        return selection
    }

    /// The rectangle spanned by a drag, kept within the overlay's bounds.
    nonisolated static func region(from start: NSPoint, to end: NSPoint, in bounds: NSRect) -> NSRect {
        func clamped(_ point: NSPoint) -> NSPoint {
            NSPoint(x: min(max(point.x, bounds.minX), bounds.maxX), y: min(max(point.y, bounds.minY), bounds.maxY))
        }
        let a = clamped(start), b = clamped(end)
        return NSRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    private init(window: NSWindow, completion: @escaping (NSRect?) -> Void) {
        self.window = window
        self.completion = completion
        overlay = WindowRegionOverlayWindow(contentRect: window.frame, styleMask: [.borderless],
                                            backing: .buffered, defer: false)
        overlay.isReleasedWhenClosed = false
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        overlay.hasShadow = false
        overlay.isRestorable = false
        overlay.isExcludedFromWindowsMenu = true
        overlay.animationBehavior = .none
        // Without this, the window server passes clicks through clear pixels.
        overlay.ignoresMouseEvents = false
        let view = WindowRegionOverlayView(frame: NSRect(origin: .zero, size: window.frame.size))
        view.onFinish = { [weak self] region in self?.finish(region) }
        overlay.contentView = view
        window.addChildWindow(overlay, ordered: .above)
        window.disableCursorRects()
        NSCursor.crosshair.set()

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return event }
            MainActor.assumeIsolated { self?.finish(nil) }
            return nil
        }
        let center = NotificationCenter.default
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification, NSWindow.didResizeNotification,
                     NSWindow.didChangeScreenNotification] {
            observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.finish(nil) }
            })
        }
    }

    var overlayWindow: NSWindow { overlay }

    /// Removes the overlay before reporting, so it is gone from any capture.
    func finish(_ region: NSRect?) {
        guard let completion else { return }
        self.completion = nil
        if Self.current === self { Self.current = nil }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        let screenRegion = region.flatMap { region -> NSRect? in
            guard region.width >= Self.minimumSide, region.height >= Self.minimumSide else { return nil }
            return overlay.convertToScreen(overlay.backingAlignedRect(region, options: .alignAllEdgesNearest))
        }
        window?.removeChildWindow(overlay)
        overlay.orderOut(nil)
        overlay.close()
        window?.enableCursorRects()
        window?.resetCursorRects()
        if NSApp.isActive { NSCursor.arrow.set() }
        completion(screenRegion)
    }
}

private final class WindowRegionOverlayWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Draws the dashed region from the initial click to the pointer.
private final class WindowRegionOverlayView: NSView {
    var onFinish: ((NSRect?) -> Void)?
    private var start: NSPoint?
    private let outline = CAShapeLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        outline.fillColor = nil
        outline.strokeColor = NSColor.white.cgColor
        outline.lineWidth = 1
        outline.lineDashPattern = [5, 4]
        outline.shadowColor = NSColor.black.cgColor
        outline.shadowOpacity = 0.9
        outline.shadowRadius = 1
        outline.shadowOffset = .zero
        layer?.addSublayer(outline)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.cursorUpdate, .mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { nil }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func cursorUpdate(with event: NSEvent) { NSCursor.crosshair.set() }
    override func mouseMoved(with event: NSEvent) { NSCursor.crosshair.set() }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        outline.contentsScale = window?.backingScaleFactor ?? 2
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        start = point
        show(WindowRegionSelection.region(from: point, to: point, in: bounds))
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        NSCursor.crosshair.set()
        show(WindowRegionSelection.region(from: start, to: convert(event.locationInWindow, from: nil), in: bounds))
    }

    override func mouseUp(with event: NSEvent) {
        guard let start else { return }
        self.start = nil
        onFinish?(WindowRegionSelection.region(from: start, to: convert(event.locationInWindow, from: nil), in: bounds))
    }

    private func show(_ region: NSRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        outline.path = CGPath(rect: region, transform: nil)
        CATransaction.commit()
    }
}
