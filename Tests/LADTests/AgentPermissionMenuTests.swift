import AppKit
import SwiftUI
import XCTest
@testable import LAD

/// Where the user sees and changes a design's permission choice. None of
/// the windows appears on the screen.
final class AgentPermissionMenuTests: XCTestCase {
    @MainActor
    func testComposerShowsEachChoiceBesideTheModel() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        for width in [340.0, 520] {
            var drawings: [Data] = []
            for choice in AgentPermissionPolicy.allCases {
                fixture.permissions.choose(choice, for: fixture.state.permissionProject)
                try await fixture.setConversationWidth(width)
                let menus = try fixture.composerMenus(), image = try fixture.image()
                guard menus.count == 2 else { return XCTFail("\(menus.count) menus at \(width) points") }
                drawings.append(fixture.accent(in: menus[0], image))
                XCTAssertGreaterThan(drawings.last!.count, 20, "The choice is not drawn at \(width) points.")
                XCTAssertGreaterThan(fixture.accent(in: menus[1], image).count, 20, "The model is not drawn at \(width) points.")
            }
            XCTAssertEqual(Set(drawings).count, 3, "The choices look alike at \(width) points.")
        }
    }

    @MainActor
    func testComposerSpellsTheChoiceOutWhereItHasRoom() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.state.selectCodexModel("gpt-5.6")
        try await fixture.setConversationWidth(340)
        let symbol = try fixture.composerMenus()[0].width
        try await fixture.setConversationWidth(520)
        let title = try fixture.composerMenus()[0].width
        XCTAssertLessThan(symbol, 45)
        XCTAssertGreaterThan(title, 80)
    }

    @MainActor
    func testMenuMeasuresItsPresentTitle() async throws {
        let used = try Fixture(), fresh = try Fixture()
        defer { used.close(); fresh.close() }
        for (fixture, choices) in [(used, [AgentPermissionPolicy.ask, .alwaysDeny]), (fresh, [.alwaysDeny])] {
            for choice in choices {
                fixture.permissions.choose(choice, for: fixture.state.permissionProject)
                try await fixture.setConversationWidth(520)
            }
        }
        XCTAssertEqual(try used.composerMenus(), try fresh.composerMenus())
    }

    @MainActor
    func testMenuChoosesForItsDesignOnly() async throws {
        let permissions = AgentPermissionController()
        let fixture = try Fixture(permissions: permissions), other = try Fixture(permissions: permissions)
        defer { fixture.close(); other.close() }
        try await fixture.setConversationWidth(390)
        for choice in [AgentPermissionPolicy.alwaysDeny, .alwaysAllow, .ask] {
            let former = permissions.choice(for: fixture.state.permissionProject)
            let menu = try fixture.permissionMenu()
            XCTAssertEqual(menu.items.map(\.title).filter { !$0.isEmpty }, ["Agent permissions", "Ask each time", "Always allow", "Always deny"])
            XCTAssertEqual(menu.items.filter { $0.state == .on }.map(\.title), [former.title])
            menu.performActionForItem(at: menu.indexOfItem(withTitle: choice.title))
            XCTAssertEqual(permissions.choice(for: fixture.state.permissionProject), choice)
            XCTAssertEqual(permissions.choice(for: other.state.permissionProject), .ask)
            try await fixture.settle()
        }
        XCTAssertFalse(permissions.canReset)
    }

    @MainActor
    func testSettingsResetsEveryDesignAndIsOffWhenThereIsNothingToReset() async throws {
        let permissions = AgentPermissionController()
        let host = NSHostingView(rootView: LADSettingsView(agentPermissions: permissions).preferredColorScheme(.dark).tint(Palette.accent))
        // A button takes clicks only in a window that is ordered in; this one is outside of every screen.
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 650, height: 620), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.contentView = nil; window.close() }
        XCTAssertFalse(NSScreen.screens.contains { $0.frame.intersects(window.frame) })
        func image() async throws -> NSBitmapImageRep {
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
            }
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            return image
        }
        let off = try await image()
        let open = AgentPermissionProject(), unsaved = AgentPermissionProject(), closed = AgentConversationKey(path: "/Designs/Closed.lad", projectID: UUID())
        permissions.follow(AgentConversationKey(path: "/Designs/Open.lad", projectID: UUID()), for: open)
        permissions.choices[closed] = .alwaysAllow
        permissions.choose(.alwaysAllow, for: open)
        permissions.choose(.alwaysDeny, for: unsaved)
        let on = try await image()

        // Only the button looks different, and it is bright once it is on.
        let button = try XCTUnwrap(Fixture.difference(off, on), "The button does not show that it is on.")
        let scale = CGFloat(on.pixelsWide) / host.bounds.width
        XCTAssertLessThan(button.height / scale, 30)
        XCTAssertGreaterThan(Fixture.brightest(in: button, on), 0.8)
        XCTAssertLessThan(Fixture.brightest(in: button, off), 0.6)
        func click() async throws {
            let place = host.convert(NSPoint(x: button.midX / scale, y: host.isFlipped ? button.midY / scale : host.bounds.height - button.midY / scale), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        try await click()
        XCTAssertEqual([permissions.choice(for: open), permissions.choice(for: unsaved), permissions.choices[closed]], [.ask, .ask, .ask])
        let after = try await image()
        XCTAssertNil(Fixture.difference(off, after))
    }

    @MainActor
    private final class Fixture {
        let state: AppState
        let permissions: AgentPermissionController
        let host: NSHostingView<AnyView>
        private let window: NSWindow
        private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

        init(permissions: AgentPermissionController? = nil) throws {
            let permissions = permissions ?? AgentPermissionController()
            self.permissions = permissions
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let preferences = TestPreferences(codex: directory.appendingPathComponent("missing-codex").path)
            state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), defaults: preferences.defaults, permissionController: permissions)
            state.newProject()
            state.selectAgentVendor(.codex)
            host = NSHostingView(rootView: AnyView(WorkspaceView(state: state).preferredColorScheme(.dark).tint(Palette.accent)))
            host.sizingOptions = []
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 760), styleMask: [.titled, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
        }

        func close() {
            state.cancel()
            window.contentView = nil
            window.close()
            try? FileManager.default.removeItem(at: directory)
        }

        func settle() async throws {
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        func setConversationWidth(_ width: CGFloat) async throws {
            try await settle()
            let split = try XCTUnwrap(Self.descendants(host).compactMap { $0 as? NSSplitView }.first { $0.subviews.count >= 3 })
            split.setPosition(split.bounds.width - width, ofDividerAt: 1)
            try await settle()
        }

        private func composerMenuViews() throws -> [NSPopUpButton] {
            host.layoutSubtreeIfNeeded()
            return Self.descendants(host).compactMap { $0 as? NSPopUpButton }
                .filter { $0.convert($0.bounds, to: nil).minY < 80 && $0.convert($0.bounds, to: nil).minX > host.bounds.midX && !$0.isHiddenOrHasHiddenAncestor }
                .sorted { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }
        }

        /// The composer's menus from left to right, in the host.
        func composerMenus() throws -> [NSRect] { try composerMenuViews().map { $0.convert($0.bounds, to: host) } }

        /// The permission menu as it opens, without opening it: SwiftUI fills it when AppKit announces it.
        func permissionMenu() throws -> NSMenu {
            let button = try XCTUnwrap(composerMenuViews().first), menu = try XCTUnwrap(button.menu)
            let fill = NSSelectorFromString("popUpButtonCell:willShowMenu:")
            guard let filler = menu.delegate as? NSObject, filler.responds(to: fill) else { throw XCTSkip("This macOS fills the menu in another way.") }
            _ = filler.perform(fill, with: button.cell, with: menu)
            return menu
        }

        func image() throws -> NSBitmapImageRep {
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            return image
        }

        private func area(_ rect: NSRect, _ image: NSBitmapImageRep) -> (columns: Range<Int>, rows: Range<Int>) {
            let scale = CGFloat(image.pixelsWide) / host.bounds.width, top = host.isFlipped ? rect.minY : host.bounds.height - rect.maxY
            return (Int(rect.minX * scale)..<Int(rect.maxX * scale), Int(top * scale)..<Int((top + rect.height) * scale))
        }

        /// The offsets of the pixels drawn in LAD's gold.
        func accent(in rect: NSRect, _ image: NSBitmapImageRep) -> Data {
            let area = area(rect, image)
            var found = Data()
            for (row, y) in area.rows.enumerated() {
                for (column, x) in area.columns.enumerated() {
                    guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.redComponent - color.blueComponent > 0.3 else { continue }
                    found.append(contentsOf: [UInt8(truncatingIfNeeded: row), UInt8(truncatingIfNeeded: column)])
                }
            }
            return found
        }

        static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

        /// The pixels that enclose what differs between two drawings.
        static func difference(_ one: NSBitmapImageRep, _ other: NSBitmapImageRep) -> NSRect? {
            var found: NSRect?
            for y in 0..<one.pixelsHigh {
                for x in 0..<one.pixelsWide where one.colorAt(x: x, y: y) != other.colorAt(x: x, y: y) {
                    let pixel = NSRect(x: x, y: y, width: 1, height: 1)
                    found = found?.union(pixel) ?? pixel
                }
            }
            return found
        }

        static func brightest(in rect: NSRect, _ image: NSBitmapImageRep) -> CGFloat {
            (Int(rect.minY)..<Int(rect.maxY)).reduce(0) { best, y in
                (Int(rect.minX)..<Int(rect.maxX)).reduce(best) { max($0, image.colorAt(x: $1, y: y)?.usingColorSpace(.sRGB)?.brightnessComponent ?? 0) }
            }
        }
    }
}
