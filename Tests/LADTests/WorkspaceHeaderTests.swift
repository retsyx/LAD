import AppKit
import SwiftUI
import XCTest
@testable import LAD

/// The design header replaces the hidden system title bar.
final class WorkspaceHeaderTests: XCTestCase {
    @MainActor
    func testWindowButtonsStayCenteredInHeaderAcrossResizeAndTitleChanges() async throws {
        TestScreen.hold()
        let fixture = try Fixture(name: "Header controls check")
        defer { fixture.close() }
        try await fixture.assertWindowButtonsCentered()
        fixture.window.setContentSize(NSSize(width: 1400, height: 860))
        try await fixture.assertWindowButtonsCentered()
        fixture.window.title = "Renamed header controls check"
        fixture.window.isDocumentEdited = true
        try await fixture.assertWindowButtonsCentered()
    }

    @MainActor
    func testFullScreenLeavesTitleBarToAppKitAndRestoresHeader() async throws {
        TestScreen.hold()
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required for the design header.") }
        let application = NSApplication.shared
        let previousPolicy = application.activationPolicy()
        _ = application.setActivationPolicy(.regular)
        application.finishLaunching()
        // Only the header chrome, whose title bar layout full screen exercises.
        let host = NSHostingView(rootView: VStack(spacing: 0) {
            Color.clear.frame(height: WindowHeaderChrome.height).background(WindowHeaderChrome())
            Spacer(minLength: 0)
        })
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1280, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
            _ = application.setActivationPolicy(previousPolicy)
        }
        try await Self.assertWindowButtonsCentered(in: window)
        // AppKit tiles the title bar for full screen while it is still in the
        // window, before moving it to the menu bar reveal window.
        await toggleFullScreen(window)
        XCTAssertTrue(window.styleMask.contains(.fullScreen))
        await toggleFullScreen(window)
        XCTAssertFalse(window.styleMask.contains(.fullScreen))
        try await Self.assertWindowButtonsCentered(in: window)
    }

    /// Enters or leaves full screen and waits for the transition to finish.
    @MainActor
    private func toggleFullScreen(_ window: NSWindow) async {
        let finished = expectation(forNotification: window.styleMask.contains(.fullScreen)
            ? NSWindow.didExitFullScreenNotification : NSWindow.didEnterFullScreenNotification, object: window)
        window.toggleFullScreen(nil)
        await fulfillment(of: [finished], timeout: 10)
    }

    @MainActor
    private static func assertWindowButtonsCentered(in window: NSWindow, file: StaticString = #filePath, line: UInt = #line) async throws {
        // SwiftUI creates the header's AppKit view on its first update.
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            window.contentView?.layoutSubtreeIfNeeded()
            let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0) }
            if buttons.count == 3, buttons.allSatisfy({
                abs(window.frame.height - $0.convert($0.bounds, to: nil).midY - WindowHeaderChrome.height / 2) < 0.5
            }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            let button = try XCTUnwrap(window.standardWindowButton(kind), file: file, line: line)
            let frame = button.convert(button.bounds, to: nil)
            XCTAssertEqual(window.frame.height - frame.midY, WindowHeaderChrome.height / 2, accuracy: 0.5,
                           "Window buttons are vertically centered in the header: \(kind.rawValue) \(frame) container \(button.superview?.superview?.frame ?? .zero) window \(window.frame)", file: file, line: line)
            XCTAssertLessThanOrEqual(frame.maxX, WindowHeaderChrome.windowButtonsWidth, file: file, line: line)
            if kind == .closeButton {
                XCTAssertEqual(frame.minX, window.frame.height - frame.maxY, accuracy: 0.5,
                               "Window buttons have equal top and leading margins.", file: file, line: line)
            }
            let hit = try XCTUnwrap(window.contentView?.superview?.hitTest(
                button.superview!.convert(NSPoint(x: button.frame.midX, y: button.frame.midY), to: window.contentView?.superview)),
                file: file, line: line)
            XCTAssertTrue(hit === button || hit.isDescendant(of: button), "Window buttons remain clickable.", file: file, line: line)
        }
    }

    @MainActor
    func testLongDesignNameStaysCenteredClearOfActionsAndWhileRenaming() async throws {
        TestScreen.hold()
        let name = "Enclosure " + String(repeating: "with a very long descriptive design name ", count: 5)
            .trimmingCharacters(in: .whitespaces)
        let fixture = try Fixture(name: name)
        defer { fixture.close() }
        let host = fixture.host
        XCTAssertTrue(fixture.state.canRenameProject)
        try await fixture.assertWindowButtonsCentered()
        let saveNew = try await fixture.saveNewFrame()
        XCTAssertEqual(saveNew.height, 30, accuracy: 0.5)

        // The centered name sits under the window's center inside AppKit's
        // own title bar band, and clicking it begins renaming in place.
        try fixture.click(NSPoint(x: host.bounds.midX, y: fixture.headerMidY))
        let field = try await fixture.renameField()
        XCTAssertEqual(field.stringValue, name)
        XCTAssertEqual(field.alignment, .center)
        let fieldFrame = host.convert(field.bounds, from: field)
        XCTAssertEqual(fieldFrame.midX, host.bounds.midX, accuracy: 1, "The name stays centered while it is edited.")
        // A long name fills the space between the window buttons and the
        // actions, with equal room on both sides, and is clipped there.
        XCTAssertLessThanOrEqual(fieldFrame.maxX, saveNew.minX - 14)
        XCTAssertGreaterThanOrEqual(fieldFrame.minX, WindowHeaderChrome.windowButtonsWidth)
        XCTAssertGreaterThan(fieldFrame.width, host.bounds.width - 2 * (host.bounds.maxX - saveNew.minX) - 2 * 14 - 30)
    }

    @MainActor
    func testClickingNotSavedTriesToSaveAgain() async throws {
        TestScreen.hold()
        let fixture = try Fixture(name: "Header retry check")
        defer { fixture.close() }
        let state = fixture.state
        state.saveRetryDelays = .seconds(3_600)...(.seconds(3_600))
        // A test that throws here fails with an error of SwiftUI's instead of its own.
        guard await fixture.becomes({ !state.hasUnsavedChanges && !state.isWorking }) else { return XCTFail("The design was not saved.") }
        // A message that no attempt to save can settle.
        state.saveStatus = "Not saved: The previous design could not be restored."
        guard await fixture.becomes({ try fixture.statusPixels().accent > 100 }) else { return XCTFail("The message does not show.") }
        for scale in [1.0, 2] { XCTAssertLessThan(try fixture.statusPixels(scale: scale).underline, 20, "Plain text at \(scale)x") }

        try fixture.setWritable(false)
        state.showGrid = false
        guard await fixture.becomes({ state.retriesSave }) else { return XCTFail("The save did not fail.") }
        _ = await fixture.becomes({ try fixture.statusPixels().underline > 100 })
        for scale in [1.0, 2] { XCTAssertGreaterThan(try fixture.statusPixels(scale: scale).underline, 100, "A button at \(scale)x") }

        let saves = state.startedSaves
        try fixture.setWritable(true)
        try fixture.click(NSPoint(x: fixture.host.bounds.midX, y: fixture.headerMidY + (fixture.host.isFlipped ? 18 : -18)))
        XCTAssertEqual(state.startedSaves, saves + 1, "The click saves")
        guard await fixture.becomes({ !state.hasUnsavedChanges }) else { return XCTFail("The design was not saved.") }
        guard await fixture.becomes({ try fixture.statusPixels().accent == 0 }) else { return XCTFail("The message still shows.") }
        XCTAssertEqual(try ProjectStore.read(from: try XCTUnwrap(state.projectURL), caching: false).showGrid, false)
    }

    @MainActor
    func testTheHeaderSaysNothingOfACopy() async throws {
        TestScreen.hold()
        guard NSSavePanel.perform(NSSelectorFromString("savePanel"))?.takeUnretainedValue() is NSSavePanel else {
            throw XCTSkip("macOS made no save panel.")
        }
        let fixture = try Fixture(name: "Header copy check")
        defer { fixture.close() }
        let state = fixture.state
        state.saveRetryDelays = .seconds(3_600)...(.seconds(3_600))
        guard await fixture.becomes({ !state.hasUnsavedChanges && !state.isWorking }) else { return XCTFail("The design was not saved.") }
        let missing = fixture.directory.appendingPathComponent("Missing/Copy.lad"), copy = fixture.directory.appendingPathComponent("Copy.lad")
        state.runSaveAsPanel = { _ in missing }
        state.saveProject(as: true)
        guard await fixture.becomes({ state.error != nil }) else { return XCTFail("The copy did not fail.") }
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(try fixture.statusPixels().accent, 0, "The design itself is saved")

        // LAD's own attempt finds the conflict, so no dialog opens.
        try fixture.setWritable(false)
        state.messages.append(ChatMessage(role: "user", content: "Asked here"))
        state.showGrid = false
        guard await fixture.becomes({ state.retriesSave }) else { return XCTFail("The save did not fail.") }
        try fixture.setWritable(true)
        let url = try XCTUnwrap(state.projectURL)
        var project = try ProjectStore.read(from: url, caching: false)
        project.messages.append(ChatMessage(role: "user", content: "Asked elsewhere"))
        try ProjectStore.write(project, to: url)
        state.retrySave(automatically: true)
        guard await fixture.becomes({ state.saveConflict != nil }) else { return XCTFail("The conflict was not found.") }
        guard await fixture.becomes({ try fixture.statusPixels().underline > 100 }) else { return XCTFail("The conflict does not show.") }
        state.runSaveAsPanel = { _ in copy }
        state.saveProject(as: true)
        guard await fixture.becomes({ FileManager.default.fileExists(atPath: copy.path) }) else { return XCTFail("The copy was not written.") }
        try? await Task.sleep(for: .milliseconds(300))
        for scale in [1.0, 2] { XCTAssertGreaterThan(try fixture.statusPixels(scale: scale).underline, 100, "The conflict still waits at \(scale)x") }
    }

    @MainActor
    func testTheHeaderSaysNothingOfWhatOnlyLADWouldSave() async throws {
        TestScreen.hold()
        guard getuid() != 0 else { throw XCTSkip("Filesystem permission failures need an unprivileged test process.") }
        let fixture = try Fixture(name: "Header reading check")
        defer { fixture.close() }
        let state = fixture.state
        state.saveRetryDelays = .seconds(3_600)...(.seconds(3_600))
        guard await fixture.becomes({ !state.hasUnsavedChanges && !state.isWorking }) else { return XCTFail("The design was not saved.") }
        // LAD gives a design the agent settings it lacks when it opens.
        let url = try XCTUnwrap(state.projectURL)
        var older = try ProjectStore.read(from: url, caching: false)
        older.codexSettings = nil
        // The window would bring in what changes in its own file.
        state.newProject()
        try ProjectStore.write(older, to: url)
        try fixture.setWritable(false, at: url)
        let saves = state.startedSaves
        state.loadProject(try ProjectAutosaveStore.readProject(from: url), from: url)
        XCTAssertGreaterThan(state.startedSaves, saves)
        guard await fixture.becomes({ !state.hasUnsavedChanges || state.retriesSave }) else { return XCTFail("The save did not end.") }
        try? await Task.sleep(for: .milliseconds(300))
        for scale in [1.0, 2] { XCTAssertEqual(try fixture.statusPixels(scale: scale).accent, 0, "Nothing changed at \(scale)x") }

        state.showGrid.toggle()
        guard await fixture.becomes({ try fixture.statusPixels().underline > 100 }) else { return XCTFail("The change is not reported.") }
        XCTAssertEqual(state.saveStatus, "Not saved: You don’t have permission to change the design’s file.")
    }

    /// The status is one line, which is cut off where it has no room.
    @MainActor
    func testTheReasonForAFailedSaveFitsTheNarrowestWindow() async throws {
        TestScreen.hold()
        guard getuid() != 0 else { throw XCTSkip("Filesystem permission failures need an unprivileged test process.") }
        let fixture = try Fixture(name: "Header reason check")
        defer { fixture.close() }
        let state = fixture.state
        state.saveRetryDelays = .seconds(3_600)...(.seconds(3_600))
        fixture.window.setContentSize(NSSize(width: 1080, height: 700))
        guard await fixture.becomes({ !state.hasUnsavedChanges && !state.isWorking }) else { return XCTFail("The design was not saved.") }
        try fixture.setWritable(false)
        state.messages.append(ChatMessage(role: "user", content: "Asked here"))
        state.showGrid = false
        guard await fixture.becomes({ state.retriesSave }) else { return XCTFail("The save did not fail.") }
        let message = "Not saved: You don’t have permission to change the design’s file."
        XCTAssertEqual(state.saveStatus, message)
        let width = (message as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 10)]).width
        _ = await fixture.becomes({ try fixture.statusPixels().width > width - 3 })
        for scale in [1.0, 2] { XCTAssertEqual(try fixture.statusPixels(scale: scale).width, width, accuracy: 3, "The whole message shows at \(scale)x") }
    }

    @MainActor
    private final class Fixture {
        let directory: URL
        let state: AppState
        let host: NSHostingView<WorkspaceView>
        let window: NSWindow
        private let previousPolicy: NSApplication.ActivationPolicy
        let preferences: TestPreferences

        init(name: String) throws {
            guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required for the design header.") }
            let application = NSApplication.shared
            previousPolicy = application.activationPolicy()
            _ = application.setActivationPolicy(.regular)
            application.finishLaunching()
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("LAD-header-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            preferences = TestPreferences(codex: directory.appendingPathComponent("missing-codex").path)
            let project = LADProject(messages: [ChatMessage(role: "user", content: "Design an enclosure.")], revisions: [],
                                     selectedRevisionID: nil, projectID: UUID(), projectName: name)
            let source = directory.appendingPathComponent("\(name).lad")
            try ProjectStore.write(project, to: source)
            state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), defaults: preferences.defaults)
            state.loadProject(project, from: source)
            host = NSHostingView(rootView: WorkspaceView(state: state))
            host.sizingOptions = []
            host.appearance = NSAppearance(named: .darkAqua)
            // The window style that `.windowStyle(.hiddenTitleBar)` produces.
            window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1280, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.title = name
            window.isReleasedWhenClosed = false
            window.contentView = host
            application.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.displayIfNeeded()
        }

        func close() {
            state.cancel()
            window.orderOut(nil)
            window.contentView = nil
            window.close()
            _ = NSApplication.shared.setActivationPolicy(previousPolicy)
            try? setWritable(true)
            try? FileManager.default.removeItem(at: directory)
        }

        func assertWindowButtonsCentered(file: StaticString = #filePath, line: UInt = #line) async throws {
            try await WorkspaceHeaderTests.assertWindowButtonsCentered(in: window, file: file, line: line)
        }

        /// The vertical center of the header in the host's coordinates.
        var headerMidY: CGFloat {
            host.isFlipped ? WindowHeaderChrome.height / 2 : host.bounds.maxY - WindowHeaderChrome.height / 2
        }

        func isInHeader(_ frame: NSRect) -> Bool { abs(frame.midY - headerMidY) < WindowHeaderChrome.height / 2 }

        func saveNewFrame() async throws -> NSRect {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                // Save New is the AppKit-backed button among the trailing actions.
                if let frame = Self.descendants(host).compactMap({ $0 as? NSButton }).map({ host.convert($0.bounds, from: $0) })
                    .filter({ isInHeader($0) && $0.minX > host.bounds.midX }).min(by: { $0.minX < $1.minX }) {
                    return frame
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw LADError.message("The header did not show Save New.")
        }

        func renameField() async throws -> NSTextField {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                if let field = Self.descendants(host).compactMap({ $0 as? NSTextField }).first(where: {
                    $0.isEditable && isInHeader(host.convert($0.bounds, from: $0))
                }) { return field }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw LADError.message("Clicking the design name did not begin renaming.")
        }

        func click(_ point: NSPoint) throws {
            let location = host.convert(point, to: nil)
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

        /// Keeps the design's file from being replaced, or allows it again.
        func setWritable(_ writable: Bool, at url: URL? = nil) throws {
            try FileManager.default.setAttributes([.posixPermissions: writable ? 0o755 : 0o555],
                                                  ofItemAtPath: try XCTUnwrap(url ?? state.projectURL).path)
        }

        /// Whether a condition holds within a while.
        func becomes(_ condition: () throws -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(15)
            while (try? condition()) != true {
                guard ContinuousClock.now < deadline else { return false }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return true
        }

        func headerImage(scale: CGFloat) throws -> NSBitmapImageRep {
            host.layoutSubtreeIfNeeded()
            let area = NSRect(x: 0, y: host.isFlipped ? 0 : host.bounds.maxY - WindowHeaderChrome.height,
                              width: host.bounds.width, height: WindowHeaderChrome.height)
            let space = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: area)).colorSpace
            let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(area.width * scale), pixelsHigh: Int(area.height * scale),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?
                .retagging(with: space))
            image.size = area.size
            host.cacheDisplay(in: area, to: image)
            return image
        }

        /// The accent-colored pixels below the design's name, the longest
        /// unbroken row of them in points, and how far apart they are.
        func statusPixels(scale: CGFloat = 1) throws -> (accent: Int, underline: CGFloat, width: CGFloat) {
            let image = try headerImage(scale: scale), accent = try XCTUnwrap(NSColor(Palette.accent).usingColorSpace(.sRGB))
            let center = image.pixelsWide / 2, reach = Int(200 * scale)
            var count = 0, longest = 0, first = Int.max, last = 0
            for y in Int((WindowHeaderChrome.height / 2 + 11) * scale)..<image.pixelsHigh {
                var run = 0
                for x in (center - reach)..<(center + reach) {
                    let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)
                    // Half covered, as an underline between two rows of pixels is.
                    let isAccent = color.map { $0.redComponent > 0.45 && $0.redComponent - $0.blueComponent > 0.5 * (accent.redComponent - accent.blueComponent) } ?? false
                    run = isAccent ? run + 1 : 0
                    if isAccent { count += 1; first = min(first, x); last = max(last, x) }
                    longest = max(longest, run)
                }
            }
            return (count, CGFloat(longest) / scale, CGFloat(max(0, last - first + 1)) / scale)
        }

        private static func descendants(_ view: NSView) -> [NSView] {
            view.subviews + view.subviews.flatMap(descendants)
        }
    }
}
