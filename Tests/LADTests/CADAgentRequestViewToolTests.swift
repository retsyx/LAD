import AppKit
import XCTest
@testable import LAD

/// What lad_screenshot and lad_render draw through a request view: what the
/// user saw with the request, apart from what the agent's arguments replace.
final class CADAgentRequestViewToolTests: XCTestCase {
    private static let red = PartColor(red: 0.9, green: 0, blue: 0), blue = PartColor(red: 0, green: 0, blue: 0.9)

    /// A repair starts from the program LAD rejected, which the user never saw.
    @MainActor
    func testARepairsScreenshotShowsTheVersionTheUserSaw() async throws {
        try requireEngine()
        // A 10 mm cube around the middle of the view, which the rejected programs lack.
        let version = ProjectRevision(model: Self.model("result = cq.Workplane('XY').box(10, 10, 10)"))
        let view = ProjectRequestView(revisionID: version.id, viewport: Self.front)
        for rejected in ["raise ValueError('No design')", "result = cq.Workplane('XY').box(4, 4, 4).translate((15, 0, 0))"] {
            let root = try directory()
            defer { try? FileManager.default.removeItem(at: root) }
            let tools = try CADAgentTools(directory: root, python: EngineService.defaultPython, threads: 2, current: Self.model(rejected),
                currentPreview: nil, engine: EngineService(), requestViews: [view],
                versions: ProjectVersionContext(revisions: [version], selectedRevisionID: version.id))
            let shown = try await tools.handle(name: "lad_screenshot", arguments: ["requestView": view.id.uuidString])
            XCTAssertEqual(shown.metadata["source"] as? String, "The user's viewport when the request was made")
            let image = try bitmap(shown)
            XCTAssertTrue(try isDrawn(image, x: 0, z: 0), "The cube the user saw is missing.")
            XCTAssertFalse(try isDrawn(image, x: 15, z: 0), "The rejected program is drawn.")
        }
    }

    /// However far out the user zoomed, and however large the design is.
    @MainActor
    func testAScreenshotReproducesTheFarthestViewsOfTheUser() async throws {
        try requireEngine()
        // Half the side of the square that the view shows at the design, over the design's half width.
        for (half, zoomsOut) in [(5_000.0, true), (900_000, false)] {
            let version = ProjectRevision(model: Self.model("result = cq.Workplane('XY').box(\(2 * half), \(2 * half), \(2 * half))"))
            for orthographic in [false, true] {
                var rig = CameraRig()
                rig.usesOrthographicProjection = orthographic
                rig.fit(bounds: [-half, -half, -half, half, half, half], width: 400, height: 400)
                rig.yaw = -.pi / 2; rig.elevation = 0
                // Onto the front face, which leaves the target far behind the design.
                if zoomsOut { for _ in 0..<120 { rig.zoom(factor: 1.25, anchor: [0, -half, 0]) } }
                let view = ProjectRequestView(revisionID: version.id, viewport: ProjectRequestViewport(width: 400, height: 400, scale: 1,
                    display: .shaded, grid: false, orthographic: orthographic, target: [rig.target.x, rig.target.y, rig.target.z],
                    yaw: rig.yaw, elevation: rig.elevation, roll: rig.roll, distance: rig.distance))
                XCTAssertNoThrow(try view.validate())
                let root = try directory()
                defer { try? FileManager.default.removeItem(at: root) }
                let tools = try CADAgentTools(directory: root, python: EngineService.defaultPython, threads: 2, current: version.model,
                    currentPreview: nil, engine: EngineService(), requestViews: [view],
                    versions: ProjectVersionContext(revisions: [version], selectedRevisionID: version.id))
                let shown = try await tools.handle(name: "lad_screenshot", arguments: ["requestView": view.id.uuidString])
                let image = try bitmap(shown)
                // The front face is square to the view, and as wide as the projection makes it.
                let corner = rig.project([half, -half, half], width: 400, height: 400) - 200
                XCTAssertEqual(corner.x, corner.y, accuracy: 1e-6)
                XCTAssertGreaterThan(corner.x, zoomsOut ? 1.5 : 60)
                for inside in [-0.8, 0, 0.8] { XCTAssertTrue(try isDrawn(image, x: inside * corner.x / 10, z: inside * corner.x / 10)) }
                for outside in [-1, 1] {
                    let place = Double(outside) * (corner.x + 2) / 10
                    XCTAssertFalse(try isDrawn(image, x: place, z: 0))
                    XCTAssertFalse(try isDrawn(image, x: 0, z: place))
                }
            }
        }
    }

    /// Looks along +Y with 40 mm of the XZ plane from top to bottom.
    private static let front = ProjectRequestViewport(width: 400, height: 400, scale: 1, display: .shaded, grid: false,
        orthographic: true, target: [0, 0, 0], yaw: -.pi / 2, elevation: 0, roll: 0, distance: 20 / CameraRig().tangent)

    private static func model(_ script: String) -> ModelSpec {
        ModelSpec(title: "Design", summary: "", units: "mm", script: script)
    }

    /// The image's color at a point of the XZ plane that `front` shows.
    private func color(_ image: NSBitmapImageRep, x: Double, z: Double) throws -> NSColor {
        XCTAssertEqual([image.pixelsWide, image.pixelsHigh], [400, 400])
        return try XCTUnwrap(image.colorAt(x: Int(200 + 10 * x), y: Int(200 - 10 * z))?.usingColorSpace(.sRGB))
    }

    private func isDrawn(_ image: NSBitmapImageRep, x: Double, z: Double) throws -> Bool {
        let color = try color(image, x: x, z: z), background = try self.color(image, x: -19, z: 19)
        return abs(color.redComponent - background.redComponent) + abs(color.greenComponent - background.greenComponent)
            + abs(color.blueComponent - background.blueComponent) > 0.2
    }

    private func bitmap(_ result: CADAgentToolResult) throws -> NSBitmapImageRep {
        try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(result.image?.data)))
    }

    private func requireEngine() throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to build a request view's version.")
        }
    }

    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-request-view-tool-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}
