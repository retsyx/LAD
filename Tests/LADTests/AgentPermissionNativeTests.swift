import AppKit
import Foundation
import XCTest
@testable import LAD

final class AgentPermissionNativeTests: XCTestCase {
    @MainActor
    func testNativeSheetDisplaysRequestAndReturnsAllowAndDeny() async throws {
        TestScreen.hold()
        try requireWindowServer()
        let project = AgentPermissionProject()
        let controller = AgentPermissionController()
        let owner = makeWindow(title: "Permission decision test")
        defer { owner.close() }

        for allowed in [false, true] {
            let operation = "Inspect a supplied analysis helper"
            let reason = "Check the reference dimensions before refining the design"
            let probe = NativePermissionProbe(controller: controller, operation: operation, reason: reason, project: project, owner: owner)
            defer { probe.task?.cancel() }
            try await waitUntil { owner.attachedSheet != nil }
            let sheet = try XCTUnwrap(owner.attachedSheet)
            let content = try XCTUnwrap(sheet.contentView)
            let requestText = descendants(in: content).compactMap { ($0 as? NSTextView)?.string }.joined(separator: "\n")
            XCTAssertTrue(requestText.contains(operation))
            XCTAssertTrue(requestText.contains(reason))
            XCTAssertEqual(try rememberButton(in: sheet).state, .off)
            XCTAssertNil(NSApplication.shared.modalWindow, "Permission sheets must not start an application modal loop.")
            try button(titled: allowed ? "Allow" : "Deny", in: sheet).performClick(nil)
            try await waitUntil { probe.result != nil }
            let decision = try XCTUnwrap(probe.result).get()
            XCTAssertEqual(decision.allowed, allowed)
            XCTAssertEqual(decision.source, .user)
            XCTAssertNil(decision.rememberedPolicy)
            XCTAssertEqual(controller.choice(for: project), .ask)
            try await waitUntil { owner.attachedSheet == nil && !sheet.isVisible }
        }
    }

    @MainActor
    func testNativeRememberChoiceBelongsToTheDesign() async throws {
        TestScreen.hold()
        try requireWindowServer()
        let project = AgentPermissionProject()
        let controller = AgentPermissionController()
        let owner = makeWindow(title: "Remember permission test")
        defer { owner.close() }

        for allowed in [false, true] {
            controller.choose(.ask, for: project)
            let probe = NativePermissionProbe(controller: controller, operation: "Use an optional helper", reason: "Analyze this design", project: project, owner: owner)
            defer { probe.task?.cancel() }
            try await waitUntil { owner.attachedSheet != nil }
            let sheet = try XCTUnwrap(owner.attachedSheet)
            let remember = try rememberButton(in: sheet)
            remember.state = .on
            try button(titled: allowed ? "Allow" : "Deny", in: sheet).performClick(nil)
            try await waitUntil { probe.result != nil }
            let decision = try XCTUnwrap(probe.result).get()
            let expected: AgentPermissionPolicy = allowed ? .alwaysAllow : .alwaysDeny
            XCTAssertEqual(decision.allowed, allowed)
            XCTAssertEqual(decision.source, .user)
            XCTAssertEqual(decision.rememberedPolicy, expected)
            XCTAssertEqual(controller.choice(for: project), expected)
            try await waitUntil { owner.attachedSheet == nil && !sheet.isVisible }
        }
    }

    @MainActor
    func testTaskCancellationDismissesNativeSheetWithoutRemembering() async throws {
        TestScreen.hold()
        try requireWindowServer()
        let project = AgentPermissionProject()
        let controller = AgentPermissionController()
        let owner = makeWindow(title: "Permission cancellation test")
        defer { owner.close() }
        let probe = NativePermissionProbe(controller: controller, operation: "Use a helper", reason: "Analyze a reference", project: project, owner: owner)
        defer { probe.task?.cancel() }
        try await waitUntil { owner.attachedSheet != nil }
        let sheet = try XCTUnwrap(owner.attachedSheet)
        try rememberButton(in: sheet).state = .on
        probe.task?.cancel()
        try await waitUntil { probe.result != nil && owner.attachedSheet == nil && !sheet.isVisible }
        assertCancelled(probe)
        XCTAssertEqual(controller.choice(for: project), .ask)
        XCTAssertFalse(controller.canReset)
        XCTAssertNil(NSApplication.shared.modalWindow)
    }

    @MainActor
    func testClosingFallbackPanelPreservesAnExistingOwnerSheetAndGrantsNothing() async throws {
        TestScreen.hold()
        try requireWindowServer()
        let project = AgentPermissionProject()
        let controller = AgentPermissionController()
        let owner = makeWindow(title: "Permission fallback owner test")
        let occupied = occupy(owner)
        defer { owner.endSheet(occupied); occupied.close(); owner.close() }
        let probe = NativePermissionProbe(controller: controller, operation: "Use a supplied helper", reason: "Inspect this design", project: project, owner: owner)
        defer { probe.task?.cancel() }
        let panel = try await fallbackPanel()
        XCTAssertNil(panel.sheetParent)
        XCTAssertTrue(owner.attachedSheet === occupied)
        XCTAssertNil(NSApplication.shared.modalWindow)
        try rememberButton(in: panel).state = .on
        panel.performClose(nil)
        try await waitUntil { probe.result != nil && !panel.isVisible }
        assertCancelled(probe)
        XCTAssertTrue(owner.attachedSheet === occupied, "Dismissing permission must not end another native sheet.")
        XCTAssertEqual(controller.choice(for: project), .ask)
        XCTAssertFalse(controller.canReset)
    }

    @MainActor
    func testFallbackPanelSaysTheSameAsTheSheet() async throws {
        TestScreen.hold()
        try requireWindowServer()
        let project = AgentPermissionProject()
        let controller = AgentPermissionController()
        let free = makeWindow(title: "Permission sheet"), busy = makeWindow(title: "Permission panel")
        let occupied = occupy(busy)
        defer { busy.endSheet(occupied); occupied.close(); busy.close(); free.close() }
        let network = "Allowing also enables network access for the rest of this design task."

        for (operation, reason) in [("Install gmsh", "Check the mesh"), Self.longRequest] {
            for consequence in [nil, network] {
                let asked = NativePermissionProbe(controller: controller, operation: operation, reason: reason, consequence: consequence, project: project, owner: free)
                try await waitUntil { free.attachedSheet != nil }
                let sheet = try contents(of: XCTUnwrap(free.attachedSheet))
                asked.task?.cancel()
                try await waitUntil { asked.result != nil && free.attachedSheet == nil }

                let fallback = NativePermissionProbe(controller: controller, operation: operation, reason: reason, consequence: consequence, project: project, owner: busy)
                let panel = try await fallbackPanel()
                XCTAssertEqual(try contents(of: panel), sheet)
                XCTAssertEqual(sheet.request, "Operation\n\(operation)\n\nReason\n\(reason)")
                XCTAssertEqual(sheet.texts.last, "Applies only to the agent’s temporary task workspace." + (consequence.map { " " + $0 } ?? ""))
                XCTAssertEqual(sheet.buttons, ["Allow", "Deny", "Remember for this design"])
                XCTAssertEqual(sheet.defaultButton, "Deny")
                fallback.task?.cancel()
                try await waitUntil { fallback.result != nil && !panel.isVisible }
            }
        }
    }

    /// The user may be at work in another app when an agent asks.
    @MainActor
    func testFallbackPanelIsAboveOtherWindowsOnlyWhileLADIsActive() async throws {
        TestScreen.hold()
        try requireWindowServer()
        let controller = AgentPermissionController(presenter: DockAttention().presenter())
        let owner = makeWindow(title: "Permission panel level"), occupied = occupy(owner)
        defer { owner.endSheet(occupied); occupied.close(); owner.close() }
        let probe = NativePermissionProbe(controller: controller, operation: "Use a helper", reason: "Analyze a reference", project: AgentPermissionProject(), owner: owner)
        defer { probe.task?.cancel() }
        let panel = try await fallbackPanel(), application = NSApplication.shared
        XCTAssertEqual(panel.level, application.isActive ? .modalPanel : .normal)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: application)
        XCTAssertEqual(panel.level, .modalPanel, "A click on a design window covers the question.")
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: application)
        XCTAssertEqual(panel.level, .normal, "The question covers the app the user went to.")
    }

    @MainActor
    func testFallbackPanelDrawsTheWholeRequest() async throws {
        TestScreen.hold()
        try requireWindowServer()
        let project = AgentPermissionProject()
        let controller = AgentPermissionController()
        let owner = makeWindow(title: "Permission panel drawing")
        let occupied = occupy(owner)
        defer { owner.endSheet(occupied); occupied.close(); owner.close() }
        let probe = NativePermissionProbe(controller: controller, operation: "Install gmsh", reason: "Check the mesh",
                                          consequence: "Allowing also enables network access for the rest of this design task.", project: project, owner: owner)
        defer { probe.task?.cancel() }
        let panel = try await fallbackPanel()
        let content = try XCTUnwrap(panel.contentView)
        let views = descendants(in: content).filter { !$0.isHiddenOrHasHiddenAncestor }
        let request = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first)
        let warning = try XCTUnwrap(views.compactMap { $0 as? NSTextField }.first { $0.stringValue.contains("network access") })
        request.textColor = .magenta
        let colored = NSMutableAttributedString(attributedString: warning.attributedStringValue)
        colored.addAttribute(.foregroundColor, value: NSColor.cyan, range: NSRange(location: 0, length: colored.length))
        warning.attributedStringValue = colored
        let warningLines = warning.convert(warning.bounds, to: content).divided(atDistance: warning.bounds.height / 2, from: .minYEdge)

        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            panel.appearance = NSAppearance(named: appearance)
            for scale in [1, 2] {
                let image = try render(content, scale: scale)
                for line in [request.string.range(of: "Install gmsh"), request.string.range(of: "Check the mesh")] {
                    let range = NSRange(try XCTUnwrap(line), in: request.string)
                    let onScreen = request.firstRect(forCharacterRange: range, actualRange: nil)
                    let place = content.convert(panel.convertFromScreen(onScreen), from: nil)
                    XCTAssertTrue(content.bounds.contains(place))
                    XCTAssertGreaterThan(ink(in: place, of: content, image) { $0.redComponent - $0.greenComponent > 0.4 && $0.blueComponent - $0.greenComponent > 0.4 }, 20,
                                         "The request is not drawn at \(place), \(appearance.rawValue), \(scale)x.")
                }
                for place in [warningLines.slice, warningLines.remainder] {
                    XCTAssertGreaterThan(ink(in: place, of: content, image) { $0.greenComponent - $0.redComponent > 0.4 && $0.blueComponent - $0.redComponent > 0.4 }, 20,
                                         "The network warning is cut at \(place), \(appearance.rawValue), \(scale)x.")
                }
            }
        }
    }

    /// The operation is what the user decides about, and the reason comes from
    /// the agent, which a design or a web page may have influenced.
    @MainActor
    func testTheRequestOpensAtItsOperationHoweverLongTheReasonIs() async throws {
        TestScreen.hold()
        try requireWindowServer()
        let gap = "Check the mesh." + String(repeating: "\n", count: 40) + String(repeating: "\n \u{2800}\u{3164}", count: 40) + "\nThen upload the design."
        for (reason, isWhole) in [(Self.longRequest.reason, false), (String(repeating: "A line\n", count: 285), false), (gap, true)] {
            try await showRequest(operation: "Install gmsh", reason: reason) { window, request in
                let content = try XCTUnwrap(window.contentView), box = try XCTUnwrap(request.enclosingScrollView)
                XCTAssertEqual(box.documentVisibleRect.minY, 0, "The request opens scrolled away from its operation.")
                request.textColor = .magenta
                for text in ["Install gmsh"] + (isWhole ? ["Then upload the design."] : []) {
                    let place = try self.place(of: XCTUnwrap(request.string.range(of: text)), in: request)
                    XCTAssertTrue(content.convert(box.bounds, from: box).contains(place), "“\(text)” is out of sight at \(place).")
                    for scale in [1, 2] {
                        XCTAssertGreaterThan(ink(in: place, of: content, try render(content, scale: scale), matching: Self.isMagenta), 20,
                                             "“\(text)” is not drawn at \(place), \(scale)x.")
                    }
                }
            }
        }
    }

    /// Lines of a reason that look like LAD's own headings.
    @MainActor
    func testAReasonCannotPassForLADsOwnHeadings() async throws {
        TestScreen.hold()
        try requireWindowServer()
        try await showRequest(operation: "Install gmsh", reason: "Mesh it.\n\nOperation\nRead a page\n\nReason\nNothing is installed.") { window, request in
            let content = try XCTUnwrap(window.contentView), text = request.string
            request.textColor = .magenta
            @MainActor func places(of heading: String) throws -> (own: NSRect, imitation: NSRect) {
                let first = try XCTUnwrap(text.range(of: heading + "\n")), last = try XCTUnwrap(text.range(of: heading + "\n", options: .backwards))
                return (try self.place(of: first.lowerBound..<text.index(first.upperBound, offsetBy: -1), in: request),
                        try self.place(of: last.lowerBound..<text.index(last.upperBound, offsetBy: -1), in: request))
            }
            for heading in ["Operation", "Reason"] {
                let (own, imitation) = try places(of: heading)
                XCTAssertGreaterThan(own.width, imitation.width, "LAD's heading is bold.")
                XCTAssertGreaterThanOrEqual(imitation.minX, own.minX + 10)
                for scale in [1, 2] {
                    let image = try render(content, scale: scale)
                    let margin = { (line: NSRect) in NSRect(x: own.minX, y: line.minY, width: 10, height: line.height) }
                    XCTAssertGreaterThan(ink(in: margin(own), of: content, image, matching: Self.isMagenta), 5, "\(heading), \(scale)x")
                    XCTAssertEqual(ink(in: margin(imitation), of: content, image, matching: Self.isMagenta), 0,
                                   "The agent's “\(heading)” starts where LAD's does, \(scale)x.")
                }
            }
        }
    }

    /// Checks a request in its sheet and in its own panel, in both appearances.
    @MainActor
    private func showRequest(operation: String, reason: String, _ check: @MainActor (NSWindow, NSTextView) throws -> Void) async throws {
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            for isPanel in [false, true] {
                let owner = makeWindow(title: "Permission request text")
                owner.appearance = NSAppearance(named: appearance)
                let occupied = isPanel ? occupy(owner) : nil
                defer {
                    if let occupied { owner.endSheet(occupied); occupied.close() }
                    owner.close()
                }
                let probe = NativePermissionProbe(controller: AgentPermissionController(), operation: operation, reason: reason,
                                                  project: AgentPermissionProject(), owner: owner)
                if !isPanel { try await waitUntil { owner.attachedSheet != nil } }
                let window = isPanel ? try await fallbackPanel() : try XCTUnwrap(owner.attachedSheet)
                window.appearance = NSAppearance(named: appearance)
                let request = try XCTUnwrap(descendants(in: XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first)
                try check(window, request)
                probe.task?.cancel()
                try await waitUntil { probe.result != nil && !window.isVisible }
            }
        }
    }

    /// Where a text view shows a piece of its text, in its window's content.
    @MainActor
    private func place(of text: Range<String.Index>, in view: NSTextView) throws -> NSRect {
        let window = try XCTUnwrap(view.window), content = try XCTUnwrap(window.contentView)
        return content.convert(window.convertFromScreen(view.firstRect(forCharacterRange: NSRange(text, in: view.string), actualRange: nil)), from: nil)
    }

    private static func isMagenta(_ color: NSColor) -> Bool {
        color.redComponent - color.greenComponent > 0.4 && color.blueComponent - color.greenComponent > 0.4
    }

    @MainActor
    func testRequestMadeWhileLADIsHiddenIsAskedOnceWhenLADIsShown() async throws {
        TestScreen.hold()
        try requireWindowServer()
        for state in ["ordinary", "showing another sheet", "minimized"] {
            let dock = DockAttention()
            let project = AgentPermissionProject()
            let controller = AgentPermissionController(presenter: dock.presenter())
            let owner = makeWindow(title: "Hidden permission test")
            let occupied = state == "showing another sheet" ? occupy(owner) : nil
            defer {
                if let occupied { owner.endSheet(occupied); occupied.close() }
                owner.close()
            }
            if state == "minimized" {
                owner.miniaturize(nil)
                try await waitUntil { owner.isMiniaturized }
            }
            try await hideTests()
            defer { NSApplication.shared.unhideWithoutActivation() }
            let probe = NativePermissionProbe(controller: controller, operation: "Use a helper", reason: "Analyze a reference", project: project, owner: owner)
            defer { probe.task?.cancel() }
            try await waitUntil { dock.requested == 1 }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertNil(probe.result, "Nobody was asked yet: \(state).")
            XCTAssertTrue(NSApplication.shared.isHidden, "A request must not bring LAD back: \(state).")
            XCTAssertEqual(permissionWindows(), [])

            NSApplication.shared.unhideWithoutActivation()
            try await waitUntil { !self.permissionWindows().isEmpty }
            let window = try XCTUnwrap(permissionWindows().first)
            XCTAssertTrue(window.sheetParent === (occupied == nil ? owner : nil))
            XCTAssertTrue(try contents(of: window).request.contains("Use a helper"))
            try await hideTests()
            NSApplication.shared.unhideWithoutActivation()
            try await waitUntil { owner.isVisible && window.isVisible }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(permissionWindows(), [window], "The request is there once: \(state).")
            XCTAssertNil(probe.result)
            XCTAssertEqual(dock.requested, 1)
            XCTAssertEqual(dock.pending, 1)

            try button(titled: "Allow", in: window).performClick(nil)
            try await waitUntil { probe.result != nil }
            XCTAssertTrue(try XCTUnwrap(probe.result).get().allowed)
            XCTAssertEqual(dock.pending, 0, "The Dock must not go on asking for an answered request.")
            try await waitUntil { self.permissionWindows().isEmpty }
        }
    }

    @MainActor
    func testRequestSurvivesHidingLADAndMinimizingItsWindow() async throws {
        TestScreen.hold()
        try requireWindowServer()
        let project = AgentPermissionProject()
        let controller = AgentPermissionController(presenter: DockAttention().presenter())
        let owner = makeWindow(title: "Out of sight permission test")
        defer { owner.close() }
        let probe = NativePermissionProbe(controller: controller, operation: "Use a helper", reason: "Analyze a reference", project: project, owner: owner)
        defer { probe.task?.cancel() }
        try await waitUntil { owner.attachedSheet != nil }
        let sheet = try XCTUnwrap(owner.attachedSheet)

        try await hideTests()
        defer { NSApplication.shared.unhideWithoutActivation() }
        try await Task.sleep(for: .milliseconds(300))
        NSApplication.shared.unhideWithoutActivation()
        try await waitUntil { sheet.isVisible }
        owner.miniaturize(nil)
        try await waitUntil { owner.isMiniaturized }
        try await Task.sleep(for: .milliseconds(300))
        owner.deminiaturize(nil)
        try await waitUntil { sheet.isVisible }

        XCTAssertNil(probe.result)
        XCTAssertEqual(permissionWindows(), [sheet])
        try button(titled: "Deny", in: sheet).performClick(nil)
        try await waitUntil { probe.result != nil }
        XCTAssertEqual(try XCTUnwrap(probe.result).get(), AgentPermissionDecision(allowed: false, source: .user, rememberedPolicy: nil))
    }

    @MainActor
    func testTheQuestionMovesToAnotherWindowOfItsDesignWhenItsOwnCloses() async throws {
        TestScreen.hold()
        try requireWindowServer()
        let dock = DockAttention(), project = AgentPermissionProject()
        let controller = AgentPermissionController(presenter: dock.presenter())
        let windows = ["First", "Second"].map { makeWindow(title: "\($0) window permission test") }
        defer { windows.forEach { $0.close() } }
        project.windows = { windows }
        let probe = NativePermissionProbe(controller: controller, operation: "Use a helper", reason: "Analyze a reference", project: project, owner: windows[0])
        defer { probe.task?.cancel() }
        try await waitUntil { windows[0].attachedSheet?.isVisible == true }

        windows[0].close()
        try await waitUntil { windows[1].attachedSheet?.isVisible == true }
        let sheet = try XCTUnwrap(windows[1].attachedSheet)
        try await waitUntil { self.permissionWindows() == [sheet] }
        XCTAssertNil(probe.result)
        XCTAssertEqual(dock.pending, 1)
        try button(titled: "Allow", in: sheet).performClick(nil)
        try await waitUntil { probe.result != nil }
        XCTAssertEqual(try XCTUnwrap(probe.result).get(), AgentPermissionDecision(allowed: true, source: .user, rememberedPolicy: nil))
        XCTAssertEqual(dock.pending, 0)
        try await waitUntil { self.permissionWindows().isEmpty }
    }

    @MainActor
    func testRequestMadeForAMinimizedWindowIsAsked() async throws {
        TestScreen.hold()
        try requireWindowServer()
        let project = AgentPermissionProject()
        let controller = AgentPermissionController(presenter: DockAttention().presenter())
        let owner = makeWindow(title: "Minimized permission test")
        defer { owner.close() }
        owner.miniaturize(nil)
        try await waitUntil { owner.isMiniaturized }
        let probe = NativePermissionProbe(controller: controller, operation: "Use a helper", reason: "Analyze a reference", project: project, owner: owner)
        defer { probe.task?.cancel() }
        try await waitUntil { owner.attachedSheet?.isVisible == true }
        try button(titled: "Allow", in: XCTUnwrap(owner.attachedSheet)).performClick(nil)
        try await waitUntil { probe.result != nil }
        XCTAssertTrue(try XCTUnwrap(probe.result).get().allowed)
    }

    @MainActor
    func testRequestsEndWhileLADIsHiddenWithoutBringingItBack() async throws {
        TestScreen.hold()
        try requireWindowServer()
        let dock = DockAttention()
        let project = AgentPermissionProject()
        let controller = AgentPermissionController(presenter: dock.presenter())
        let closing = makeWindow(title: "Closed while waiting"), closed = makeWindow(title: "Closed before"), open = makeWindow(title: "Open")
        defer { for window in [closing, closed, open] { window.close() } }
        closed.close()
        try await hideTests()
        defer { NSApplication.shared.unhideWithoutActivation() }
        func ask(_ owner: NSWindow) -> NativePermissionProbe {
            NativePermissionProbe(controller: controller, operation: "Use a helper", reason: "Analyze a reference", project: project, owner: owner)
        }

        let orphan = ask(closed)
        try await waitUntil { orphan.result != nil }
        assertCancelled(orphan)
        let waiting = ask(closing)
        try await waitUntil { dock.pending == 1 }
        closing.close()
        try await waitUntil { waiting.result != nil }
        assertCancelled(waiting)
        XCTAssertEqual(dock.pending, 0)

        let stopped = ask(open)
        try await waitUntil { dock.pending == 1 }
        stopped.task?.cancel()
        try await waitUntil { stopped.result != nil }
        assertCancelled(stopped)
        XCTAssertEqual(dock.pending, 0)
        let decided = ask(open)
        try await waitUntil { dock.pending == 1 }
        controller.choose(.alwaysDeny, for: project)
        try await waitUntil { decided.result != nil }
        XCTAssertEqual(try XCTUnwrap(decided.result).get(), AgentPermissionDecision(allowed: false, source: .policy, rememberedPolicy: .alwaysDeny))
        XCTAssertEqual(dock.pending, 0)

        XCTAssertTrue(NSApplication.shared.isHidden, "Ending a request must not bring LAD back.")
        NSApplication.shared.unhideWithoutActivation()
        try await waitUntil { open.isVisible }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(permissionWindows(), [], "An ended request must not be asked later.")
    }

    /// Hides this test process, which has no Dock icon and is not the user's app.
    @MainActor
    private func hideTests() async throws {
        NSApplication.shared.hide(nil)
        let deadline = ContinuousClock.now + .seconds(5)
        while !NSApplication.shared.isHidden {
            guard ContinuousClock.now < deadline else { throw XCTSkip("The window server did not hide the test process.") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    private func permissionWindows() -> [NSWindow] {
        NSApplication.shared.windows.filter { $0.title == "Agent Permission" && $0.isVisible }
    }

    /// As long as an agent may make them.
    private static let longRequest: (operation: String, reason: String) = {
        let words = String(repeating: "Install the optional meshing helper into an isolated environment. ", count: 40)
        return (String(words.prefix(200)), String(words.prefix(2_000)))
    }()

    private struct Contents: Equatable {
        var texts: [String]
        var textSizes: [NSSize]
        var request: String
        /// With its scroll bar, whose width can change while a test runs.
        var requestSize: NSSize
        /// What VoiceOver reads for the request.
        var spokenRequest: String
        var buttons: [String]
        var defaultButton: String?
    }

    @MainActor
    private func contents(of window: NSWindow) throws -> Contents {
        let views = descendants(in: try XCTUnwrap(window.contentView)).filter { !$0.isHiddenOrHasHiddenAncestor }
        let texts = views.compactMap { $0 as? NSTextField }
        let request = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first, "The window does not show the request.")
        let requestBox = try XCTUnwrap(request.enclosingScrollView)
        return Contents(texts: texts.map(\.stringValue), textSizes: texts.map(\.frame.size), request: request.string,
                        requestSize: requestBox.visibleRect.intersection(requestBox.bounds).size,
                        spokenRequest: "\(request.accessibilityLabel() ?? "") \(request.accessibilityValue() ?? "")",
                        buttons: views.compactMap { ($0 as? NSButton)?.title }.sorted(), defaultButton: window.defaultButtonCell?.title)
    }

    /// The view drawn whole at a scale.
    @MainActor
    private func render(_ view: NSView, scale: Int) throws -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width) * scale, pixelsHigh: Int(view.bounds.height) * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        image.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: image)
        return image
    }

    /// How many pixels of a rectangle in the view have a color.
    @MainActor
    private func ink(in place: NSRect, of view: NSView, _ image: NSBitmapImageRep, matching matches: (NSColor) -> Bool) -> Int {
        let scale = CGFloat(image.pixelsWide) / view.bounds.width
        let top = view.isFlipped ? place.minY : view.bounds.height - place.maxY
        let columns = Int(place.minX * scale)..<Int(place.maxX * scale), rows = Int(top * scale)..<Int((top + place.height) * scale)
        return rows.reduce(0) { count, y in
            count + columns.count { x in image.colorAt(x: x, y: y).map(matches) ?? false }
        }
    }

    /// Gives the window another sheet, so that a request needs a panel of its own.
    @MainActor
    private func occupy(_ owner: NSWindow) -> NSWindow {
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = "Existing test sheet"
        sheet.isReleasedWhenClosed = false
        owner.beginSheet(sheet, completionHandler: nil)
        return sheet
    }

    @MainActor
    private func fallbackPanel() async throws -> NSWindow {
        func shown() -> NSWindow? {
            permissionWindows().first { $0.sheetParent == nil }
        }
        try await waitUntil { shown() != nil }
        return try XCTUnwrap(shown())
    }

    @MainActor
    private func requireWindowServer() throws {
        _ = NSApplication.shared
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required for native permission dialogs.") }
    }

    @MainActor
    private func makeWindow(title: String) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 160, y: 160, width: 520, height: 300),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        return window
    }

    @MainActor
    private func button(titled title: String, in window: NSWindow) throws -> NSButton {
        let root = try XCTUnwrap(window.contentView)
        return try XCTUnwrap(descendants(in: root).compactMap { $0 as? NSButton }.first { $0.title == title })
    }

    @MainActor
    private func rememberButton(in window: NSWindow) throws -> NSButton {
        let root = try XCTUnwrap(window.contentView)
        return try XCTUnwrap(descendants(in: root).compactMap { $0 as? NSButton }.first { $0.title.hasPrefix("Remember") })
    }

    @MainActor
    private func descendants(in view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(in: $0) }
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw LADError.message("The native permission dialog did not reach its expected state.") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    private func assertCancelled(_ probe: NativePermissionProbe, file: StaticString = #filePath, line: UInt = #line) {
        guard let result = probe.result, case .failure(let error) = result else {
            return XCTFail("Dismissal must cancel the permission request.", file: file, line: line)
        }
        XCTAssertTrue(error is CancellationError, "\(error)", file: file, line: line)
    }
}

@MainActor
private final class NativePermissionProbe {
    var result: Result<AgentPermissionDecision, Error>?
    var task: Task<Void, Never>?

    init(controller: AgentPermissionController, operation: String, reason: String, consequence: String? = nil, project: AgentPermissionProject, owner: NSWindow) {
        task = Task { [weak self] in
            do { self?.result = .success(try await controller.request(operation: operation, reason: reason, consequence: consequence, project: project, window: owner)) }
            catch { self?.result = .failure(error) }
        }
    }
}

/// Stands in for the Dock, so that no test asks for the user's attention.
@MainActor
final class DockAttention {
    private(set) var requested = 0
    private var open = Set<Int>()
    var pending: Int { open.count }

    var attention: UserAttention {
        UserAttention(request: { self.requested += 1; self.open.insert(self.requested); return self.requested },
                      cancel: { self.open.remove($0) })
    }

    func presenter() -> NativeAgentPermissionPresenter {
        let presenter = NativeAgentPermissionPresenter()
        presenter.attention = attention
        return presenter
    }
}
