import AppKit
import SceneKit
import SwiftUI
import XCTest
@testable import LAD

/// Types into the MOTION fields of a whole design window with in-process
/// keyboard and mouse events.
final class AssemblyMotionFieldTests: XCTestCase {
    @MainActor
    func testAPositionIsTypedWholeBeforeTheJointMovesThere() async throws {
        let window = try await MotionWindow()
        defer { window.close() }
        // Limits of 20 to 80, -120 to -30 and none.
        for (index, joint, text, position, shown) in [(0, "lid", "50", 50.0, "50"), (0, "lid", "79.99999°", 79.99999, "80"),
                                                       (1, "tray", "-90", -90, "-90"), (1, "tray", " -30.0625 mm", -30.0625, "-30.06"),
                                                       (2, "knob", "12.3456789", 12.3456789, "12.35"), (2, "knob", "-1,234.5", -1_234.5, "-1,234.5")] {
            let before = window.positions
            try await window.click(index)
            try window.selectAll()
            var typed = ""
            for character in text {
                try await window.type(String(character))
                typed.append(character)
                XCTAssertEqual(window.fields[index].stringValue, typed)
                XCTAssertEqual(window.positions, before, "Typed \(typed) of \(text)")
                XCTAssertNil(window.state.assemblyMotionError, "Typed \(typed) of \(text)")
            }
            try await window.press(.returnKey)
            XCTAssertEqual(window.positions, before.merging([joint: position]) { $1 })
            XCTAssertEqual(window.state.revisions[0].jointPositions, window.positions)
            XCTAssertEqual(window.fields[index].stringValue, shown)
            XCTAssertNotNil(window.fields[index].currentEditor(), "Return leaves the field focused.")
            XCTAssertNil(window.state.assemblyMotionError)
        }
    }

    @MainActor
    func testEveryWayOutOfAFieldAppliesWhatIsTyped() async throws {
        let window = try await MotionWindow()
        defer { window.close() }
        let field = window.fields[0].convert(window.fields[0].bounds, to: nil)
        let viewport = try XCTUnwrap(window.state.viewportView)
        let ways: [(String, () async throws -> Void)] = [
            ("Return", { try await window.press(.returnKey) }),
            ("Tab", { try await window.press(.tab) }),
            ("the next field", { try await window.click(1) }),
            ("the pane beside the field", { try await window.click(at: NSPoint(x: field.minX - 60, y: field.midY)) }),
            ("the viewport", { try await window.click(at: viewport.convert(NSPoint(x: 270, y: 200), to: nil)) }),
            ("another window", {
                NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window.window)
                try await window.settle()
            })]
        for (index, (way, leave)) in ways.enumerated() {
            let position = 50.125 + Double(index)
            try await window.type("\(position)", over: 0)
            XCTAssertNotEqual(window.positions["lid"], position)
            try await leave()
            XCTAssertEqual(window.positions["lid"], position, way)
            XCTAssertNil(window.state.assemblyMotionError, way)
        }
        // Straight from one field to the next, typing in each.
        try await window.type("60", over: 0)
        try await window.press(.tab)
        try await window.type("-70")
        XCTAssertEqual(window.positions["lid"], 60)
        try await window.press(.tab)
        try await window.type("80")
        try await window.press(.returnKey)
        XCTAssertEqual(window.positions, ["lid": 60, "tray": -70, "knob": 80])
    }

    @MainActor
    func testAFieldLeftAsItWasChangesNothing() async throws {
        let window = try await MotionWindow()
        defer { window.close() }
        let state = window.state
        try await window.wait("the design is saved") { state.projectURL != nil && !state.hasUnsavedChanges }
        let file = try XCTUnwrap(state.projectURL)
        func contents() throws -> [String: Data] {
            let names = try FileManager.default.subpathsOfDirectory(atPath: file.path)
            return Dictionary(uniqueKeysWithValues: names.compactMap { name in
                (try? Data(contentsOf: file.appendingPathComponent(name))).map { (name, $0) }
            })
        }
        let saved = try contents()
        XCTAssertFalse(saved.isEmpty)
        func assertUnchanged(_ action: String, line: UInt = #line) {
            XCTAssertEqual(window.positions, MotionWindow.saved, action, line: line)
            XCTAssertEqual(state.revisions[0].jointPositions, MotionWindow.saved, action, line: line)
            XCTAssertEqual(window.fields.map(\.stringValue), ["41.23", "-60.99", "12.35"], action, line: line)
            XCTAssertNil(state.assemblyMotionError, action, line: line)
            XCTAssertFalse(state.hasUnsavedChanges, action, line: line)
        }
        for index in 0..<3 {
            try await window.click(index)
            assertUnchanged("Clicked field \(index)")
        }
        try await window.press(.returnKey)
        assertUnchanged("Pressed Return")
        try await window.press(.tab)
        assertUnchanged("Pressed Tab")
        XCTAssertFalse(window.window.undoManager?.canUndo ?? false)

        try await window.type("50", over: 0)
        try await window.press(.escape)
        assertUnchanged("Pressed Escape")
        XCTAssertNotNil(window.fields[0].currentEditor())
        try await window.click(1)
        assertUnchanged("Left after Escape")

        try await window.type("41.23", over: 0)
        try await window.press(.returnKey)
        assertUnchanged("Typed the number shown")

        // SwiftUI does not hear of undone typing.
        try await window.type("50", over: 0)
        let undo = try XCTUnwrap(window.window.firstResponder?.undoManager)
        undo.undo()
        XCTAssertEqual(window.fields[0].stringValue, "41.23")
        try await window.press(.returnKey)
        assertUnchanged("Undid the typing")
        XCTAssertEqual(try contents(), saved)

        try await window.type("50", over: 0)
        undo.undo(); undo.redo()
        XCTAssertEqual(window.fields[0].stringValue, "50")
        try await window.press(.tab)
        XCTAssertEqual(window.positions["lid"], 50)
    }

    @MainActor
    func testUndoingTypingThatWasAppliedMovesTheJointToTheTextShown() async throws {
        let window = try await MotionWindow()
        defer { window.close() }
        let pane = window.fields[0].convert(window.fields[0].bounds, to: nil)
        // The field keeps the focus and its typing after a click beside it.
        try await window.type("50", over: 0)
        try await window.click(at: NSPoint(x: pane.minX - 60, y: pane.midY))
        XCTAssertEqual(window.positions["lid"], 50)
        XCTAssertNotNil(window.fields[0].currentEditor())
        let undo = try XCTUnwrap(window.window.firstResponder?.undoManager)
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        XCTAssertEqual(window.fields[0].stringValue, "41.23")
        try await window.press(.tab)
        XCTAssertEqual(window.fields[0].stringValue, "41.23")
        XCTAssertEqual(window.positions["lid"], 41.23)
    }

    /// Pixels inside the drawn field, at either scale and in either appearance.
    @MainActor
    func testTheFieldDrawsTheTypedPosition() async throws {
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let window = try await MotionWindow(appearance: appearance)
            defer { window.close() }
            let unedited = try window.pixels(0)
            window.state.setJointPosition("lid", to: 50)
            try await window.settle()
            let fifty = try window.pixels(0)
            window.state.setJointPosition("lid", to: MotionWindow.saved["lid"]!)
            try await window.settle()
            XCTAssertEqual(try window.pixels(0), unedited)
            XCTAssertLessThan(MotionWindow.textEnd(fifty), MotionWindow.textEnd(unedited) - 4, "The shorter number must be told apart.")

            // The insertion point stands right after the typed text.
            try await window.type("50", over: 0)
            XCTAssertLessThan(MotionWindow.textEnd(try window.pixels(0)), MotionWindow.textEnd(unedited) - 4)
            try await window.press(.tab)
            XCTAssertEqual(try window.pixels(0), fifty)

            // A click in and out draws the same again.
            try await window.click(0)
            try await window.click(1)
            XCTAssertEqual(try window.pixels(0), fifty)
        }
    }

    @MainActor
    func testTextThatIsNoReachablePositionGivesTheShownOneBack() async throws {
        let window = try await MotionWindow()
        defer { window.close() }
        for text in ["", "-", "abc", "5o", "1.2.3", "1,5", "nan", "inf"] {
            for finish in [MotionWindow.Key.returnKey, .tab] {
                try await window.type(text, over: 0)
                try await window.press(finish)
                XCTAssertEqual(window.fields[0].stringValue, "41.23", text)
                XCTAssertEqual(window.positions, MotionWindow.saved, text)
                XCTAssertNil(window.state.assemblyMotionError, text)
            }
        }
        for text in ["5", "19.99", "80.001", "-50", "1e12"] {
            try await window.type(text, over: 0)
            XCTAssertNil(window.state.assemblyMotionError, text)
            try await window.press(.returnKey)
            XCTAssertNotNil(window.state.assemblyMotionError, text)
            XCTAssertEqual(window.fields[0].stringValue, "41.23", text)
            XCTAssertEqual(window.positions, MotionWindow.saved, text)
            // The next position that fits clears the message.
            try await window.type("41.23456", over: 0)
            try await window.press(.returnKey)
            XCTAssertNil(window.state.assemblyMotionError, text)
        }
        try await window.type("10", over: 0)
        try await window.press(.returnKey)
        XCTAssertEqual(window.state.assemblyMotionError, "The position of Lid is outside its motion limits.")
    }

    @MainActor
    func testNumbersAreTypedInTheUsersNotation() async throws {
        let window = try await MotionWindow(locale: Locale(identifier: "de_DE"))
        defer { window.close() }
        XCTAssertEqual(window.fields.map(\.stringValue), ["41,23", "-60,99", "12,35"])
        for (text, position, shown) in [("52,25", 52.25, "52,25"), ("53.5", 53.5, "53,5"), ("54", 54, "54")] {
            try await window.type(text, over: 0)
            try await window.press(.returnKey)
            XCTAssertEqual(window.positions["lid"], position)
            XCTAssertEqual(window.fields[0].stringValue, shown)
        }
        try await window.click(1)
        try await window.click(2)
        XCTAssertEqual(window.positions["tray"], MotionWindow.saved["tray"])
        XCTAssertNil(window.state.assemblyMotionError)
    }

    @MainActor
    func testMovingTheJointAnotherWayReplacesWhatIsTyped() async throws {
        let window = try await MotionWindow()
        defer { window.close() }
        let state = window.state, viewport = try XCTUnwrap(state.viewportView)
        for typed in ["", "50"] {
            // The slider below the field, whose knob is 12 points wide.
            try await window.click(0)
            if !typed.isEmpty { try window.selectAll(); try await window.type(typed) }
            let track = try window.slider(below: 0)
            let at = (try XCTUnwrap(window.positions["lid"]) - 20) / 60
            func point(_ fraction: Double) -> NSPoint { NSPoint(x: track.minX + 6 + (track.width - 12) * fraction, y: track.midY) }
            try window.drag(from: point(at), to: [point(0.4), point(1.5)])
            try await window.settle()
            XCTAssertEqual(window.positions["lid"], 80, "Typed \(typed)")
            XCTAssertEqual(window.fields[0].stringValue, "80")
            try await window.click(1)
            XCTAssertEqual(window.positions["lid"], 80, "Leaving the field must not bring the typed text back.")

            // Command-dragging the part itself, a quarter turn from X to Y.
            state.setJointPosition("lid", to: 20)
            try await window.settle()
            try await window.click(0)
            if !typed.isEmpty { try window.selectAll(); try await window.type(typed) }
            let typedAngle = Double(typed) ?? 20
            func lid(_ degrees: Double) -> NSPoint {
                let angle = degrees * .pi / 180
                let place = viewport.projectPoint(SCNVector3(30 * cos(angle), 30 * sin(angle), 0))
                return viewport.convert(NSPoint(x: CGFloat(place.x), y: CGFloat(place.y)), to: nil)
            }
            try window.drag(from: lid(20), to: [lid(30), lid(65)], modifiers: .command)
            try await window.settle()
            XCTAssertEqual(try XCTUnwrap(window.positions["lid"]), 65, accuracy: 0.5, "From \(typedAngle)")
            XCTAssertEqual(state.revisions[0].jointPositions, window.positions)
            let dragged = window.positions
            XCTAssertEqual(window.fields[0].stringValue, try XCTUnwrap(dragged["lid"]).formatted(.number.precision(.fractionLength(0...2))))
            try await window.click(1)
            XCTAssertEqual(window.positions, dragged)
            XCTAssertNil(state.assemblyMotionError)
            state.setJointPosition("lid", to: MotionWindow.saved["lid"]!)
            try await window.settle()
        }
    }

    @MainActor
    func testDraggingAnotherPartKeepsWhatIsTyped() async throws {
        let window = try await MotionWindow()
        defer { window.close() }
        let viewport = try XCTUnwrap(window.state.viewportView)
        window.state.setJointPosition("lid", to: 20)
        try await window.settle()
        try await window.type("-70.5", over: 1)
        func lid(_ degrees: Double) -> NSPoint {
            let place = viewport.projectPoint(SCNVector3(30 * cos(degrees * .pi / 180), 30 * sin(degrees * .pi / 180), 0))
            return viewport.convert(NSPoint(x: CGFloat(place.x), y: CGFloat(place.y)), to: nil)
        }
        try window.drag(from: lid(20), to: [lid(30), lid(65)], modifiers: .command)
        try await window.settle()
        XCTAssertEqual(try XCTUnwrap(window.positions["lid"]), 65, accuracy: 0.5)
        XCTAssertEqual(window.positions["tray"], -70.5)
        XCTAssertEqual(window.positions["knob"], MotionWindow.saved["knob"])
        XCTAssertEqual(window.state.revisions[0].jointPositions, window.positions)
    }

    @MainActor
    func testTypedTextStaysWithItsVersionAndDesign() async throws {
        let window = try await MotionWindow()
        defer { window.close() }
        let state = window.state, second = state.revisions[1].jointPositions
        try await window.type("50", over: 0)
        state.selectRevision(state.revisions[1].id)
        try await window.wait("the second version shows") { window.fields.first?.stringValue == "30" && !state.isSolvingAssembly }
        try await window.click(1)
        try await window.press(.tab)
        XCTAssertEqual(window.positions, second)
        XCTAssertEqual(state.revisions.map(\.jointPositions), [MotionWindow.saved, second])
        XCTAssertNil(state.assemblyMotionError)

        try await window.type("55", over: 0)
        state.newProject()
        XCTAssertNil(state.jointPositionEdit)
        try await window.settle()
        XCTAssertTrue(state.revisions.isEmpty)
    }

    @MainActor
    func testSavingWhileTypingLeavesTheTextAlone() async throws {
        let window = try await MotionWindow()
        defer { window.close() }
        try await window.type("5", over: 0)
        try await window.state.flushExternalAgentCommit()
        try await window.settle()
        XCTAssertEqual(window.positions, MotionWindow.saved)
        XCTAssertNil(window.state.assemblyMotionError)
        XCTAssertEqual(window.fields[0].stringValue, "5")
        try await window.type("0")
        try await window.press(.returnKey)
        XCTAssertEqual(window.positions["lid"], 50)
    }

    @MainActor
    func testQuittingAppliesWhatIsTyped() async throws {
        let window = try await MotionWindow()
        defer { window.close() }
        try await window.type("50", over: 0)
        await window.state.prepareToQuit()
        let saved = try ProjectStore.read(from: XCTUnwrap(window.state.projectURL))
        XCTAssertEqual(saved.revisions[0].jointPositions, MotionWindow.saved.merging(["lid": 50]) { $1 })
    }
}

/// The test application is never active, so its windows are not key by
/// themselves. The window keeps its size on a smaller screen.
private final class KeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// A design window with three joints, each saved between two decimals.
@MainActor
final class MotionWindow {
    enum Key { case returnKey, tab, escape, delete }

    let state: AppState
    let window: NSWindow
    let host: NSView
    let directory: URL
    static let saved = ["lid": 41.23456, "tray": -60.98765, "knob": 12.34567]
    static let joints = [AssemblyJoint(id: "lid", name: "Lid", type: .revolute, parent: "a", child: "b", position: 30, limits: [20, 80]),
                         AssemblyJoint(id: "tray", name: "Tray", type: .slider, parent: "a", child: "c", position: -40, limits: [-120, -30]),
                         AssemblyJoint(id: "knob", name: "Knob", type: .revolute, parent: "k", child: "d")]

    init(width: CGFloat = 1_280, locale: Locale = Locale(identifier: "en_US"), appearance: NSAppearance.Name = .darkAqua) async throws {
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required to type into the design window.") }
        TestScreen.hold()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-motion-field-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory),
                         thumbnailRenderer: { _, _ in throw CancellationError() }, defaults: TestPreferences(codex: "/missing/codex").defaults)
        state.newProjectWithSubmittedRequest()
        state.revisions = try (0..<2).map { try Self.revision($0) }
        state.selectedRevisionID = state.revisions[0].id
        XCTAssertTrue(state.loadStoredRevision())
        state.setPartsPaneFraction(0.4)
        let hosting = NSHostingView(rootView: WorkspaceView(state: state).preferredColorScheme(.dark).tint(Palette.accent)
            .environment(\.locale, locale))
        hosting.sizingOptions = []
        host = hosting
        window = KeyWindow(contentRect: NSRect(x: 60, y: 60, width: width, height: 900),
                          styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try await wait("the window shows the design") {
            fields.count == 3 && state.viewportView?.hasRenderableGeometry == true && !state.isSolvingAssembly
        }
        // The title bar's height reaches the panes after they first appear.
        var place = NSRect.null, since = ContinuousClock.now
        try await wait("the panes stay in place") {
            let now = fields[0].convert(fields[0].bounds, to: nil)
            if now != place { place = now; since = .now }
            return since.duration(to: .now) > .milliseconds(150)
        }
    }

    func close() {
        window.orderOut(nil); window.contentView = nil; window.close()
        state.cancel()
        try? FileManager.default.removeItem(at: directory)
    }

    var positions: [String: Double] { state.assemblyPose?.positions ?? [:] }

    /// The three fields from top to bottom.
    var fields: [NSTextField] {
        host.layoutSubtreeIfNeeded()
        func y(_ view: NSView) -> CGFloat { view.convert(view.bounds, to: nil).maxY }
        return descendants(host).compactMap { $0 as? NSTextField }
            .filter { $0.isEditable && !$0.isHiddenOrHasHiddenAncestor && (50...80).contains($0.frame.width) }
            .sorted { y($0) > y($1) }
    }

    func click(_ index: Int) async throws { try await click(fields[index]) }

    func click(_ view: NSView) async throws { try await click(at: view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)) }

    func click(at point: NSPoint, modifiers: NSEvent.ModifierFlags = []) async throws {
        try drag(from: point, to: [], modifiers: modifiers)
        try await settle()
    }

    /// Views that track the mouse themselves take the later events from the queue.
    func drag(from start: NSPoint, to points: [NSPoint], modifiers: NSEvent.ModifierFlags = []) throws {
        func event(_ type: NSEvent.EventType, _ point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
        }
        window.makeKey()
        let down = try event(.leftMouseDown, start)
        let later = try points.map { try event(.leftMouseDragged, $0) } + [event(.leftMouseUp, points.last ?? start)]
        for event in later { NSApplication.shared.postEvent(event, atStart: false) }
        NSApplication.shared.sendEvent(down)
        while let event = NSApplication.shared.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: Date(), inMode: .default, dequeue: true) {
            NSApplication.shared.sendEvent(event)
        }
    }

    func selectAll() throws { try XCTUnwrap(window.firstResponder as? NSTextView).selectAll(nil) }

    func type(_ text: String) async throws {
        for character in text { try await key(String(character), code: 0) }
    }

    /// Replaces a field's whole text without finishing.
    func type(_ text: String, over index: Int) async throws {
        try await click(index)
        try selectAll()
        if text.isEmpty { try await press(.delete) } else { try await type(text) }
        XCTAssertEqual(fields[index].stringValue, text)
    }

    /// The rendered slider under a field, in window coordinates.
    func slider(below index: Int) throws -> NSRect {
        let field = fields[index].convert(fields[index].bounds, to: nil)
        return try XCTUnwrap(descendants(host).map { $0.convert($0.bounds, to: nil) }.first {
            $0.width > 100 && $0.width < 345 && $0.height < 30 && $0.midY < field.minY && $0.midY > field.minY - 20
        }, "The joint's slider must be rendered below its field.")
    }

    func press(_ key: Key) async throws {
        switch key {
        case .returnKey: try await self.key("\r", code: 36)
        case .tab: try await self.key("\t", code: 48)
        case .escape: try await self.key("\u{1b}", code: 53)
        case .delete: try await self.key("\u{7f}", code: 51)
        }
    }

    func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) async throws {
        window.makeKey()
        NSApplication.shared.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
        try await settle()
    }

    func settle() async throws {
        try await Task.sleep(for: .milliseconds(40))
        try await wait("the joints settle") { !state.isSolvingAssembly }
    }

    func wait(_ what: String, until predicate: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while try !predicate() {
            guard ContinuousClock.now < deadline else { throw LADError.message("Timed out waiting until \(what).") }
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// The red, green and blue pixels a field draws within its border, by row.
    func pixels(_ index: Int) throws -> [[[Int]]] {
        let field = fields[index]
        window.displayIfNeeded()
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let scale = CGFloat(image.pixelsWide) / host.bounds.width
        let area = field.convert(field.bounds, to: host).insetBy(dx: 4, dy: 4)
        return try (Int((area.minY * scale).rounded())..<Int((area.maxY * scale).rounded())).map { y in
            try (Int((area.minX * scale).rounded())..<Int((area.maxX * scale).rounded())).map { x in
                let color = try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                return [color.redComponent, color.greenComponent, color.blueComponent].map { Int(($0 * 255).rounded()) }
            }
        }
    }

    /// The last pixel column that differs from the field's empty right end.
    static func textEnd(_ pixels: [[[Int]]]) -> Int {
        pixels.compactMap { row in
            row.lastIndex { pixel in zip(pixel, row[row.count - 1]).contains { abs($0 - $1) > 40 } }
        }.max() ?? -1
    }

    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    /// Four square plates side by side: the base and one for each joint.
    private static func revision(_ index: Int) throws -> ProjectRevision {
        let ids = ["base", "lid", "tray", "knob"]
        let parts = ids.enumerated().map { PartNode(id: $1, name: $1.capitalized, solidIndices: [$0]) }
        var corners = [[Double]](), triangles = [[Int]](), edges = [[Double]]()
        for solid in ids.indices {
            let x = Double(solid) * 30, first = corners.count
            corners += [[x - 10, -10, 0], [x + 10, -10, 0], [x + 10, 10, 0], [x - 10, 10, 0]]
            triangles += [[first, first + 1, first + 2], [first, first + 2, first + 3]]
            edges.append([x - 10, -10, 0, x + 10, -10, 0])
        }
        var preview = PreviewMesh(vertices: corners, triangles: triangles, edges: edges, bounds: [-10, -10, 0, 100, 10, 0], volume: 4, area: 1_600,
            solids: 4, faces: 4, buildSeconds: 0, threads: 1, stepPath: "/tmp/motion-field-\(index)", triangleSolids: ids.indices.flatMap { [$0, $0] },
            edgeSolids: Array(ids.indices))
        preview.topology = CADTopology(vertices: [], edges: [], faces: ids.indices.map {
            CADFace(id: .init(kind: .face, solidIndex: $0, localIndex: 0), type: "PLANE", area: 400, center: [Double($0) * 30, 0, 0])
        }, parts: [])
        preview.triangleFaces = ids.indices.flatMap { [$0, $0] }
        preview.parts = parts
        let motion = AssemblyMotion(grounded: ["base"], connectors: [
            .init(id: "a", part: "base", origin: [0, 0, 0]), .init(id: "b", part: "lid", origin: [0, 0, 0]),
            .init(id: "c", part: "tray", origin: [0, 0, 0]), .init(id: "k", part: "base", origin: [90, 0, 0]),
            .init(id: "d", part: "knob", origin: [90, 0, 0])], joints: joints)
        preview.assemblyMotion = motion
        preview.assemblyPose = try motion.solve(parts: parts, positions: index == 0 ? saved : [:])
        return ProjectRevision(model: ModelSpec(title: "Moving box \(index + 1)", summary: "Three joints", units: "mm",
                                                script: "result = cq.Workplane('XY').box(\(index + 1), 1, 1)\n"),
                               preview: preview, parts: parts, jointPositions: preview.assemblyPose?.positions)
    }
}
