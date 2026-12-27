import AppKit
import SwiftUI
import XCTest
@testable import LAD

/// While a window opens a design, it takes nothing that the design would
/// replace. iCloud can take minutes to bring one.
@MainActor
final class ProjectWindowOpeningTests: XCTestCase {
    func testAWindowTakesNothingUntilItsDesignIsOpen() async throws {
        try requireScreen()
        let fixture = try OpeningFixture(self)
        let source = try fixture.design(named: "Bracket", prompt: "Saved draft")
        let state = fixture.state(), arrives = fixture.hold(source)
        let window = fixture.show(state)
        fixture.open(source, in: state)
        await fixture.settle(window)
        /// The ways in that change what the window holds.
        func taken() async throws -> [String] {
            var names: [String] = []
            for (name, enter) in try fixture.waysIn(state, window) {
                let shown = Input(state, window)
                try enter()
                await fixture.settle(window)
                if Input(state, window) != shown { names.append(name) }
            }
            return names
        }
        // At first the controls look as always, and later they look off.
        let atFirst = try await taken()
        XCTAssertEqual(atFirst, [])
        try await fixture.waitUntilControlsLookOff(window)
        let later = try await taken()
        XCTAssertEqual(later, [])
        XCTAssertTrue(state.isWorking)

        arrives.signal()
        try await fixture.waitUntil("the design is open") { state.projectURL != nil }
        await fixture.settle(window)
        XCTAssertEqual(state.prompt, "Saved draft")
        let afterwards = try await taken()
        XCTAssertEqual(afterwards, try fixture.waysIn(state, window).map(\.0))
    }

    func testARequestWaitsForTheDesign() async throws {
        try requireScreen()
        let fixture = try OpeningFixture(self)
        let source = try fixture.design(named: "Bracket")
        let state = fixture.state(), arrives = fixture.hold(source)
        let window = fixture.show(state), editor = try fixture.editor(window)
        fixture.open(source, in: state, restoring: true)
        await fixture.settle(window)
        window.makeFirstResponder(editor)
        state.prompt = "Make it wider"
        await fixture.settle(window)
        for (name, send) in fixture.waysToSend(state, window) {
            try send()
            await fixture.settle(window)
            XCTAssertEqual(state.queuedRequests.map(\.content), [], name)
            XCTAssertEqual(state.prompt, "Make it wider", name)
        }
        state.stopGeneration()
        arrives.signal()
    }

    /// A click on one would open it, so this only asks where a click goes.
    func testTheAgentMenusWaitForTheDesign() async throws {
        try requireScreen()
        let fixture = try OpeningFixture(self)
        let source = try fixture.design(named: "Bracket")
        let state = fixture.state(), arrives = fixture.hold(source)
        let window = fixture.show(state)
        fixture.open(source, in: state)
        await fixture.settle(window)
        XCTAssertEqual(try fixture.menusTakingClicks(window), 0)
        arrives.signal()
        try await fixture.waitUntil("the design is open") { state.projectURL != nil }
        await fixture.settle(window)
        XCTAssertEqual(try fixture.menusTakingClicks(window), 2)
    }

    func testTheKeyboardStaysWithThePromptWhileADesignOpens() async throws {
        try requireScreen()
        for slowly in [false, true] {
            let fixture = try OpeningFixture(self)
            let source = try fixture.design(named: "Bracket", prompt: "Saved draft")
            let state = fixture.state(), arrives = fixture.hold(source)
            let window = fixture.show(state), editor = try fixture.editor(window)
            fixture.open(source, in: state)
            await fixture.settle(window)
            XCTAssertTrue(window.makeFirstResponder(editor))
            if slowly { try await fixture.waitUntilControlsLookOff(window) }
            let grid = state.showGrid
            for (text, code) in [("q", 12), (" ", 49), ("\r", 36), ("\u{7F}", 51), ("\u{F702}", 123)] as [(String, UInt16)] {
                window.sendEvent(try fixture.key(text, code, in: window))
                XCTAssertTrue(window.firstResponder === editor, "Key \(code)")
            }
            await fixture.settle(window)
            XCTAssertEqual(state.prompt, "")
            XCTAssertEqual(state.showGrid, grid)

            arrives.signal()
            try await fixture.waitUntil("the design is open") { state.projectURL != nil }
            await fixture.settle(window)
            XCTAssertTrue(window.firstResponder === editor, "slowly: \(slowly)")
            editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
            window.sendEvent(try fixture.key("q", 12, in: window))
            await fixture.settle(window)
            XCTAssertEqual(state.prompt, "Saved draftq")
        }
    }

    func testThePromptTakesTextAtOnceWhenTheDesignDoesNotOpen() async throws {
        try requireScreen()
        for slowly in [false, true] {
            for fails in [false, true] {
                let fixture = try OpeningFixture(self)
                let source = try fixture.design(named: "Bracket")
                let state = fixture.state(), arrives = fixture.hold(source)
                let window = fixture.show(state), editor = try fixture.editor(window)
                fixture.open(source, in: state)
                await fixture.settle(window)
                window.makeFirstResponder(editor)
                if slowly { try await fixture.waitUntilControlsLookOff(window) }
                if fails {
                    try FileManager.default.removeItem(at: source)
                    arrives.signal()
                    try await fixture.waitUntil("the design failed to open") { state.error != nil }
                } else { state.stopGeneration() }
                await fixture.settle(window)
                XCTAssertTrue(window.firstResponder === editor)
                XCTAssertTrue(editor.isEditable)
                window.sendEvent(try fixture.key("q", 12, in: window))
                await fixture.settle(window)
                XCTAssertEqual(state.prompt, "q", "slowly: \(slowly), fails: \(fails)")
                if !fails { arrives.signal() }
            }
        }
    }

    func testControlsLookOffOnlyWhenOpeningTakesLong() async throws {
        try requireScreen()
        // Long enough for a slow Mac to draw the window several times first.
        let slowOpening = Duration.seconds(3)
        for dark in [true, false] {
            let fixture = try OpeningFixture(self)
            let source = try fixture.design(named: "Bracket")
            let state = fixture.state(), arrives = fixture.hold(source)
            let window = fixture.show(state, dark: dark, slowOpening: slowOpening)
            // Without a blinking insertion point.
            window.makeFirstResponder(nil)
            let opened = ContinuousClock.now
            fixture.open(source, in: state)
            await fixture.settle(window)
            let areas = try fixture.controls(state, window), stop = try fixture.stopButton(window)
            let first = try Drawing(window)
            var frames = 0
            while true {
                try await Task.sleep(for: .milliseconds(20))
                let frame = try Drawing(window)
                guard ContinuousClock.now - opened < slowOpening else { break }
                frames += 1
                for (name, area) in areas { XCTAssertEqual(frame.pixels(in: area), first.pixels(in: area), "\(name), dark: \(dark)") }
            }
            XCTAssertGreaterThan(frames, 0)

            try await fixture.waitUntilControlsLookOff(window, after: slowOpening)
            let off = try Drawing(window)
            for (name, area) in areas {
                XCTAssertLessThan(off.contrast(in: area) * 5, first.contrast(in: area) * 4, "\(name), dark: \(dark)")
            }
            XCTAssertEqual(off.pixels(in: stop), first.pixels(in: stop), "Stop works, dark: \(dark)")

            arrives.signal()
            try await fixture.waitUntil("the design is open") { state.projectURL != nil }
            await fixture.settle(window)
            // The status bar is gone, which moves what is above it.
            let afterwards = try Drawing(window)
            for (before, after) in zip(areas, try fixture.controls(state, window)) {
                XCTAssertEqual(afterwards.pixels(in: after.1), first.pixels(in: before.1), "\(before.0), dark: \(dark)")
            }
        }
    }

    private func requireScreen() throws {
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required to show the design.") }
        TestScreen.hold()
    }
}

/// What a window holds that opening a design replaces.
@MainActor
private struct Input: Equatable {
    let prompt: String, text: String, attachments: [String], requests: [String]
    let settings: CodexProjectSettings, permissions: AgentPermissionPolicy
    let showGrid: Bool, printVersion: Bool, printLayout: Bool
    let projection: ViewportProjectionMode, display: ViewportDisplayMode
    let partsPane: Double, library: [String], showsLibrary: Bool

    init(_ state: AppState, _ window: NSWindow) {
        prompt = state.prompt
        text = window.contentView.flatMap { find(PromptTextView.self, in: $0) }?.string ?? ""
        attachments = state.pendingAttachments.map(\.name)
        requests = state.queuedRequests.map(\.content)
        settings = state.codexSettings
        permissions = state.permissions.choice(for: state.permissionProject)
        showGrid = state.showGrid; printVersion = state.printVersionView; printLayout = state.printLayoutView
        projection = state.projectionMode; display = state.displayMode
        partsPane = state.partsPaneFraction
        library = state.library.items.map(\.name)
        showsLibrary = NSApp.windows.contains {
            guard let library = $0.delegate as? ProjectLibraryPanelController else { return false }
            return library.owner === window && library.isVisible
        }
    }
}

@MainActor
private func find<View: NSView>(_ type: View.Type, in view: NSView, where matches: (View) -> Bool = { _ in true }) -> View? {
    if let view = view as? View, matches(view) { return view }
    for child in view.subviews {
        if let found = find(type, in: child, where: matches) { return found }
    }
    return nil
}

@MainActor
final class OpeningFixture {
    let root: URL
    private let preferences = TestPreferences(codex: "/missing/codex")
    private var states: [AppState] = [], windows: [NSWindow] = [], held: [DispatchSemaphore] = []

    init(_ test: XCTestCase) throws {
        root = ProjectFileOrigin.canonicalURL(FileManager.default.temporaryDirectory)
            .appendingPathComponent("LAD-opening-\(UUID())", isDirectory: true)
        preferences.defaults.set("/missing/claude", forKey: ClaudeExecutable.preferenceKey)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        test.addTeardownBlock { @MainActor [self] in
            for semaphore in held { semaphore.signal() }
            for state in states { state.cancel(); state.newProject() }
            for window in windows { window.orderOut(nil); window.contentView = nil; window.close() }
            try? FileManager.default.removeItem(at: root)
            ProjectPackage.clearSessionCache()
        }
    }

    func state() -> AppState {
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root), geometryCache: nil, defaults: preferences.defaults)
        state.setActiveProject(true)
        states.append(state)
        return state
    }

    func design(named name: String, prompt: String? = nil) throws -> URL {
        let url = root.appendingPathComponent("\(name).lad")
        var project = LADProject(messages: [ChatMessage(role: "user", content: "Make a \(name)")], revisions: [],
                                 selectedRevisionID: nil, projectID: UUID(), projectName: name)
        project.draftPrompt = prompt
        try ProjectStore.write(project, to: url)
        return url
    }

    /// Keeps readers of a design waiting until the semaphore is signaled, as
    /// iCloud does until the design has arrived.
    func hold(_ url: URL) -> DispatchSemaphore {
        let release = DispatchSemaphore(value: 0), ready = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            var error: NSError?
            NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: [], error: &error) { _ in
                ready.signal(); release.wait()
            }
        }
        ready.wait()
        held.append(release)
        return release
    }

    func open(_ url: URL, in state: AppState, restoring: Bool = false) {
        if restoring {
            preferences.defaults.set(url.path, forKey: "lastAutosavedProjectPath")
            state.start()
        } else { state.start(restoringRecent: false, opening: url) }
        XCTAssertTrue(state.isWorking)
    }

    /// The design's window as it ships.
    func show(_ state: AppState, dark: Bool = true, size: NSSize = NSSize(width: 1280, height: 780),
              slowOpening: Duration = .seconds(1)) -> NSWindow {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: WorkspaceView(state: state, slowOpening: slowOpening).frame(minWidth: 1080, minHeight: 700)
            .preferredColorScheme(.dark).tint(Palette.accent))
        host.sizingOptions = []
        let window = KeyWindow(contentRect: NSRect(origin: NSPoint(x: 40, y: 40), size: size),
                               styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                               backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        windows.append(window)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        return window
    }

    func editor(_ window: NSWindow) throws -> PromptTextView { try XCTUnwrap(find(PromptTextView.self, in: window.contentView!)) }

    /// The ways to enter something, by hand or through the state behind a menu.
    func waysIn(_ state: AppState, _ window: NSWindow) throws -> [(String, @MainActor () throws -> Void)] {
        let editor = try editor(window), content = try XCTUnwrap(window.contentView)
        let region = try XCTUnwrap(find(PromptFilePathDropView.self, in: content))
        let viewport = try XCTUnwrap(state.viewportView), split = try XCTUnwrap(find(ProjectSidebarNativeSplitView.self, in: content))
        // The same image is attached once.
        func image(_ color: NSColor) throws -> (url: URL, data: Data) {
            let url = root.appendingPathComponent("\(UUID()).png"), data = try ImageAttachmentTestImage.png(color)
            try data.write(to: url)
            return (url, data)
        }
        let pasted = try image(.red), dropped = try image(.green), attached = try image(.blue)
        let other = root.appendingPathComponent("Notes.txt")
        try Data("notes".utf8).write(to: other)
        func text(_ action: @escaping @MainActor () throws -> Void) -> @MainActor () throws -> Void {
            { window.makeFirstResponder(editor); try action() }
        }
        func paste(_ type: NSPasteboard.PasteboardType, _ data: Data) -> @MainActor () throws -> Void {
            text {
                let board = NSPasteboard.withUniqueName()
                defer { board.releaseGlobally() }
                board.setData(data, forType: type)
                _ = editor.readSelection(from: board, type: type)
            }
        }
        func drop(_ url: URL) -> @MainActor () throws -> Void {
            {
                let drag = FinderDrag([url])
                defer { drag.draggingPasteboard.releaseGlobally() }
                guard region.draggingEntered(drag) != [], region.prepareForDragOperation(drag) else { return }
                _ = region.performDragOperation(drag)
            }
        }
        /// A control over the viewport, from its top left.
        func toggle(_ x: CGFloat, _ y: CGFloat) -> @MainActor () throws -> Void {
            { [self] in
                let area = viewport.convert(viewport.bounds, to: nil)
                try click(NSPoint(x: area.minX + x, y: area.maxY - y), in: window)
            }
        }
        func segment(of count: Int) -> @MainActor () throws -> Void {
            { [self] in
                let picker = try XCTUnwrap(find(NSSegmentedControl.self, in: content) { $0.segmentCount == count })
                let index = picker.selectedSegment == 0 ? 1 : 0
                let area = picker.convert(picker.bounds, to: nil)
                try click(NSPoint(x: area.minX + area.width * (CGFloat(index) + 0.5) / CGFloat(count), y: area.midY), in: window)
            }
        }
        let vendor: AgentVendor = state.codexSettings.vendor == .codex ? .claude : .codex
        return [
            ("typed text", text { [self] in window.sendEvent(try key("q", 12, in: window)) }),
            ("dictated text", text { editor.insertText("dictated", replacementRange: editor.selectedRange()) }),
            ("composed text", text {
                editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: PromptWorkspaceFixture.marked)
                editor.unmarkText()
            }),
            ("a new line", text { [self] in window.sendEvent(try key("\r", 36, in: window, modifiers: .option)) }),
            ("pasted text", paste(.string, Data("pasted".utf8))),
            ("a pasted image", paste(.png, pasted.data)),
            ("a dropped image", drop(dropped.url)),
            ("a dropped file", drop(other)),
            ("an attached file", { state.attachSourceFiles(urls: [attached.url]) }),
            ("the agent", { state.selectAgentVendor(vendor) }),
            ("the model", { state.selectCodexModel("model-\(UUID())") }),
            ("the reasoning level", { state.selectCodexReasoningEffort(state.codexSettings.reasoningEffort == "low" ? "high" : "low") }),
            ("the grid", toggle(87, 41)),
            ("the 3D printing version", toggle(41, 87)),
            ("the 3D printing layout", toggle(87, 87)),
            ("the projection", segment(of: 2)),
            ("the display", segment(of: 4)),
            ("the parts pane", { [self] in
                let divider = split.convert(NSPoint(x: split.bounds.midX, y: split.arrangedSubviews[0].frame.maxY + 0.5), to: nil)
                try drag(from: divider, to: NSPoint(x: divider.x, y: divider.y + 60), in: window)
            }),
            ("the library", { [self] in
                try click(NSPoint(x: content.bounds.maxX - 54, y: viewport.convert(viewport.bounds, to: nil).maxY - 27), in: window)
            })
        ]
    }

    /// Where the window draws what waits for the design, and draws it the same
    /// before and after, from the top left of the window.
    func controls(_ state: AppState, _ window: NSWindow) throws -> [(String, NSRect)] {
        let content = try XCTUnwrap(window.contentView), viewport = try XCTUnwrap(state.viewportView)
        func area(_ view: NSView) -> NSRect {
            let area = view.convert(view.bounds, to: nil)
            return NSRect(x: area.minX, y: content.bounds.height - area.maxY, width: area.width, height: area.height)
        }
        let view = area(viewport), prompt = area(try XCTUnwrap(try editor(window).enclosingScrollView))
        let pickers = try [2, 4].map { count in area(try XCTUnwrap(find(NSSegmentedControl.self, in: content) { $0.segmentCount == count })) }
        return [("the grid", NSRect(x: view.minX + 70, y: view.minY + 24, width: 34, height: 34)),
                ("the 3D printing views", NSRect(x: view.minX + 24, y: view.minY + 70, width: 80, height: 34)),
                ("the projection", pickers[0]), ("the display", pickers[1]),
                ("the library", NSRect(x: content.bounds.maxX - 64, y: view.minY + 17, width: 20, height: 20)),
                ("the prompt", NSRect(x: prompt.minX, y: prompt.minY, width: prompt.width, height: 20)),
                ("the buttons to attach", NSRect(x: prompt.minX, y: prompt.maxY + 12, width: 44, height: 24))]
    }

    /// Before the Send button, below the prompt.
    func stopButton(_ window: NSWindow) throws -> NSRect {
        let scroll = try XCTUnwrap(try editor(window).enclosingScrollView), area = scroll.convert(scroll.bounds, to: nil)
        return NSRect(x: area.maxX - 84, y: window.contentView!.bounds.height - area.minY + 10, width: 36, height: 28)
    }

    /// The permissions and the agent's model, below the prompt.
    func menusTakingClicks(_ window: NSWindow) throws -> Int {
        let content = try XCTUnwrap(window.contentView)
        let prompt = try XCTUnwrap(try editor(window).enclosingScrollView)
        let left = prompt.convert(prompt.bounds, to: nil).minX
        func menus(in view: NSView) -> [NSPopUpButton] {
            (view as? NSPopUpButton).map { [$0] } ?? view.subviews.flatMap(menus)
        }
        return menus(in: content).filter { menu in
            let area = menu.convert(menu.bounds, to: nil)
            guard area.minX > left, !menu.isHiddenOrHasHiddenAncestor else { return false }
            let place = content.superview?.convert(NSPoint(x: area.midX, y: area.midY), from: nil) ?? .zero
            return content.hitTest(place)?.isDescendant(of: menu) == true
        }.count
    }

    func waysToSend(_ state: AppState, _ window: NSWindow) -> [(String, @MainActor () throws -> Void)] {
        [("Return", { [self] in window.sendEvent(try key("\r", 36, in: window)) }),
         ("⌘Return", { [self] in _ = window.performKeyEquivalent(with: try key("\r", 36, in: window, modifiers: .command)) }),
         ("the Send button", { [self] in
             let scroll = try XCTUnwrap(try editor(window).enclosingScrollView), area = scroll.convert(scroll.bounds, to: nil)
             try click(NSPoint(x: area.maxX - 15, y: area.minY - 24), in: window)
         })]
    }

    func key(_ characters: String, _ code: UInt16, in window: NSWindow, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    func click(_ location: NSPoint, in window: NSWindow) throws { try drag(from: location, to: location, in: window) }

    /// The later events wait in the queue, where a control that tracks the
    /// mouse looks for them.
    func drag(from start: NSPoint, to end: NSPoint, in window: NSWindow) throws {
        func event(_ type: NSEvent.EventType, _ location: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
        }
        for later in try (start == end ? [] : [event(.leftMouseDragged, end)]) + [event(.leftMouseUp, end)] {
            NSApp.postEvent(later, atStart: false)
        }
        window.sendEvent(try event(.leftMouseDown, start))
        while let later = NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: Date(), inMode: .default, dequeue: true) {
            window.sendEvent(later)
        }
    }

    func settle(_ window: NSWindow) async {
        for _ in 0..<8 {
            window.contentView?.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(15))
        }
        while states.contains(where: \.isReadingPromptAttachments) { try? await Task.sleep(for: .milliseconds(15)) }
    }

    func waitUntilControlsLookOff(_ window: NSWindow, after slowOpening: Duration = .seconds(1)) async throws {
        try await Task.sleep(for: slowOpening + .milliseconds(200))
        await settle(window)
    }

    func waitUntil(_ description: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting until \(description).", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// What a window shows, by points from its top left.
@MainActor
private struct Drawing {
    private let bitmap: NSBitmapImageRep
    private let scale: CGFloat

    init(_ window: NSWindow) throws {
        let host = try XCTUnwrap(window.contentView)
        host.layoutSubtreeIfNeeded()
        bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
    }

    func pixels(in area: NSRect) -> Data {
        let size = bitmap.bitsPerPixel / 8, columns = Int(area.minX * scale)..<Int(area.maxX * scale)
        return (Int(area.minY * scale)..<Int(area.maxY * scale)).reduce(into: Data()) { data, y in
            data.append(bitmap.bitmapData! + y * bitmap.bytesPerRow + columns.lowerBound * size, count: columns.count * size)
        }
    }

    /// The furthest that anything in an area is from its most common color.
    func contrast(in area: NSRect) -> Int {
        let size = bitmap.bitsPerPixel / 8, bytes = [UInt8](pixels(in: area))
        let colors = stride(from: 0, to: bytes.count, by: size).map { Array(bytes[$0..<$0 + size]) }
        let background = Dictionary(grouping: colors) { $0 }.max { $0.value.count < $1.value.count }?.key ?? []
        return colors.map { zip($0, background).map { abs(Int($0) - Int($1)) }.reduce(0, +) }.max() ?? 0
    }
}
