import AppKit
import SwiftUI
import XCTest
@testable import LAD

/// The row below the prompt: attachment buttons, menus, Stop and Send.
final class ComposerRowTests: XCTestCase {
    private static let longModel = "Claude Opus 5.6 (1M context)"

    override func setUp() {
        // Both agents are there, whatever this Mac has. Nothing is saved.
        UserDefaults.standard.setVolatileDomain([CodexExecutable.preferenceKey: "/missing/codex", ClaudeExecutable.preferenceKey: "/missing/claude"],
                                                forName: UserDefaults.argumentDomain)
    }

    override func tearDown() { UserDefaults.standard.removeVolatileDomain(forName: UserDefaults.argumentDomain) }

    @MainActor
    func testButtonsKeepTheirPlacesInANarrowConversation() async throws {
        let fixture = try await PromptWorkspaceFixture()
        defer { fixture.close() }
        let row = Row(fixture)
        for phase in Phase.allCases {
            try await enter(phase, fixture)
            fixture.state.selectAgentVendor(.codex)
            fixture.state.selectCodexModel("gpt-5.6")
            // With plenty of room, everything is where it belongs.
            try await row.setWidth(520)
            let expected = try row.ends()
            for (vendor, model, choice) in [(AgentVendor.claude, Self.longModel, AgentPermissionPolicy.alwaysAllow), (.codex, "gpt-5.6", .ask)] {
                fixture.state.permissions.choose(choice, for: fixture.state.permissionProject)
                fixture.state.selectAgentVendor(vendor)
                fixture.state.selectCodexModel(model)
                fixture.state.selectCodexReasoningEffort("xhigh")
                for width in [520.0, 430, 390, 340] {
                    let place = "\(phase), \(model), \(width) points"
                    try await row.setWidth(width)
                    let ends = try row.ends()
                    XCTAssertTrue(ends.left == expected.left, "The attachment buttons moved: \(place)")
                    XCTAssertTrue(ends.right == expected.right, "Stop or Send moved: \(place)")
                    let menus = try row.menus(), room = row.frame
                    XCTAssertGreaterThanOrEqual(menus.permission.minX, room.minX + 42, "The menus cover the attachment buttons: \(place)")
                    XCTAssertLessThanOrEqual(menus.permission.maxX, menus.model.minX + 3, "The menus cover each other: \(place)")
                    XCTAssertLessThanOrEqual(menus.model.maxX, room.maxX - (phase == .ready ? 36 : 74), "The menus cover Stop or Send: \(place)")
                    XCTAssertGreaterThan(menus.permission.width, 25, "Nothing is left of the permission menu: \(place)")
                    XCTAssertGreaterThan(menus.model.width, 60, "Nothing is left of the model menu: \(place)")
                }
            }
        }
    }

    @MainActor
    func testButtonsTakeClicksInANarrowConversation() async throws {
        let fixture = try await PromptWorkspaceFixture()
        defer { fixture.close() }
        fixture.state.selectAgentVendor(.claude)
        fixture.state.selectCodexModel(Self.longModel)
        fixture.state.selectCodexReasoningEffort("xhigh")
        let row = Row(fixture)
        try await row.setWidth(340)

        try await enter(.editing, fixture)
        fixture.state.prompt = "Add two lids"
        await fixture.settle()
        try fixture.clickSend()
        await fixture.settle()
        XCTAssertNil(fixture.state.editingQueuedRequestID)
        XCTAssertEqual(fixture.state.queuedRequests.map(\.content), ["Add two lids"])

        fixture.state.prompt = "Add a hinge"
        await fixture.settle()
        try fixture.clickSend()
        await fixture.settle()
        XCTAssertEqual(fixture.state.queuedRequests.map(\.content), ["Add two lids", "Add a hinge"])

        XCTAssertTrue(fixture.state.isWorking)
        try fixture.click(NSPoint(x: row.frame.maxX - 58, y: row.frame.midY))
        await fixture.settle()
        XCTAssertFalse(fixture.state.isWorking, "Stop takes no click.")
    }

    @MainActor
    func testMenuShowsAsMuchOfItsTitleAsHasRoom() async throws {
        let used = try await PromptWorkspaceFixture(), fresh = try await PromptWorkspaceFixture()
        defer { used.close(); fresh.close() }
        used.state.selectCodexModel("a-long-custom-model-name-" + String(repeating: "20261223", count: 6))
        try await Row(used).setWidth(520)
        for fixture in [used, fresh] {
            fixture.state.selectCodexModel("gpt-5.6")
            try await Row(fixture).setWidth(520)
        }
        XCTAssertEqual(try Row(used).title(), "Codex · gpt-5.6 · Default")
        XCTAssertEqual(try Row(used).menus().model, try Row(fresh).menus().model, "The menu keeps the size of a former title.")

        fresh.state.selectAgentVendor(.claude)
        fresh.state.selectCodexModel(Self.longModel)
        fresh.state.selectCodexReasoningEffort("xhigh")
        var titles: [String] = []
        for width in [520.0, 340] {
            try await Row(fresh).setWidth(width)
            titles.append(try Row(fresh).title())
        }
        XCTAssertEqual(titles, ["\(Self.longModel) · Extra High", Self.longModel])
    }

    private enum Phase: CaseIterable { case ready, attached, working, editing }

    @MainActor
    private func enter(_ phase: Phase, _ fixture: PromptWorkspaceFixture) async throws {
        let state = fixture.state
        switch phase {
        case .ready: state.prompt = "Add a lid"
        case .attached:
            state.isWorking = true
            state.pendingAttachments = [SourceAttachment(name: "A bracket with a long name for a narrow pane.step", path: "/bracket.step", content: "", sha256: "")]
        case .working:
            state.pendingAttachments = []
            state.prompt = "Add a lid"
        case .editing:
            state.beginEditingQueuedRequest(id: try fixture.queue("Add a lid").id)
            XCTAssertNotNil(state.editingQueuedRequestID)
        }
        await fixture.settle()
    }

    @MainActor
    private struct Row {
        let fixture: PromptWorkspaceFixture
        private var host: NSView { fixture.host }
        init(_ fixture: PromptWorkspaceFixture) { self.fixture = fixture }

        /// The narrowest conversation is in the smallest window.
        func setWidth(_ width: CGFloat) async throws {
            fixture.window.setContentSize(width > 340 ? NSSize(width: 1400, height: 800) : NSSize(width: 1080, height: 700))
            await fixture.settle()
            let split = try XCTUnwrap(Self.descendants(host).compactMap { $0 as? NSSplitView }.first { $0.subviews.count >= 3 })
            split.setPosition(split.bounds.width - width, ofDividerAt: 1)
            await fixture.settle()
            XCTAssertEqual(split.subviews[2].frame.width, width, accuracy: 1)
        }

        /// The row lies below the editor and is as wide, in the window.
        var frame: NSRect {
            let editor = fixture.editor.enclosingScrollView!
            let area = editor.convert(editor.bounds, to: nil)
            return NSRect(x: area.minX, y: area.minY - 38, width: area.width, height: 28)
        }

        private func menuButtons() throws -> [NSPopUpButton] {
            let row = frame
            let menus = Self.descendants(host).compactMap { $0 as? NSPopUpButton }
                .filter { !$0.isHiddenOrHasHiddenAncestor && row.insetBy(dx: -400, dy: 0).contains(NSPoint(x: $0.convert($0.bounds, to: nil).midX, y: $0.convert($0.bounds, to: nil).midY)) }
            guard menus.count == 2 else { XCTFail("\(menus.count) menus"); throw CocoaError(.featureUnsupported) }
            return menus.sorted { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }
        }

        func menus() throws -> (permission: NSRect, model: NSRect) {
            let menus = try menuButtons().map { $0.convert($0.bounds, to: nil) }
            return (menus[0], menus[1])
        }

        /// The title of the agent and model menu.
        func title() throws -> String { try menuButtons()[1].title }

        /// What is drawn where the row's buttons belong.
        func ends() throws -> (left: [NSColor], right: [NSColor]) {
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let scale = CGFloat(image.pixelsWide) / host.bounds.width
            func colors(_ area: NSRect) -> [NSColor] {
                let top = host.bounds.height - area.maxY
                return (Int(top * scale)..<Int((top + area.height) * scale)).flatMap { y in
                    (Int(area.minX * scale)..<Int(area.maxX * scale)).map { image.colorAt(x: $0, y: y)! }
                }
            }
            return (colors(frame.divided(atDistance: 42, from: .minXEdge).slice),
                    colors(frame.divided(atDistance: fixture.state.isWorking ? 74 : 36, from: .maxXEdge).slice))
        }

        static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    }
}
