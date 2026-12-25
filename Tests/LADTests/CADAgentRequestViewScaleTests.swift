import AppKit
import SceneKit
import XCTest
@testable import LAD

/// An image through a request view is drawn at the scale of the user's
/// display: its lines, labels and text are as large beside the design as in
/// the viewport, and a pick finds what the user's click there would.
final class CADAgentRequestViewScaleTests: XCTestCase {
    private final class ScaledWindow: NSWindow {
        var scale: CGFloat = 1
        override var backingScaleFactor: CGFloat { scale }
    }

    private let size = CGSize(width: 520, height: 390)

    /// Two overlapping boxes, which a section hatches, and one beside them.
    private let boxes = [[-14.0, -6, -8, 0, 6, 8], [-3, -5, -4, 6, 5, 4], [10, -6, -8, 16, 6, 0]]
    private let parts = ["Base", "Lid", "Pin"].enumerated().map { PartNode(id: $0.element, name: $0.element, solidIndices: [$0.offset]) }
    private let highlight = CADAgentHighlight(groups: [.init(label: "Pin", solids: [2])],
                                              dimensions: [.init(text: "Gap 4 mm", fromSolid: 1, from: [6, -5, -2], toSolid: 2, to: [10, -6, -2])])

    @MainActor
    func testAScreenshotAndItsPicksMatchTheViewportAtEveryScale() async throws {
        let preview = BoxPreview.make(boxes, path: "/session/request-view-scale")
        let selected = [CADFeatureID(kind: .edge, solidIndex: 0, localIndex: 1), CADFeatureID(kind: .vertex, solidIndex: 0, localIndex: 4)]
        let plane = try XCTUnwrap(CADSectionPlane(point: SIMD3(0, -1, 0), normal: SIMD3(0, -1, 0), cameraRight: SIMD3(1, 0, 0)))
        for scale in [1.0, 2] {
            for sectioned in [false, true] {
                let name = "scale \(scale), \(sectioned ? "cut" : "whole")"
                let live = CADSceneView(frame: NSRect(origin: .zero, size: size))
                let window = ScaledWindow(contentRect: live.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.scale = scale
                window.isReleasedWhenClosed = false
                window.contentView = live
                defer { window.contentView = nil; window.close() }
                live.update(mesh: preview, mode: .edges, grid: true, command: nil, selectedSolids: [], hiddenSolids: [], projection: .perspective,
                            selectedFeatures: selected, agentHighlight: highlight, sectionEnabled: sectioned)
                func ready() async throws {
                    for _ in 0..<1_000 where live.isPreparingCaptureResources { try await Task.sleep(for: .milliseconds(5)) }
                    XCTAssertFalse(live.isPreparingCaptureResources)
                }
                try await ready()
                try live.configureAgentView(named: "front", camera: CADAgentCamera(position: [-9, -50, 12], target: [1, 0, 0]))
                if sectioned { live.configureAgentSection(plane) }
                try await ready()
                XCTAssertEqual(live.bounds.size, size)
                let seen = try await CADAgentRenderer.captureWithMetadata(view: live)

                var view = ProjectRequestView.capture(revisionID: UUID(), preview: preview, nodes: parts, selectedSolids: [],
                    selectedNodeIDs: [], selectedFeatures: selected, viewport: live.requestViewport())
                XCTAssertEqual(view.viewport?.scale, scale)
                view.demonstration = demonstration()
                let tools = try tools(preview, view)
                defer { try? FileManager.default.removeItem(at: tools.folder) }
                let shown = try await tools.tools.handle(name: "lad_screenshot", arguments: ["requestView": view.id.uuidString])
                let user = try image(seen.png), agent = try image(XCTUnwrap(shown.image?.data))
                XCTAssertEqual([agent.pixelsWide, agent.pixelsHigh], [Int(size.width * scale), Int(size.height * scale)], name)
                XCTAssertEqual([user.pixelsWide, user.pixelsHigh], [agent.pixelsWide, agent.pixelsHigh], name)
                XCTAssertLessThan(try changedPixels(user, agent), 0.0005, "The screenshot is not what the user saw, \(name)")
                XCTAssertEqual(shown.metadata["viewportSize"] as? [Double], [size.width, size.height], name)
                XCTAssertEqual(shown.metadata["backingScaleFactor"] as? Double, scale, name)
                XCTAssertEqual(shown.metadata["width"] as? Int, agent.pixelsWide, name)

                // Every point of the image picks what a click there picks in the viewport.
                var points = [[Double]]()
                for y in stride(from: 7.0, to: size.height, by: 57) { for x in stride(from: 3.0, to: size.width, by: 66) { points.append([x, y]) } }
                // Beside the lower left corner of the base, and beside the edge above it.
                let projected = live.projectPoint(SCNVector3(-14, -6, -8)), corner = (x: Double(projected.x), y: Double(projected.y))
                points += [[corner.x - 7, size.height - corner.y + 7], [corner.x - 4, size.height - corner.y - 60]]
                let picked = try await tools.tools.handle(name: "lad_pick", arguments: ["requestView": view.id.uuidString, "artifactID": "current",
                    "points": points.map { [$0[0] * scale, $0[1] * scale] }])
                let picks = try XCTUnwrap(picked.metadata["picks"] as? [[String: Any]])
                XCTAssertEqual(picks.count, points.count)
                var found = Set<String>()
                for (point, pick) in zip(points, picks) {
                    let click = live.agentPick(at: NSPoint(x: point[0], y: size.height - point[1]))
                    XCTAssertEqual((pick["part"] as? [String: Any])?["solidIndex"] as? Int, click.solid, "\(point), \(name)")
                    XCTAssertEqual((pick["feature"] as? [String: Any])?["id"] as? String, click.feature?.id, "\(point), \(name)")
                    let surface = pick["surfacePoint"] as? [Double]
                    XCTAssertEqual(surface == nil, click.surfacePoint == nil, "\(point), \(name)")
                    if let surface, let expected = click.surfacePoint {
                        for axis in 0..<3 { XCTAssertEqual(surface[axis], expected[axis], accuracy: 1e-3, "\(point), \(name)") }
                    }
                    if let kind = click.feature?.kind { found.insert(kind.rawValue) }
                }
                XCTAssertTrue(found.isSuperset(of: sectioned ? ["edge", "vertex"] : ["face", "edge", "vertex"]), "\(found), \(name)")
            }
        }
    }

    /// The scale follows the image: a larger one enlarges what the user saw,
    /// and one LAD makes smaller for its size shrinks it.
    @MainActor
    func testTheScaleFollowsTheSizeOfTheImage() async throws {
        let preview = BoxPreview.make(boxes, path: "/session/request-view-size")
        func viewport(_ width: Double, _ height: Double, _ scale: Double) -> ProjectRequestViewport {
            ProjectRequestViewport(width: width, height: height, scale: scale, display: .edges, grid: true, orthographic: true,
                                   target: [1, 0, 0], yaw: -.pi / 2, elevation: 0.3, roll: 0, distance: 14 / CameraRig().tangent)
        }
        func render(_ viewport: ProjectRequestViewport, _ arguments: [String: Any] = [:]) async throws -> (image: NSBitmapImageRep, scale: Double?) {
            var view = ProjectRequestView(revisionID: UUID(), viewport: viewport)
            view.demonstration = demonstration()
            view.demonstration?.highlight = nil
            let tools = try tools(preview, view)
            defer { try? FileManager.default.removeItem(at: tools.folder) }
            let result = try await tools.tools.handle(name: "lad_render", arguments: arguments.merging(
                ["requestView": view.id.uuidString, "artifactID": "current"]) { $1 })
            return (try image(XCTUnwrap(result.image?.data)), result.metadata["backingScaleFactor"] as? Double)
        }
        let retina = try await render(viewport(520, 390, 2)), plain = try await render(viewport(520, 390, 1))
        XCTAssertEqual(try labelHeight(retina.image), 36, accuracy: 1)
        XCTAssertEqual(try labelHeight(plain.image), 18, accuracy: 1)

        // The same view at twice the size is what a display of twice the scale shows.
        let doubled = try await render(viewport(520, 390, 1), ["width": 1_040, "height": 780])
        XCTAssertLessThan(try changedPixels(doubled.image, retina.image), 0.0001)
        // In a smaller image labels stay as large as in one without a view.
        let small = try await render(viewport(1_040, 780, 2), ["width": 520, "height": 390])
        XCTAssertLessThan(try changedPixels(small.image, plain.image), 0.0001)
        XCTAssertEqual(small.scale, 1)

        // A display with more pixels than an image can have.
        let large = try await render(viewport(1_536, 1_152, 2))
        XCTAssertEqual([large.image.pixelsWide, large.image.pixelsHigh], [2_048, 1_536])
        XCTAssertEqual(try XCTUnwrap(large.scale), 4.0 / 3, accuracy: 1e-9)
        XCTAssertEqual(try labelHeight(large.image), 24, accuracy: 1)

        // Without the user's camera, the image is one of LAD's own.
        let own = try await render(viewport(520, 390, 2), ["omit": ["camera"], "view": "front"])
        XCTAssertEqual([own.image.pixelsWide, own.image.pixelsHigh], [1_024, 768])
        XCTAssertEqual(own.scale, 1)
        XCTAssertEqual(try labelHeight(own.image), 18, accuracy: 1)
    }

    // MARK: Support

    private func demonstration() -> ProjectRequestDemonstration {
        func part(_ index: Int) -> ProjectSelectedPart {
            ProjectSelectedPart(partID: parts[index].id, name: parts[index].name, path: [parts[index].name], solidIndex: index)
        }
        return ProjectRequestDemonstration(responseMessageID: UUID(), step: 0,
            highlight: [ProjectDemonstrationHighlightGroup(label: "Pin", parts: [part(2)])],
            dimensions: [ProjectDemonstrationDimension(label: "Gap", from: .init(part: part(1), point: [6, -5, -2]),
                                                       to: .init(part: part(2), point: [10, -6, -2]), value: 4)])
    }

    /// Tools whose current artifact is the version `view` shows.
    @MainActor
    private func tools(_ preview: PreviewMesh, _ view: ProjectRequestView) throws -> (tools: CADAgentTools, folder: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-request-view-scale-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let model = ModelSpec(title: "Boxes", summary: "", units: "mm", script: "result = None")
        var revision = ProjectRevision(model: model, preview: preview, parts: parts)
        revision.id = view.revisionID
        return (try CADAgentTools(directory: folder, python: "/missing/python", threads: 1, current: model, currentPreview: preview,
            engine: EngineService(), requestViews: [view], versions: ProjectVersionContext(revisions: [revision], selectedRevisionID: revision.id),
            partLayout: PartLayout(nodes: parts)), folder)
    }

    private func image(_ data: Data) throws -> NSBitmapImageRep { try XCTUnwrap(NSBitmapImageRep(data: data)) }

    /// The share of the pixels that differ visibly between two images.
    private func changedPixels(_ first: NSBitmapImageRep, _ second: NSBitmapImageRep) throws -> Double {
        guard [first.pixelsWide, first.pixelsHigh] == [second.pixelsWide, second.pixelsHigh] else { XCTFail("Different sizes"); return 1 }
        let a = try XCTUnwrap(first.bitmapData), b = try XCTUnwrap(second.bitmapData)
        XCTAssertEqual(first.samplesPerPixel, second.samplesPerPixel)
        var changed = 0
        for y in 0..<first.pixelsHigh {
            for x in 0..<first.pixelsWide {
                let p = a + y * first.bytesPerRow + x * first.samplesPerPixel, q = b + y * second.bytesPerRow + x * second.samplesPerPixel
                if (0..<3).contains(where: { abs(Int(p[$0]) - Int(q[$0])) > 12 }) { changed += 1 }
            }
        }
        return Double(changed) / Double(first.pixelsWide * first.pixelsHigh)
    }

    /// The height of the dimension's bubble in pixels: the tallest run of the agent color.
    private func labelHeight(_ image: NSBitmapImageRep) throws -> Double {
        let data = try XCTUnwrap(image.bitmapData)
        var tallest = 0
        for x in 0..<image.pixelsWide {
            var run = 0
            for y in 0..<image.pixelsHigh {
                let pixel = data + y * image.bytesPerRow + x * image.samplesPerPixel
                // 0.24, 0.80 and 0.95 of 255.
                let isAgent = zip(0..<3, [61, 204, 242]).allSatisfy { abs(Int(pixel[$0]) - $1) <= 6 }
                run = isAgent ? run + 1 : 0
                tallest = max(tallest, run)
            }
        }
        return Double(tallest)
    }
}
