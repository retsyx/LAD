import AppKit
import Metal
import XCTest
@testable import LAD

/// A demonstration's viewport behavior in a visible window: stopping eases
/// the camera back with the short transition (or cuts under Reduce Motion),
/// and its keys reach it through the window while the viewport has focus.
final class ProjectDemonstrationWindowTests: XCTestCase {
    @MainActor
    func testStoppingEasesBackToTheUsersCameraAndKeysReachItThroughTheWindow() async throws {
        TestScreen.hold()
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal is required for viewport window tests.") }
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.close() }
        XCTAssertTrue(window.isVisible)
        let preview = PreviewMesh(vertices: [[-2, -2, 0], [2, -2, 0], [2, 2, 0], [-2, 2, 0]], triangles: [[0, 1, 2], [0, 2, 3]],
                                  edges: [], bounds: [-2, -2, 0, 2, 2, 0.5], volume: 1, area: 16, solids: 1, faces: 1,
                                  buildSeconds: 0, threads: 1, stepPath: "/tmp/demonstration-window-plate.step", triangleSolids: [0, 0])
        func show(_ demonstration: CADViewportDemonstrationView?) {
            view.update(mesh: preview, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [],
                        demonstrationView: demonstration)
        }
        func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        }
        show(nil)
        try await waitUntil { !view.isPreparingResources }
        let user = ProjectDemonstrationCamera(view.cameraRig)
        let scripted = ProjectDemonstrationCamera(target: [0.5, 0, 0], yaw: 0.4, elevation: 0.2, roll: 0.1, distance: 9)
        show(CADViewportDemonstrationView(camera: scripted))
        XCTAssertEqual(ProjectDemonstrationCamera(view.cameraRig), scripted)

        show(nil)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertFalse(view.isAnimatingCamera, "Reduce Motion gives the camera back without motion.")
        } else {
            XCTAssertTrue(view.isAnimatingCamera, "In a visible window the camera eases back with the short transition.")
            XCTAssertNotEqual(ProjectDemonstrationCamera(view.cameraRig), user)
            try await waitUntil { !view.isAnimatingCamera }
        }
        XCTAssertFalse(view.isAnimatingCamera)
        let back = ProjectDemonstrationCamera(view.cameraRig)
        for (shown, expected) in zip(back.target + [back.yaw, back.elevation, back.roll, back.distance],
                                     user.target + [user.yaw, user.elevation, user.roll, user.distance]) {
            XCTAssertEqual(shown, expected, accuracy: 1e-9, "Stopping gives back the user's camera.")
        }

        var keys = [ViewportDemonstrationKey]()
        view.onDemonstrationKey = { keys.append($0); return true }
        XCTAssertTrue(window.makeFirstResponder(view))
        for (code, character) in [(UInt16(49), " "), (123, "\u{F702}"), (124, "\u{F703}"), (53, "\u{1B}")] {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                       windowNumber: window.windowNumber, context: nil, characters: character,
                                                       charactersIgnoringModifiers: character, isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }
        XCTAssertEqual(keys, [.playPause, .previous, .next, .stop])
    }
}
