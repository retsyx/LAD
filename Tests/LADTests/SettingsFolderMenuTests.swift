import AppKit
import SwiftUI
import XCTest
@testable import LAD

/// The menu in Settings that names the folder of new designs.
final class SettingsFolderMenuTests: XCTestCase {
    override func tearDown() { UserDefaults.standard.removeVolatileDomain(forName: UserDefaults.argumentDomain) }

    @MainActor
    func testTheTopLevelOfICloudDriveIsToldFromItsLADFolder() async throws {
        TestScreen.hold()
        let designs = ProjectSaveLocation.cloudDirectory()
        // The label at the left is the same in both.
        let inside = try await text(folder: designs), top = try await text(folder: designs.deletingLastPathComponent())
        XCTAssertGreaterThan(inside.count, 20)
        XCTAssertGreaterThan(top.count, inside.count * 3 / 2)
        XCTAssertLessThan(try XCTUnwrap(top.min()), try XCTUnwrap(inside.min()) - 40)
    }

    /// The columns, in points, that the closed menu's text covers. No setting
    /// is saved, and the folder isn't needed.
    @MainActor
    private func text(folder: URL) async throws -> [Int] {
        _ = NSApplication.shared
        UserDefaults.standard.setVolatileDomain([ProjectSaveLocation.preferenceKey: folder.path], forName: UserDefaults.argumentDomain)
        let host = NSHostingView(rootView: LADSettingsView(agentPermissions: AgentPermissionController()).preferredColorScheme(.dark).tint(Palette.accent))
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 650, height: 620), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.contentView = nil; window.close() }
        for _ in 0..<6 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
        }
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let scale = CGFloat(image.pixelsWide) / host.bounds.width
        func brightness(_ x: Int, _ y: Int) -> CGFloat {
            image.colorAt(x: Int((CGFloat(x) + 0.5) * scale), y: Int((CGFloat(y) + 0.5) * scale))?.usingColorSpace(.sRGB)?.brightnessComponent ?? 0
        }
        // The first row, up to the button at its end.
        return (300..<588).filter { x in (50..<80).contains { brightness(x, $0) > 0.35 } }
    }
}
