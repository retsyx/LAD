import AppKit
import Metal
import SceneKit
import simd
import XCTest
@testable import LAD

final class ViewportOrthographicZoomTests: XCTestCase {
    private let red = PartColor(red: 0.9, green: 0.08, blue: 0.08)
    private let green = PartColor(red: 0.08, green: 0.85, blue: 0.12)

    /// A parallel view close to a floor shows the wall beside it, which is
    /// nearer the viewer than the floor by many times the zoomed distance.
    @MainActor
    func testCloseZoomDrawsTheWallInFrontOfTheZoomedFloor() async throws {
        TestScreen.hold()
        let (view, window) = try await showIsometric(plateAndWall(), colors: [0: green, 1: red])
        defer { close(window) }
        let cursor = screen(SCNVector3(-1, 1.7, 0), in: view)
        for _ in 0..<8 { view.scrollWheel(with: try wheel(30, at: cursor, in: view)) }
        let distance = try XCTUnwrap(view.agentCaptureMetadata["cameraDistance"] as? Double)
        XCTAssertLessThan(distance, 3, "The zoom must come closer to the floor than the wall top is.")
        let wallTop = screen(SCNVector3(2.2, -1.75, 3), in: view)
        XCTAssertTrue(view.bounds.insetBy(dx: 20, dy: 20).contains(wallTop))
        let image = try CADViewportCapture(view: view, width: Int(view.bounds.width), height: Int(view.bounds.height)).image()
        let color = try pixel(image, at: wallTop, in: view)
        XCTAssertGreaterThan(color.red, color.green * 2, "The wall top must not be cut away: \(color)")
    }

    /// One empty-space zoom close to a surface must not move the target
    /// into the design, where switching to perspective would look from.
    @MainActor
    func testSwitchingToPerspectiveAfterACloseZoomPastAnEdgeKeepsTheSurface() async throws {
        TestScreen.hold()
        let (view, window) = try await showIsometric(twoBlocks(), colors: [:])
        defer { close(window) }
        let top = SCNVector3(0, -3.05, 2)
        let cursor = screen(top, in: view)
        for _ in 0..<20 { view.scrollWheel(with: try wheel(30, at: cursor, in: view)) }
        let beyond = screen(SCNVector3(0, -2.995, 2), in: view)
        XCTAssertTrue(view.hitTest(beyond, options: [.categoryBitMask: CADViewportCategory.pickableFaces]).isEmpty,
                      "The pointer must leave the design for an empty-space zoom.")
        view.scrollWheel(with: try wheel(30, at: beyond, in: view))
        func segment() -> (length: Double, depth: Double) {
            let start = view.projectPoint(top), end = view.projectPoint(SCNVector3(0.01, -3.05, 2))
            return (hypot(Double(end.x - start.x), Double(end.y - start.y)), Double(start.z))
        }
        let parallel = segment()
        view.update(mesh: twoBlocks(), mode: .shaded, grid: true, command: nil,
                    selectedSolids: [], hiddenSolids: [], projection: .perspective)
        let perspective = segment()
        XCTAssertGreaterThan(perspective.depth, 0, "Perspective must look at the surface from in front of it.")
        XCTAssertEqual(perspective.length / parallel.length, 1, accuracy: 0.5)
        XCTAssertTrue(view.bounds.contains(screen(top, in: view)))
    }

    @MainActor
    private func showIsometric(_ mesh: PreviewMesh, colors: [Int: PartColor]) async throws -> (CADSceneView, NSWindow) {
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required for live viewport drawing.") }
        _ = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 480, height: 360))
        let window = NSWindow(contentRect: NSRect(x: 50, y: 50, width: 480, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.update(mesh: mesh, mode: .shaded, grid: true, command: ViewportCommand(.isometric),
                    selectedSolids: [], hiddenSolids: [], projection: .isometric, solidColors: colors)
        window.orderFront(nil)
        view.layout()
        let deadline = ContinuousClock.now + .seconds(10)
        while view.isPreparingCaptureResources, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(view.isPreparingCaptureResources)
        return (view, window)
    }

    @MainActor
    private func close(_ window: NSWindow) {
        window.orderOut(nil)
        window.contentView = nil
        window.close()
    }

    @MainActor
    private func screen(_ point: SCNVector3, in view: CADSceneView) -> NSPoint {
        let projected = view.projectPoint(point)
        return NSPoint(x: CGFloat(projected.x), y: CGFloat(projected.y))
    }

    @MainActor
    private func pixel(_ image: CGImage, at point: NSPoint, in view: CADSceneView) throws -> (red: Double, green: Double) {
        let bitmap = NSBitmapImageRep(cgImage: image)
        let scale = Double(bitmap.pixelsWide) / Double(view.bounds.width)
        let x = Int(Double(point.x) * scale), y = Int(Double(view.bounds.height - point.y) * scale)
        let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
        return (Double(color.redComponent), Double(color.greenComponent))
    }

    @MainActor
    private func wheel(_ delta: Int32, at point: NSPoint, in view: CADSceneView) throws -> NSEvent {
        let scroll = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                          wheel1: delta, wheel2: 0, wheel3: 0))
        // CG-backed synthetic events have no window. Match their AppKit
        // location to the receiving view's window coordinates explicitly.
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

    /// A plate with a tall wall along its front edge.
    private func plateAndWall() -> PreviewMesh {
        blocks([(SIMD3(-3, -2, -1), SIMD3(3, 2, 0)), (SIMD3(-3, -2, 0), SIMD3(3, -1.5, 3))], path: "/tmp/orthographic-zoom-wall")
    }

    /// Two blocks with an empty gap between them.
    private func twoBlocks() -> PreviewMesh {
        blocks([(SIMD3(-3, -4, -1), SIMD3(3, -3, 2)), (SIMD3(-3, 3, -1), SIMD3(3, 4, 2))], path: "/tmp/orthographic-zoom-blocks")
    }

    /// Closed boxes, one solid each.
    private func blocks(_ boxes: [(low: SIMD3<Double>, high: SIMD3<Double>)], path: String) -> PreviewMesh {
        let quads = [[0, 2, 3, 1], [4, 5, 7, 6], [0, 1, 5, 4], [2, 6, 7, 3], [0, 4, 6, 2], [1, 3, 7, 5]]
        var vertices = [[Double]](), triangles = [[Int]](), solids = [Int]()
        for (index, box) in boxes.enumerated() {
            let offset = vertices.count
            vertices += (0..<8).map { corner in
                [corner & 1 == 0 ? box.low.x : box.high.x, corner & 2 == 0 ? box.low.y : box.high.y,
                 corner & 4 == 0 ? box.low.z : box.high.z]
            }
            for quad in quads {
                triangles += [[quad[0], quad[1], quad[2]], [quad[0], quad[2], quad[3]]].map { $0.map { $0 + offset } }
            }
            solids += Array(repeating: index, count: 12)
        }
        let low = (0..<3).map { axis in boxes.map { $0.low[axis] }.min()! }
        let high = (0..<3).map { axis in boxes.map { $0.high[axis] }.max()! }
        return PreviewMesh(vertices: vertices, triangles: triangles, edges: [], bounds: low + high, volume: 1, area: 1,
                           solids: boxes.count, faces: boxes.count * 6, buildSeconds: 0, threads: 1, stepPath: path,
                           triangleSolids: solids, edgeSolids: [])
    }
}
