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

    /// printLayout and asBuilt each replace their own part of the view's pose, whichever value they have.
    @MainActor
    func testPrintingArgumentsReplaceOnlyWhatTheyNameInAPrintingView() async throws {
        try requireEngine()
        // Below z = 0, where the printing layout has every part. The slider is
        // built at x = -8 to -2 and stands 10 mm further.
        let revision = ProjectRevision(model: Self.model("""
        motion={'grounded':['base'],'connectors':[
            {'id':'a','part':'base','origin':[0,0,0],'xAxis':[0,1,0],'zAxis':[1,0,0]},
            {'id':'b','part':'slider','origin':[0,0,0],'xAxis':[0,1,0],'zAxis':[1,0,0]}],
            'joints':[{'id':'slide','type':'slider','parent':'a','child':'b','position':10,'limits':[0,20]}]}
        result=cq.Assembly(name='Slide',metadata={'lad_motion':motion})
        result.add(cq.Solid.makeBox(6,6,6).translate((-18,-3,-13)),name='Base',metadata={'lad_id':'base'})
        result.add(cq.Solid.makeBox(6,6,6).translate((-8,-3,-13)),name='Slider',metadata={'lad_id':'slider'})
        """))
        enum Pose: String { case layout, built, standing, recorded }
        func view(version: Bool? = nil, layout: Bool? = nil, slide: Double? = nil) -> ProjectRequestView {
            ProjectRequestView(revisionID: revision.id, jointPositions: slide.map { ["slide": $0] },
                               printVersion: version, printLayout: layout, viewport: Self.front)
        }
        let layout = view(version: true, layout: true), built = view(version: true), plain = view(layout: true), posed = view(slide: 16)
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let tools = try CADAgentTools(directory: root, python: EngineService.defaultPython, threads: 2, current: revision.model,
            currentPreview: nil, engine: EngineService(), requestViews: [layout, built, plain, posed],
            versions: ProjectVersionContext(revisions: [revision], selectedRevisionID: revision.id))
        let cases: [(ProjectRequestView, [String: Any], Pose)] = [
            (layout, [:], .layout), (layout, ["printLayout": false], .built), (layout, ["asBuilt": false], .layout),
            (layout, ["printLayout": false, "asBuilt": false], .standing), (layout, ["asBuilt": true], .built),
            (layout, ["asBuilt": true, "printLayout": false], .built), (layout, ["printLayout": true], .layout),
            (layout, ["jointPositions": ["slide": 16]], .recorded), (layout, ["omit": ["pose"]], .standing),
            (layout, ["omit": ["pose"], "printLayout": false], .standing),
            (built, [:], .built), (built, ["printLayout": false], .built), (built, ["asBuilt": false], .standing),
            (built, ["printLayout": true], .layout), (built, ["printLayout": true, "asBuilt": false], .layout),
            (plain, [:], .layout), (plain, ["printLayout": false], .standing), (plain, ["asBuilt": false], .layout),
            (posed, [:], .recorded), (posed, ["printLayout": false, "asBuilt": false], .recorded), (posed, ["asBuilt": true], .built),
            (posed, ["omit": ["pose"]], .standing)]
        for (view, arguments, pose) in cases {
            let name = "\([view.printVersion, view.printLayout]) \(arguments)"
            let shown = try await tools.handle(name: "lad_render", arguments: arguments.merging(
                ["artifactID": "current", "requestView": view.id.uuidString]) { $1 })
            XCTAssertEqual(shown.metadata["printLayout"] as? Bool, pose == .layout ? true : nil, name)
            XCTAssertEqual(shown.metadata["asBuilt"] as? Bool, pose == .built ? true : nil, name)
            XCTAssertEqual(shown.metadata["jointPositions"] as? [String: Double],
                           pose == .standing ? ["slide": 10] : pose == .recorded ? ["slide": 16] : nil, name)
            let image = try bitmap(shown)
            XCTAssertEqual(try isDrawn(image, x: 3, z: 3), pose == .layout, name)
            XCTAssertEqual(try isDrawn(image, x: -15, z: -10), pose != .layout, name)
            for (x, place) in [(-5.0, Pose.built), (3, .standing), (13, .recorded)] {
                XCTAssertEqual(try isDrawn(image, x: x, z: -10), pose == place, "\(name) at \(x)")
            }
            guard pose != .layout else { continue }
            // Picking looks at the same pose.
            let picked = try await tools.handle(name: "lad_pick", arguments: arguments.merging(
                ["artifactID": "current", "requestView": view.id.uuidString,
                 "points": [[150, 300], [230, 300], [330, 300]]]) { $1 })
            let picks = try XCTUnwrap(picked.metadata["picks"] as? [[String: Any]])
            XCTAssertEqual(picks.map { ($0["part"] as? [String: Any])?["partID"] as? String == "slider" },
                           [pose == .built, pose == .standing, pose == .recorded], name)
        }
    }

    /// The agent's highlight replaces the demonstration's highlight; what else it showed stays.
    @MainActor
    func testAnExplicitHighlightKeepsTheDemonstrationsTranslucentPartsAndDimensions() async throws {
        let fixture = try DemonstrationToolFixture()
        defer { fixture.remove() }
        let revision = ProjectRevision(model: fixture.model, preview: fixture.preview, parts: fixture.parts)
        func part(_ id: String, _ solid: Int) -> ProjectSelectedPart {
            ProjectSelectedPart(partID: id, name: id, path: [id], solidIndex: solid)
        }
        func recordedFace(_ id: String, _ solid: Int) -> ProjectSelectedFeature {
            ProjectSelectedFeature(id: CADFeatureID(kind: .face, solidIndex: solid, localIndex: 0), partID: id, partName: id,
                                   partPath: [id], anchor: ProjectSelectionAnchor(geometryType: "PLANE"))
        }
        // From the left, the translucent base covers the lid, 2 mm behind it.
        func viewport(yaw: Double) -> ProjectRequestViewport {
            var viewport = Self.front
            viewport.yaw = yaw; viewport.distance /= 4
            return viewport
        }
        let shown = ProjectRequestDemonstration(responseMessageID: UUID(), step: 0,
            highlight: [ProjectDemonstrationHighlightGroup(label: "Shown", features: [recordedFace("base", 0)])], ghostedPartIDs: ["base"],
            dimensions: [ProjectDemonstrationDimension(label: "Gap",
                from: ProjectDemonstrationDimension.End(part: part("base", 0), point: [-1, 0, 0]),
                to: ProjectDemonstrationDimension.End(part: part("lid", 1), point: [1, 0, 0]), value: 2)])
        let left = ProjectRequestView(revisionID: revision.id, jointPositions: ["slide": 0], viewport: viewport(yaw: .pi), demonstration: shown)
        var front = left
        front.id = UUID(); front.viewport = viewport(yaw: -.pi / 2)
        // The same view of a version with other geometry.
        let older = ProjectRevision(model: Self.model("result = None"), parts: fixture.parts)
        var olderView = left
        olderView.id = UUID(); olderView.revisionID = older.id
        let tools = try CADAgentTools(directory: fixture.directory, python: "/missing/python", threads: 1, current: fixture.model,
            currentPreview: fixture.preview, engine: EngineService(), requestViews: [left, front, olderView],
            versions: ProjectVersionContext(revisions: [revision, older], selectedRevisionID: revision.id),
            partLayout: PartLayout(nodes: fixture.parts), partColors: ["base": Self.blue, "lid": Self.red])
        func render(_ view: ProjectRequestView, _ arguments: [String: Any]) async throws
            -> (metadata: [String: Any], image: NSBitmapImageRep) {
            let result = try await tools.handle(name: "lad_render", arguments: arguments.merging(
                ["artifactID": "current", "requestView": view.id.uuidString]) { $1 })
            return (result.metadata, try bitmap(result))
        }
        func ghosted(_ metadata: [String: Any]) -> [Int]? { metadata["ghostedSolidIndices"] as? [Int] }
        func dimensions(_ metadata: [String: Any]) -> [String]? { (metadata["dimensions"] as? [[String: Any]])?.compactMap { $0["shows"] as? String } }
        func labels(_ metadata: [String: Any]) -> [String?]? { (metadata["highlight"] as? [[String: Any]])?.map { $0["label"] as? String } }
        func unmapped(_ metadata: [String: Any]) -> [String: [String]]? { (metadata["requestView"] as? [String: Any])?["unmapped"] as? [String: [String]] }
        let lid: [String: Any] = ["highlight": [["label": "Lid", "parts": ["lid"]]]]

        let behind = try await render(left, lid)
        XCTAssertEqual(ghosted(behind.metadata), [0])
        XCTAssertEqual(labels(behind.metadata), ["Lid"], "The recorded groups are replaced.")
        XCTAssertEqual(dimensions(behind.metadata), ["Gap 2 mm"])
        XCTAssertNil(unmapped(behind.metadata))
        XCTAssertGreaterThan(try color(behind.image, x: 5, z: -2.5).greenComponent, 0.35, "The highlighted lid shows through the base.")
        let gap = try await render(front, lid)
        XCTAssertTrue(try isDrawn(gap.image, x: 0, z: 0), "The dimension between the parts is drawn.")

        // Without the demonstration only the agent's own highlight is left.
        let omitted = try await render(left, lid.merging(["omit": ["demonstration"]]) { $1 })
        XCTAssertNil(ghosted(omitted.metadata))
        XCTAssertNil(dimensions(omitted.metadata))
        XCTAssertEqual(labels(omitted.metadata), ["Lid"])
        XCTAssertLessThan(try color(omitted.image, x: 5, z: -2.5).greenComponent, 0.25)

        // A translucent part the agent highlights is there to be seen.
        let housing = try await render(left, ["highlight": [["parts": ["base"]]]])
        XCTAssertNil(ghosted(housing.metadata))
        XCTAssertEqual(dimensions(housing.metadata), ["Gap 2 mm"])

        let face = try await render(left, ["highlight": [["features": [["kind": "face", "solidIndex": 0, "localIndex": 0]]]]])
        XCTAssertEqual(ghosted(face.metadata), [0], "A highlighted face shows on a translucent part.")

        // The distance is that of the recorded pose.
        let moved = try await render(front, lid.merging(["jointPositions": ["slide": 2]]) { $1 })
        XCTAssertEqual(ghosted(moved.metadata), [0])
        XCTAssertNil(dimensions(moved.metadata))
        XCTAssertEqual(unmapped(moved.metadata), ["demonstrationDimensions": ["Gap 2 mm"]])
        let same = try await render(front, lid.merging(["jointPositions": ["slide": 0]]) { $1 })
        XCTAssertEqual(dimensions(same.metadata), ["Gap 2 mm"])

        let mapped = try await render(olderView, lid)
        XCTAssertEqual(ghosted(mapped.metadata), [0])
        XCTAssertEqual(unmapped(mapped.metadata), ["demonstrationDimensions": ["Gap 2 mm"]], "The replaced groups are not reported.")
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
