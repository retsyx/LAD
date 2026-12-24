import AppKit
import SceneKit
import XCTest
@testable import LAD

/// The edge where a face drawn from one closed spline meets itself at an
/// angle, such as the trailing edge of a wing, is an edge like any other. A
/// face that closes smoothly shows none.
final class ViewportCreaseTests: XCTestCase {
    private final class ScaledWindow: NSWindow {
        var scale: CGFloat = 1
        override var backingScaleFactor: CGFloat { scale }
    }

    /// A wing with its trailing edge along z at the origin, and a smooth oval
    /// bar that closes along z at (0, 16).
    private static let program = """
    half = math.radians(30)
    wing = cq.Edge.makeSpline([cq.Vector(*point) for point in [(0, 0), (-8, 2.4), (-14, 0), (-8, -2.4), (0, 0)]],
                              tangents=[cq.Vector(-math.cos(half), math.sin(half)), cq.Vector(math.cos(half), math.sin(half))])
    bar = cq.Edge.makeSpline([cq.Vector(*point) for point in [(0, 16), (-7, 20), (-14, 16), (-7, 12)]], periodic=True)
    result = cq.Compound.makeCompound([cq.Solid.extrudeLinear(cq.Wire.assembleEdges([edge]), [], cq.Vector(0, 0, 20))
                                       for edge in (wing, bar)])
    """

    @MainActor
    func testTrailingEdgeIsDrawnHoveredSelectedAndMeasured() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to build the wing.")
        }
        let service = EngineService()
        let spec = ModelSpec(title: "Wing", summary: "A wing and a smooth bar.", units: "mm", script: Self.program)
        let preview = try await service.buildPreview(spec, python: EngineService.defaultPython, threads: 2)
        defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: preview.stepPath).deletingLastPathComponent()) }
        let topology = try XCTUnwrap(preview.topology)
        let straight = topology.edges.filter { $0.type == "LINE" }
        XCTAssertEqual(straight.map(\.seam), [nil, true])
        let crease = try XCTUnwrap(straight.first).id

        let white = [0: PartColor(red: 1, green: 1, blue: 1), 1: PartColor(red: 1, green: 1, blue: 1)]
        let faded = white.mapValues { PartColor(red: $0.red, green: $0.green, blue: $0.blue, alpha: 0.5) }
        for (name, mode, colors, scale) in [("edges", ViewportDisplayMode.edges, white, 2.0), ("edges at 1x", .edges, white, 1),
                                            ("translucent", .translucent, white, 2), ("translucent at 1x", .translucent, white, 1),
                                            ("faded", .edges, faded, 2), ("faded at 1x", .edges, faded, 1)] {
            let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
            let window = ScaledWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.scale = scale
            window.isReleasedWhenClosed = false
            window.contentView = view
            defer { window.contentView = nil; window.close() }
            func ready() async throws {
                let deadline = ContinuousClock.now + .seconds(20)
                while view.isPreparingCaptureResources, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
                XCTAssertFalse(view.isPreparingCaptureResources)
            }
            func show(_ features: [CADFeatureID]) async throws {
                view.update(mesh: preview, mode: mode, grid: false, command: nil, selectedSolids: [], hiddenSolids: [],
                            projection: .perspective, solidColors: colors, selectedFeatures: features)
                try await ready()
            }
            func capture() async throws -> NSBitmapImageRep {
                let png = try await CADAgentRenderer.capturePNG(view: view)
                return try XCTUnwrap(NSBitmapImageRep(data: png))
            }
            func channels() -> [CADViewportFrame.SeedChannel] { view.makeFrame(width: 900, height: 600).seeds.map(\.channel) }
            func point(y: Double, z: Double) -> NSPoint {
                let point = view.projectPoint(SCNVector3(0, y, z))
                return NSPoint(x: point.x, y: point.y)
            }
            func hover(_ point: NSPoint) throws {
                view.mouseMoved(with: try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 0, pressure: 0)))
            }
            // The middle color of the line that covers a closing edge, and the
            // colors beside it, at heights clear of the rims.
            func samples(of image: NSBitmapImageRep, y: Double) throws -> [(line: NSColor, sides: [NSColor])] {
                let scale = CGFloat(image.pixelsWide) / view.bounds.width
                return try stride(from: 3.0, through: 17, by: 1).map { z in
                    let center = point(y: y, z: z)
                    func color(_ offset: CGFloat) throws -> NSColor {
                        try XCTUnwrap(image.colorAt(x: Int((center.x + offset) * scale), y: image.pixelsHigh - 1 - Int(center.y * scale))?
                            .usingColorSpace(.sRGB))
                    }
                    let line = try [-0.5, 0, 0.5].map { try color($0) }.min { $0.greenComponent < $1.greenComponent }
                    return (try XCTUnwrap(line), [try color(-7), try color(7)])
                }
            }

            try await show([])
            // Both closing edges face the camera, between the two sides of their face.
            try view.configureAgentView(named: "right", camera: .init(position: [60, 8, 40], target: [-5, 8, 10]))
            view.layout()
            try await ready()
            let plain = try await capture()
            for (line, sides) in try samples(of: plain, y: 0) {
                for side in sides { XCTAssertLessThan(line.greenComponent, side.greenComponent * 0.75, "The trailing edge must be drawn (\(name)).") }
            }
            for (line, sides) in try samples(of: plain, y: 16) {
                for side in sides { XCTAssertGreaterThan(line.greenComponent, side.greenComponent * 0.9, "A smooth closing shows no line (\(name)).") }
            }

            XCTAssertEqual(view.feature(at: point(y: 16, z: 10))?.kind, .face)
            let middle = point(y: 0, z: 10)
            XCTAssertEqual(view.feature(at: middle), crease)
            try hover(middle)
            XCTAssertEqual(channels(), [.hoveredEdge])
            let hovered = try await capture()
            try await show([crease])
            XCTAssertEqual(channels(), [.selectedEdge])
            let selected = try await capture()
            for (image, label) in [(hovered, "hovered"), (selected, "selected")] {
                for (before, after) in zip(try samples(of: plain, y: 0), try samples(of: image, y: 0)) {
                    XCTAssertGreaterThan(after.line.redComponent, before.line.redComponent + 0.3, "The \(label) edge must stand out (\(name)).")
                }
            }
        }

        let report = try CADMeasurements.report(preview, features: [crease], solids: [])
        XCTAssertEqual(try XCTUnwrap(report.metrics.first { $0.id.hasSuffix(":length") }?.values.first), 20, accuracy: 1e-9)
        // The bar closes 16 mm beside the wing's trailing edge.
        let corner = try XCTUnwrap(topology.vertices.first { $0.id.solidIndex == 1 && abs($0.position[0]) < 1e-9 }).id
        let pair = try await service.measure(preview, features: [crease, corner], solids: [], python: EngineService.defaultPython, threads: 2)
        XCTAssertEqual(try XCTUnwrap(pair.metrics.first { $0.id == "pair:distance" }?.values.first), 16, accuracy: 1e-9)
    }
}
