import AppKit
import Metal
import SceneKit
import simd
import XCTest
@testable import LAD

final class ViewportNavigationTests: XCTestCase {
    @MainActor
    func testZeroDeltaRightDragOrbitsUsingPointerLocationsWithoutRebuildingDrawingResources() async throws {
        let view = try await readyView()
        let camera = try XCTUnwrap(view.pointOfView)
        let before = camera.simdTransform
        let distance = simd_length(camera.simdPosition)
        let solid = try geometry("solid:0", in: view)
        let edges = try geometry("edges:0", in: view)
        let edgeSources = edges.sources
        var selectionChanges = 0
        view.onSelectionChanged = { _ in selectionChanges += 1 }
        view.onFeatureSelectionChanged = { _ in selectionChanges += 1 }

        // Start in empty space, where orbit turns about the design center.
        view.rightMouseDown(with: try event(.rightMouseDown, x: 40, y: 440))
        let drag = try event(.rightMouseDragged, x: 80, y: 460)
        XCTAssertEqual(drag.deltaX, 0, "This event reproduces input sources that provide positions without relative deltas.")
        XCTAssertEqual(drag.deltaY, 0)
        view.rightMouseDragged(with: drag)
        XCTAssertGreaterThan(matrixDifference(before, camera.simdTransform), 0.1)
        XCTAssertEqual(simd_length(camera.simdPosition), distance, accuracy: 1e-4, "Orbit must not change viewing distance.")
        XCTAssertLessThan(camera.simdPosition.z, before.columns.3.z, "Upward pointer motion must use the established inverted drag-Y convention.")
        let origin = try projectedOrigin(in: view)
        XCTAssertEqual(origin.x, 320, accuracy: 0.01)
        XCTAssertEqual(origin.y, 240, accuracy: 0.01)
        XCTAssertTrue(try geometry("solid:0", in: view) === solid)
        XCTAssertTrue(try geometry("edges:0", in: view) === edges)
        for (before, after) in zip(edgeSources, edges.sources) { XCTAssertTrue(before === after) }
        XCTAssertFalse(view.isPreparingResources)
        XCTAssertEqual(selectionChanges, 0)
        view.rightMouseUp(with: try event(.rightMouseUp, x: 80, y: 460))
    }

    @MainActor
    func testRightDragStartingOnTheDesignTurnsAboutTheClickedSurfacePoint() async throws {
        for projection in ViewportProjectionMode.allCases {
            let view = try await readyView(projection: projection)
            let camera = try XCTUnwrap(view.pointOfView)
            let hit = try XCTUnwrap(view.hitTest(NSPoint(x: 200, y: 200),
                                                 options: [.categoryBitMask: CADViewportCategory.pickableFaces]).first)
            let surface = SIMD3<Float>(Float(hit.worldCoordinates.x), Float(hit.worldCoordinates.y),
                                       Float(hit.worldCoordinates.z))
            let eyeRadius = simd_distance(camera.simdPosition, surface)
            let center = try projectedOrigin(in: view)

            view.rightMouseDown(with: try event(.rightMouseDown, x: 200, y: 200))
            view.rightMouseDragged(with: try event(.rightMouseDragged, x: 240, y: 220))
            view.rightMouseDragged(with: try event(.rightMouseDragged, x: 290, y: 170))
            let pivot = try projected(surface, in: view)
            XCTAssertEqual(pivot.x, 200, accuracy: 0.05)
            XCTAssertEqual(pivot.y, 200, accuracy: 0.05)
            XCTAssertEqual(simd_distance(camera.simdPosition, surface), eyeRadius, accuracy: 1e-3)
            XCTAssertGreaterThan(simd_distance(try projectedOrigin(in: view), center), 5,
                                 "The design center must not be the pivot.")
            view.rightMouseUp(with: try event(.rightMouseUp, x: 290, y: 170))
        }
    }

    @MainActor
    func testRightDragKeepsClickThresholdWithoutAccidentalOrbit() async throws {
        let view = try await readyView()
        let camera = try XCTUnwrap(view.pointOfView)
        let before = camera.simdTransform
        view.rightMouseDown(with: try event(.rightMouseDown, x: 200, y: 200))
        view.rightMouseDragged(with: try event(.rightMouseDragged, x: 201, y: 201))
        view.rightMouseDragged(with: try event(.rightMouseDragged, x: 202, y: 201))
        assertMatrixEqual(camera.simdTransform, before)
        view.rightMouseDragged(with: try event(.rightMouseDragged, x: 205, y: 201))
        XCTAssertGreaterThan(matrixDifference(before, camera.simdTransform), 0.001)
        view.rightMouseUp(with: try event(.rightMouseUp, x: 205, y: 201))
    }

    @MainActor
    func testRightDragUsesConsecutiveLocationsInsteadOfRepeatedDistanceFromMouseDown() async throws {
        let stepped = try await readyView()
        let single = try await readyView()
        stepped.rightMouseDown(with: try event(.rightMouseDown, x: 200, y: 200))
        stepped.rightMouseDragged(with: try event(.rightMouseDragged, x: 220, y: 210))
        stepped.rightMouseDragged(with: try event(.rightMouseDragged, x: 240, y: 220))
        single.rightMouseDown(with: try event(.rightMouseDown, x: 200, y: 200))
        single.rightMouseDragged(with: try event(.rightMouseDragged, x: 240, y: 220))
        assertMatrixEqual(try XCTUnwrap(stepped.pointOfView).simdTransform,
                          try XCTUnwrap(single.pointOfView).simdTransform)
        let beforeRepeatedEvent = try XCTUnwrap(stepped.pointOfView).simdTransform
        stepped.rightMouseDragged(with: try event(.rightMouseDragged, x: 240, y: 220))
        assertMatrixEqual(try XCTUnwrap(stepped.pointOfView).simdTransform, beforeRepeatedEvent)
        stepped.rightMouseUp(with: try event(.rightMouseUp, x: 240, y: 220))
        single.rightMouseUp(with: try event(.rightMouseUp, x: 240, y: 220))
    }

    @MainActor
    func testControlRightDragPansWithPointerWithoutChangingCameraOrientation() async throws {
        let view = try await readyView()
        let before = try XCTUnwrap(view.pointOfView).simdTransform
        let projected = try projectedOrigin(in: view)
        view.rightMouseDown(with: try event(.rightMouseDown, x: 200, y: 200, modifiers: [.control]))
        view.rightMouseDragged(with: try event(.rightMouseDragged, x: 240, y: 220, modifiers: [.control]))
        let after = try XCTUnwrap(view.pointOfView).simdTransform
        assertCameraBasisEqual(after, before)
        XCTAssertGreaterThan(simd_length(after.columns.3 - before.columns.3), 0.1)
        let moved = try projectedOrigin(in: view)
        XCTAssertEqual(moved.x - projected.x, 40, accuracy: 0.02)
        XCTAssertEqual(moved.y - projected.y, 20, accuracy: 0.02)
        view.rightMouseUp(with: try event(.rightMouseUp, x: 240, y: 220, modifiers: [.control]))
    }

    @MainActor
    func testControlScrollPansWithoutChangingCameraOrientation() async throws {
        let view = try await readyView()
        let before = try XCTUnwrap(view.pointOfView).simdTransform
        let projected = try projectedOrigin(in: view)
        let scroll = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                          wheel1: 20, wheel2: 40, wheel3: 0))
        scroll.flags = .maskControl
        view.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: scroll)))
        assertCameraBasisEqual(try XCTUnwrap(view.pointOfView).simdTransform, before)
        let moved = try projectedOrigin(in: view)
        XCTAssertEqual(abs(moved.x - projected.x), 40, accuracy: 0.02)
        XCTAssertEqual(abs(moved.y - projected.y), 20, accuracy: 0.02)
    }

    @MainActor
    func testZeroDeltaMiddleDragPansWithConsecutivePointerPositions() async throws {
        let view = try await readyView()
        let before = try XCTUnwrap(view.pointOfView).simdTransform
        let projected = try projectedOrigin(in: view)
        view.otherMouseDown(with: try event(.otherMouseDown, x: 200, y: 200))
        let drag = try event(.otherMouseDragged, x: 220, y: 210)
        XCTAssertEqual(drag.deltaX, 0)
        XCTAssertEqual(drag.deltaY, 0)
        view.otherMouseDragged(with: drag)
        view.otherMouseDragged(with: try event(.otherMouseDragged, x: 240, y: 220))
        let after = try XCTUnwrap(view.pointOfView).simdTransform
        assertCameraBasisEqual(after, before)
        XCTAssertGreaterThan(simd_length(after.columns.3 - before.columns.3), 0.1)
        let moved = try projectedOrigin(in: view)
        XCTAssertEqual(moved.x - projected.x, 40, accuracy: 0.02)
        XCTAssertEqual(moved.y - projected.y, 20, accuracy: 0.02)
        view.otherMouseUp(with: try event(.otherMouseUp, x: 240, y: 220))
    }

    @MainActor
    func testButtonReleaseEndsNavigationAndNextGestureStartsAtItsOwnLocation() async throws {
        let view = try await readyView()
        view.rightMouseDown(with: try event(.rightMouseDown, x: 200, y: 200))
        view.rightMouseDragged(with: try event(.rightMouseDragged, x: 220, y: 200))
        view.rightMouseUp(with: try event(.rightMouseUp, x: 220, y: 200))
        let released = try XCTUnwrap(view.pointOfView).simdTransform
        view.rightMouseDragged(with: try event(.rightMouseDragged, x: 400, y: 400))
        assertMatrixEqual(try XCTUnwrap(view.pointOfView).simdTransform, released)

        view.rightMouseDown(with: try event(.rightMouseDown, x: 500, y: 300))
        view.rightMouseDragged(with: try event(.rightMouseDragged, x: 501, y: 301))
        assertMatrixEqual(try XCTUnwrap(view.pointOfView).simdTransform, released,
                          "A new mouse-down must discard the previous gesture's last location.")
        view.otherMouseDown(with: try event(.otherMouseDown, x: 200, y: 200))
        view.otherMouseDragged(with: try event(.otherMouseDragged, x: 220, y: 200))
        view.otherMouseUp(with: try event(.otherMouseUp, x: 220, y: 200))
        let middleReleased = try XCTUnwrap(view.pointOfView).simdTransform
        view.otherMouseDragged(with: try event(.otherMouseDragged, x: 400, y: 400))
        assertMatrixEqual(try XCTUnwrap(view.pointOfView).simdTransform, middleReleased)
    }

    @MainActor
    func testHorizontalDragFromTopAndBottomTurnsTheDesignSidewaysAroundItsPannedCenter() async throws {
        for projection in ViewportProjectionMode.allCases {
            let view = try await readyView(projection: projection)
            for face in [ViewportCubeFace.bottom, .top] {
                view.selectOrientationCubeFace(face)
                view.otherMouseDown(with: try event(.otherMouseDown, x: 250, y: 200))
                view.otherMouseDragged(with: try event(.otherMouseDragged, x: 280, y: 215))
                view.otherMouseUp(with: try event(.otherMouseUp, x: 280, y: 215))
                let pivot = try projectedOrigin(in: view)
                let start = view.cameraOrientation
                XCTAssertEqual(start.backward.z, face.normal.z, accuracy: 1e-5)
                view.rightMouseDown(with: try event(.rightMouseDown, x: 200, y: 200))
                for offset: CGFloat in [40, -40] {
                    view.rightMouseDragged(with: try event(.rightMouseDragged, x: 200 + offset, y: 200))
                    let turned = view.cameraOrientation
                    XCTAssertEqual(simd_distance(turned.up, start.up), 0, accuracy: 1e-5)
                    let sideways = simd_dot(turned.backward, start.right)
                    XCTAssertLessThan(sideways * (offset > 0 ? 1 : -1), -0.1,
                                      "Dragging must bring a side into view from either pole.")
                    let projected = try projectedOrigin(in: view)
                    XCTAssertEqual(projected.x, pivot.x, accuracy: 0.01)
                    XCTAssertEqual(projected.y, pivot.y, accuracy: 0.01)
                }
                view.rightMouseUp(with: try event(.rightMouseUp, x: 160, y: 200))
            }
        }
    }

    @MainActor
    func testRightDragFollowsCurrentViewportAxesWhenChangingDirectionPastThePole() async throws {
        let view = try await readyView()
        view.rightMouseDown(with: try event(.rightMouseDown, x: 300, y: 400))
        view.rightMouseDragged(with: try event(.rightMouseDragged, x: 300, y: 150))
        let pastPole = view.cameraOrientation
        XCTAssertLessThan(pastPole.up.z, -0.5, "Orbit must continue beyond the pole.")

        view.rightMouseDragged(with: try event(.rightMouseDragged, x: 340, y: 150))
        let afterHorizontal = view.cameraOrientation
        XCTAssertEqual(simd_distance(afterHorizontal.up, pastPole.up), 0, accuracy: 1e-5)
        XCTAssertLessThan(simd_dot(afterHorizontal.backward, pastPole.right), -0.1)

        view.rightMouseDragged(with: try event(.rightMouseDragged, x: 340, y: 190))
        let afterVertical = view.cameraOrientation
        XCTAssertEqual(simd_distance(afterVertical.right, afterHorizontal.right), 0, accuracy: 1e-5)
        XCTAssertLessThan(simd_dot(afterVertical.backward, afterHorizontal.up), -0.1)
        view.rightMouseUp(with: try event(.rightMouseUp, x: 340, y: 190))
    }

    /// Every view that input can reach is one that an agent can reproduce.
    @MainActor
    func testInputStopsWhereACameraArgumentWould() async throws {
        for projection in ViewportProjectionMode.allCases {
            let view = try await readyView(projection: projection)
            func assertInRange(_ step: String, atLimit: Bool, line: UInt = #line) throws {
                let viewport = try XCTUnwrap(view.requestViewport())
                let reach = simd_reduce_max(simd_max(simd_abs(viewport.rig.position), simd_abs(viewport.rig.target)))
                XCTAssertLessThanOrEqual(reach, 1_000_000, "\(projection) \(step)", line: line)
                if atLimit { XCTAssertGreaterThan(reach, 999_999, "\(projection) \(step)", line: line) }
                XCTAssertNoThrow(try CADAgentCamera.reproducing(viewport.rig).validate(), line: line)
                XCTAssertNoThrow(try ProjectRequestView(revisionID: UUID(), viewport: viewport).validate(), line: line)
            }
            // Off the center, where the design's own zoom limit would stop it first.
            let zoomOut = try wheel(-200, at: NSPoint(x: 40, y: 440), in: view)
            for _ in 0..<20 { view.scrollWheel(with: zoomOut) }
            try assertInRange("scroll", atLimit: true)
            view.rightMouseDown(with: try event(.rightMouseDown, x: 40, y: 440))
            for step in 1...40 {
                view.rightMouseDragged(with: try event(.rightMouseDragged, x: 40 + CGFloat(step) * 12, y: 440 - CGFloat(step) * 5))
                try assertInRange("orbit", atLimit: false)
            }
            view.rightMouseUp(with: try event(.rightMouseUp, x: 520, y: 240))
            for face in [ViewportCubeFace.top, .front, .right] {
                view.selectOrientationCubeFace(face)
                try assertInRange("face", atLimit: false)
                for _ in 0..<20 { view.scrollWheel(with: zoomOut) }
                // Farther than the range is wide, wherever the zoom left the view.
                for _ in 0..<3 {
                    view.otherMouseDown(with: try event(.otherMouseDown, x: 20, y: 200))
                    view.otherMouseDragged(with: try event(.otherMouseDragged, x: 620, y: 300))
                    view.otherMouseUp(with: try event(.otherMouseUp, x: 620, y: 300))
                }
                try assertInRange("\(face) pan", atLimit: true)
            }
            for action in [ViewportCommand.Action.isometric, .bottom, .back, .left] {
                view.update(mesh: Self.square, mode: .edges, grid: false, command: ViewportCommand(action),
                            selectedSolids: [], hiddenSolids: [], projection: projection)
                try assertInRange("command", atLimit: false)
                XCTAssertGreaterThan(view.cameraRig.distance, 250_000, "\(projection) \(action) must not zoom in to the target.")
            }
        }
    }

    private static let square = PreviewMesh(vertices: [[-10, -10, 0], [10, -10, 0], [10, 10, 0], [-10, 10, 0]],
        triangles: [[0, 1, 2], [0, 2, 3]], edges: [[-10, -10, 0, 10, -10, 0]],
        bounds: [-10, -10, 0, 10, 10, 0], volume: 1, area: 400, solids: 1, faces: 1,
        buildSeconds: 0, threads: 1, stepPath: "/tmp/viewport-navigation-test",
        triangleSolids: [0, 0], edgeSolids: [0])

    @MainActor
    private func readyView(projection: ViewportProjectionMode = .perspective) async throws -> CADSceneView {
        _ = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        view.update(mesh: Self.square, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [],
                    projection: projection)
        view.layout()
        let deadline = ContinuousClock.now + .seconds(10)
        while view.isPreparingResources, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(view.isPreparingResources)
        return view
    }

    @MainActor
    private func geometry(_ name: String, in view: CADSceneView) throws -> SCNGeometry {
        try XCTUnwrap(view.scene.rootNode.childNode(withName: name, recursively: true)?.geometry)
    }

    @MainActor
    private func projectedOrigin(in view: CADSceneView) throws -> SIMD2<Double> {
        try projected(.zero, in: view)
    }

    @MainActor
    private func projected(_ point: SIMD3<Float>, in view: CADSceneView) throws -> SIMD2<Double> {
        let node = try XCTUnwrap(view.pointOfView)
        let camera = try XCTUnwrap(node.camera)
        // Project from the actual SceneKit camera state and its
        // viewport-specific projection to verify input synchronously.
        let projection = simd_float4x4(camera.projectionTransform(withViewportSize: view.bounds.size))
        let clip = projection * simd_inverse(node.simdWorldTransform) * SIMD4<Float>(point, 1)
        XCTAssertGreaterThan(abs(clip.w), 1e-6)
        return SIMD2((Double(clip.x / clip.w) * 0.5 + 0.5) * Double(view.bounds.width),
                     (Double(clip.y / clip.w) * 0.5 + 0.5) * Double(view.bounds.height))
    }

    /// A scroll at `point` in `view`. A CGEvent starts at the screen's pointer,
    /// which differs between Macs, and has no window, so its location is
    /// mapped to the view's window coordinates.
    @MainActor
    private func wheel(_ delta: Int32, at point: NSPoint, in view: NSView) throws -> NSEvent {
        let scroll = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                          wheel1: delta, wheel2: 0, wheel3: 0))
        scroll.location = .zero
        let origin = try XCTUnwrap(NSEvent(cgEvent: scroll)).locationInWindow
        scroll.location = CGPoint(x: 1, y: 1)
        let unit = try XCTUnwrap(NSEvent(cgEvent: scroll)).locationInWindow
        let desired = view.convert(point, to: nil)
        scroll.location = CGPoint(x: (desired.x - origin.x) / (unit.x - origin.x),
                                  y: (desired.y - origin.y) / (unit.y - origin.y))
        let event = try XCTUnwrap(NSEvent(cgEvent: scroll))
        let received = view.convert(event.locationInWindow, from: nil)
        XCTAssertEqual(received.x, point.x, accuracy: 0.01)
        XCTAssertEqual(received.y, point.y, accuracy: 0.01)
        return event
    }

    @MainActor
    private func event(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat,
                       modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: modifiers,
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
    }

    private func matrixDifference(_ first: simd_float4x4, _ second: simd_float4x4) -> Float {
        (0..<4).reduce(0) { total, column in total + simd_length(first[column] - second[column]) }
    }

    private func assertCameraBasisEqual(_ actual: simd_float4x4, _ expected: simd_float4x4,
                                        file: StaticString = #filePath, line: UInt = #line) {
        for column in 0..<3 {
            for row in 0..<4 { XCTAssertEqual(actual[column][row], expected[column][row], accuracy: 1e-5, file: file, line: line) }
        }
    }

    private func assertMatrixEqual(_ actual: simd_float4x4, _ expected: simd_float4x4, _ message: String = "",
                                   file: StaticString = #filePath, line: UInt = #line) {
        for column in 0..<4 {
            for row in 0..<4 { XCTAssertEqual(actual[column][row], expected[column][row], accuracy: 1e-4, message, file: file, line: line) }
        }
    }
}
