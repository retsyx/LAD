import AppKit
import Metal
import SceneKit
import simd
import XCTest
@testable import LAD

/// Picking the straight edges of a long beam from close up, where they run
/// past the camera.
final class ViewportEdgePickingTests: XCTestCase {
    private let beam: [Double] = [-250, -10, -10, 250, 10, 10]
    /// The upper front edge along the beam, from (-250, -10, 10) to (250, -10, 10).
    private let edge = CADFeatureID(kind: .edge, solidIndex: 0, localIndex: 2)

    /// The camera drawing a picture, calculated here from its pose alone.
    private struct Camera {
        let eye, right, up, forward: SIMD3<Double>
        /// Half the visible height: at unit distance, or everywhere in parallel projection.
        let extent: Double
        let parallel: Bool
        let size: CGSize

        func project(_ point: SIMD3<Double>) -> (screen: SIMD2<Double>, depth: Double) {
            let offset = point - eye, depth = simd_dot(offset, forward)
            let scale = Double(size.height) / 2 / (parallel ? extent : depth * extent)
            return (SIMD2(Double(size.width) / 2 + simd_dot(offset, right) * scale,
                          Double(size.height) / 2 + simd_dot(offset, up) * scale), depth)
        }

        /// Whether a face with this outward normal through `point` faces the eye.
        func sees(_ normal: SIMD3<Double>, at point: SIMD3<Double>) -> Bool {
            simd_dot(normal, parallel ? -forward : eye - point) > 1e-6
        }
    }

    @MainActor
    func testEveryDrawnPartOfAnEdgeThatRunsPastTheCameraIsPicked() async throws {
        for projection in ViewportProjectionMode.allCases {
            for section in [false, true] {
                let view = try makeView()
                let mesh = BoxPreview.make([beam], path: "/tmp/viewport-edge-picking.step")
                try await show(mesh, in: view, camera: closeUp(), projection: projection, section: section)
                let checked = try check(view, name: "\(projection) section \(section)")
                XCTAssertGreaterThan(checked.drawn, 100, "\(projection)")
                XCTAssertGreaterThan(checked.hidden, 20, "\(projection)")
                if projection == .perspective { XCTAssertGreaterThan(checked.behind, 20) }
            }
        }
    }

    @MainActor
    func testHoverClickAndTheAgentPickAnEdgeThatRunsPastTheCamera() async throws {
        let mesh = BoxPreview.make([beam], path: "/tmp/viewport-edge-picking.step")
        let camera = closeUp()
        let view = try makeView()
        try await show(mesh, in: view, camera: camera, projection: .perspective)
        let lens = try self.camera(of: view)
        XCTAssertLessThan(lens.project(SIMD3(250, -10, 10)).depth, -100)
        let shown = lens.project(SIMD3(-60, -10, 10)).screen
        let point = NSPoint(x: shown.x, y: shown.y)
        XCTAssertTrue(view.bounds.insetBy(dx: 20, dy: 20).contains(point))

        view.mouseMoved(with: try mouse(.mouseMoved, at: point))
        let hovered = view.makeFrame(width: 640, height: 480).seeds
        XCTAssertEqual(hovered.map(\.channel), [.hoveredEdge])
        var selections = [[CADFeatureID]]()
        view.onFeatureSelectionChanged = { selections.append($0) }
        view.mouseDown(with: try mouse(.leftMouseDown, at: point))
        XCTAssertEqual(selections, [[edge]])
        XCTAssertEqual(view.agentPick(at: point).feature, edge)

        // lad_pick looks through a camera of its own.
        let picks = try await CADAgentRenderer.pickWithMetadata(points: [CGPoint(x: point.x, y: 480 - point.y)], preview: mesh,
            projection: .perspective, width: 640, height: 480, camera: .reproducing(camera)).picks
        XCTAssertEqual(picks.map(\.feature), [edge])
    }

    /// The eye of a parallel view stands clear of the design as framed, but a
    /// part can move past it.
    @MainActor
    func testAnEdgeOfAPartMovedPastTheEyeOfAParallelViewIsPickedAheadOfIt() async throws {
        let view = try makeView()
        let mesh = BoxPreview.make([beam], path: "/tmp/viewport-edge-picking.step")
        var camera = CameraRig()
        camera.fit(bounds: beam, width: 640, height: 480)
        camera.yaw = -0.8
        camera.elevation = 0.4
        try await show(mesh, in: view, camera: camera, projection: .isometric)
        let moved = try self.camera(of: view).eye
        let pose: [Double] = [1, 0, 0, moved.x, 0, 1, 0, moved.y, 0, 0, 1, moved.z, 0, 0, 0, 1]
        view.update(mesh: mesh, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [],
                    projection: .isometric, solidTransforms: [0: pose])
        let lens = try self.camera(of: view)
        XCTAssertEqual(lens.eye, moved)
        for x in [-150.0, -80, -40] {
            let (screen, depth) = lens.project(moved + SIMD3(x, -10, 10))
            XCTAssertGreaterThan(depth, 0)
            XCTAssertEqual(view.feature(at: NSPoint(x: screen.x, y: screen.y)), edge)
        }
        for x in [40.0, 100, 200] {
            let (screen, depth) = lens.project(moved + SIMD3(x, -10, 10))
            XCTAssertLessThan(depth, 0)
            XCTAssertNotEqual(view.feature(at: NSPoint(x: screen.x, y: screen.y)), edge)
        }
    }

    /// Compares picking at many points of every edge with what a solid box shows.
    @MainActor
    private func check(_ view: CADSceneView, name: String) throws -> (drawn: Int, hidden: Int, behind: Int) {
        let camera = try camera(of: view)
        let plane = view.sectionPlane
        let image = NSBitmapImageRep(cgImage: try CADViewportCapture(view: view, width: 640, height: 480).image())
        func corner(_ index: Int) -> SIMD3<Double> { SIMD3((0..<3).map { beam[index >> $0 & 1 == 0 ? $0 : $0 + 3] }) }
        func kept(_ point: SIMD3<Double>) -> Bool { plane.map { $0.signedDistance(to: point) < 0 } ?? true }
        func visible(_ edge: Int, at point: SIMD3<Double>) -> Bool {
            kept(point) && BoxPreview.faces(ofEdge: edge).contains { camera.sees(BoxPreview.faceNormal($0), at: point) }
        }
        var samples = [(edge: Int, point: SIMD3<Double>, screen: SIMD2<Double>, depth: Double)]()
        for (edge, ends) in BoxPreview.edges.enumerated() {
            for step in 1..<500 {
                let point = simd_mix(corner(ends.0), corner(ends.1), SIMD3(repeating: Double(step) / 500))
                let (screen, depth) = camera.project(point)
                // Where the cut ends the edge, the pointer's reach covers both sides.
                if let plane, edge < 4 {
                    let end = camera.project(point - plane.normal * plane.signedDistance(to: point))
                    if end.depth > 0, simd_distance(end.screen, screen) < 9 { continue }
                }
                guard screen.x > 4, screen.y > 4, screen.x < 636, screen.y < 476 else { continue }
                samples.append((edge, point, screen, depth))
            }
        }
        let drawn = samples.filter { $0.depth > 0.05 && visible($0.edge, at: $0.point) }
        let corners = (0..<8).map { camera.project(corner($0)) }.filter { $0.depth > 0 }
        var counts = (drawn: 0, hidden: 0, behind: 0)
        var wrong = [String]()
        for sample in samples {
            let id = CADFeatureID(kind: .edge, solidIndex: 0, localIndex: sample.edge)
            let picked = view.feature(at: NSPoint(x: sample.screen.x, y: sample.screen.y))
            let place = "\(name): edge \(sample.edge) at \(sample.point), \(sample.screen), depth \(sample.depth)"
            // The same place on screen may show this edge itself, or another one nearby.
            let near = drawn.filter { simd_distance($0.screen, sample.screen) < 9 }
            if sample.depth > 0.05, visible(sample.edge, at: sample.point) {
                guard !corners.contains(where: { simd_distance($0.screen, sample.screen) < 14 }),
                      near.allSatisfy({ $0.edge == sample.edge }) else { continue }
                counts.drawn += 1
                if picked != id { wrong.append("\(place) is drawn but picks \(String(describing: picked?.id))") }
                if !isInk(image, at: sample.screen) { wrong.append("\(place) must be drawn") }
            } else if near.allSatisfy({ $0.edge != sample.edge }) {
                if sample.depth < 0 { counts.behind += 1 } else { counts.hidden += 1 }
                if picked == id { wrong.append("\(place) is not drawn but picked") }
            }
        }
        XCTAssertTrue(wrong.isEmpty, "\(wrong.count) wrong of \(counts): \(wrong.prefix(4).joined(separator: "\n"))")
        return counts
    }

    // MARK: Support

    @MainActor
    private func mouse(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                         context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
    }

    /// Closer than the fitted view, along the beam's upper front edge.
    private func closeUp() -> CameraRig {
        var rig = CameraRig()
        rig.fit(bounds: beam, width: 640, height: 480)
        rig.yaw = -0.12
        rig.elevation = 0.08
        rig.zoom(factor: 1.0 / 9, anchor: SIMD3(-60, -10, 10))
        return rig
    }

    @MainActor
    private func makeView() throws -> CADSceneView {
        _ = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        view.preparesRendererResources = false
        return view
    }

    @MainActor
    private func show(_ mesh: PreviewMesh, in view: CADSceneView, camera: CameraRig, projection: ViewportProjectionMode,
                      section: Bool = false) async throws {
        view.update(mesh: mesh, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [],
                    projection: projection)
        view.update(mesh: mesh, mode: .edges, grid: false, command: ViewportCommand(.view(camera, section: nil)),
                    selectedSolids: [], hiddenSolids: [], projection: projection, sectionEnabled: section)
        let ready = try await view.waitForCaptureResources(until: .now + .seconds(10))
        XCTAssertTrue(ready)
        XCTAssertTrue(view.hasRenderableGeometry)
        SCNTransaction.flush()
    }

    @MainActor
    private func camera(of view: CADSceneView) throws -> Camera {
        let node = try XCTUnwrap(view.pointOfView), lens = try XCTUnwrap(node.camera), pose = simd_double4x4(node.simdWorldTransform)
        func axis(_ column: SIMD4<Double>) -> SIMD3<Double> { SIMD3(column.x, column.y, column.z) }
        return Camera(eye: axis(pose.columns.3), right: axis(pose.columns.0), up: axis(pose.columns.1), forward: -axis(pose.columns.2),
                      extent: lens.usesOrthographicProjection ? lens.orthographicScale : tan(Double(lens.fieldOfView) * .pi / 360),
                      parallel: lens.usesOrthographicProjection, size: view.bounds.size)
    }

    private func isInk(_ image: NSBitmapImageRep, at screen: SIMD2<Double>) -> Bool {
        (-1...1).contains { dx in
            (-1...1).contains { dy in
                guard let color = image.colorAt(x: Int(screen.x) + dx, y: image.pixelsHigh - 1 - Int(screen.y) + dy)?
                    .usingColorSpace(.sRGB) else { return false }
                return max(color.redComponent, color.greenComponent, color.blueComponent) < 0.5
            }
        }
    }
}

private extension simd_double4x4 {
    init(_ matrix: simd_float4x4) {
        self.init(SIMD4<Double>(matrix.columns.0), SIMD4<Double>(matrix.columns.1),
                  SIMD4<Double>(matrix.columns.2), SIMD4<Double>(matrix.columns.3))
    }
}
