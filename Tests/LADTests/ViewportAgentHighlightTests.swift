import AppKit
import Metal
import SceneKit
import XCTest
@testable import LAD

/// The agent highlight draws parts and features in the agent color beneath
/// the user's selection, ghosted parts turn translucent, and labelled groups
/// get callouts, in the viewport and in agent renders. None of it changes
/// picking or the selection. Every check reads pixels of production captures.
final class ViewportAgentHighlightTests: XCTestCase {
    private let leftFace = CADFeatureID(kind: .face, solidIndex: 0, localIndex: 0)

    @MainActor
    func testHighlightedPartTakesTheAgentColorAndTheSelectionWins() async throws {
        let preview = twoPlates()
        let plain = try await render(preview)
        let agent = try await render(preview, highlight: [.init(solids: [0])])
        let selected = try await render(preview, selected: [0])
        let both = try await render(preview, selected: [0], highlight: [.init(solids: [0])])
        let left = try pixel(agent, -4, 0), right = try pixel(agent, 4, 0)
        XCTAssertTrue(isAgentColored(left), "The highlighted part must take the agent color, got \(left).")
        XCTAssertLessThan(difference(right, try pixel(plain, 4, 0)), 0.01, "Other parts must keep their color.")
        XCTAssertLessThan(difference(try pixel(both, -4, 0), try pixel(selected, -4, 0)), 0.01,
                          "The user's selection must win where both apply.")
        XCTAssertGreaterThan(cyanOutlinePixels(agent), 20, "The highlighted part must have an agent-colored outline.")
        XCTAssertEqual(cyanOutlinePixels(both), 0, "A selected part shows only the selection outline.")
    }

    @MainActor
    func testHighlightedFaceTakesTheAgentColorBeneathTheSelection() async throws {
        let preview = plateWithTwoFaces()
        let plain = try await render(preview)
        let agent = try await render(preview, highlight: [.init(features: [leftFace])])
        let selected = try await render(preview, features: [leftFace])
        let both = try await render(preview, features: [leftFace], highlight: [.init(features: [leftFace])])
        let onSelectedPart = try await render(preview, selected: [0], highlight: [.init(features: [leftFace])])
        let partSelected = try await render(preview, selected: [0])
        XCTAssertTrue(isAgentColored(try pixel(agent, -1, 0)), "The highlighted face must take the agent color.")
        XCTAssertLessThan(difference(try pixel(agent, 1, 0), try pixel(plain, 1, 0)), 0.01, "The other face must keep its color.")
        XCTAssertLessThan(difference(try pixel(both, -1, 0), try pixel(selected, -1, 0)), 0.01,
                          "A selected face shows the selection, not the agent highlight.")
        XCTAssertLessThan(try largestDifference(onSelectedPart, partSelected), 0.01,
                          "Agent features on a selected part give way to the part's selection.")
    }

    @MainActor
    func testAgentHighlightLeavesPickingAndSelectionUnchanged() async throws {
        let preview = plateWithTwoFaces()
        let view = try await makeView(preview: preview)
        var selections = 0
        view.onSelectionChanged = { _ in selections += 1 }
        view.onFeatureSelectionChanged = { _ in selections += 1 }
        let projected = view.projectPoint(SCNVector3(-1, 0, 0))
        let point = NSPoint(x: CGFloat(projected.x), y: CGFloat(projected.y))
        let before = view.feature(at: point)
        XCTAssertEqual(before, leftFace)
        view.update(mesh: preview, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [],
                    agentHighlight: CADAgentHighlight(groups: [.init(label: "A", solids: [0], features: [leftFace])]),
                    ghostedSolids: [0])
        XCTAssertEqual(view.feature(at: point), before, "Highlighted geometry must pick exactly as before.")
        XCTAssertEqual(selections, 0, "Highlighting must never report a selection.")
        let metadata = view.agentCaptureMetadata
        XCTAssertEqual(metadata["selectedSolidIndices"] as? [Int], [])
        XCTAssertEqual((metadata["selectedFeatures"] as? [Any])?.count, 0)
    }

    @MainActor
    func testGhostedPartTurnsTranslucentWithoutChangingItsColor() async throws {
        let preview = nestedBoxes()
        let red = PartColor(red: 0.85, green: 0.10, blue: 0.15), blue = PartColor(red: 0.10, green: 0.25, blue: 0.90)
        let opaque = try await render(preview, colors: [0: red, 1: blue], view: "front")
        let ghosted = try await render(preview, colors: [0: red, 1: blue], ghosted: [0], view: "front")
        let center = try pixel(opaque, 0, 0), revealed = try pixel(ghosted, 0, 0)
        XCTAssertGreaterThan(revealed.blueComponent, center.blueComponent + 0.1, "A ghosted shell must reveal the part inside it.")
        let partial = try await render(preview, colors: [0: red.with(alpha: CADSceneView.ghostOpacity), 1: blue], view: "front")
        XCTAssertLessThan(try largestDifference(ghosted, partial), 0.01, "Ghosting draws the part at the ghost opacity.")
        let alreadyClear = try await render(preview, colors: [0: red.with(alpha: 0.1), 1: blue], ghosted: [0], view: "front")
        let clear = try await render(preview, colors: [0: red.with(alpha: 0.1), 1: blue], view: "front")
        XCTAssertLessThan(try largestDifference(alreadyClear, clear), 0.01, "Ghosting never makes a part more opaque.")
    }

    @MainActor
    func testLabelledGroupsGetCalloutsInTheViewportAndInRenders() async throws {
        let preview = twoPlates()
        let view = try await makeView(preview: preview)
        let highlight = CADAgentHighlight(groups: [.init(label: "A", solids: [0]), .init(solids: [1])])
        view.update(mesh: preview, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [],
                    agentHighlight: highlight)
        let placements = view.agentCalloutPlacements(width: Double(view.bounds.width), height: Double(view.bounds.height))
        XCTAssertEqual(placements.map(\.label), ["A"], "Only labelled groups get callouts.")
        let centroid = view.projectPoint(SCNVector3(-4, 0, 0))
        XCTAssertEqual(placements[0].anchor.x, CGFloat(centroid.x), accuracy: 0.5)
        XCTAssertEqual(placements[0].anchor.y, CGFloat(centroid.y), accuracy: 0.5)
        let callout = try XCTUnwrap(view.subviews.compactMap { $0 as? CADAgentCalloutView }.first)
        XCTAssertEqual(callout.placements, placements)
        XCTAssertNil(callout.hitTest(NSPoint(x: placements[0].anchor.x, y: placements[0].anchor.y)),
                     "Callouts must never take the pointer from the viewport.")
        view.update(mesh: preview, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [0],
                    agentHighlight: highlight)
        XCTAssertTrue(view.agentCalloutPlacements(width: 400, height: 300).isEmpty, "A hidden group has no callout.")
        XCTAssertFalse(view.subviews.contains { $0 is CADAgentCalloutView })

        let labelled = try await render(preview, highlight: highlight.groups)
        let unlabelled = try await render(preview, highlight: [.init(solids: [0]), .init(solids: [1])])
        let edge = CGVector(dx: CADAgentCallout.leader.dx + 6, dy: CADAgentCallout.leader.dy)
        XCTAssertLessThan(difference(try pixel(labelled, -4, 0, offset: edge), CADAgentHighlight.color), 0.02,
                          "The render must draw the callout bubble in the agent color.")
        var changed = 0
        for dx in -8...8 {
            for dy in -8...8 {
                let offset = CGVector(dx: CADAgentCallout.leader.dx + CGFloat(dx), dy: CADAgentCallout.leader.dy + CGFloat(dy))
                if difference(try pixel(labelled, -4, 0, offset: offset), try pixel(unlabelled, -4, 0, offset: offset)) > 0.3 {
                    changed += 1
                }
            }
        }
        XCTAssertGreaterThan(changed, 10, "The callout's label must be drawn in the render.")

        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(CADAgentCallout.drawing(
            [.init(label: "B", anchor: CGPoint(x: 60, y: 40))], scale: 2, over: try XCTUnwrap(labelled.image.cgImage))))
        let dot = try XCTUnwrap(image.colorAt(x: 60, y: image.pixelsHigh - 1 - 40))
        let bubble = try XCTUnwrap(image.colorAt(x: 60 - 60 + 12, y: image.pixelsHigh - 1 - (40 + 52)))
        XCTAssertLessThan(difference(dot, CADAgentHighlight.color), 0.02, "The callout marks its anchor.")
        XCTAssertLessThan(difference(bubble, CADAgentHighlight.color), 0.02, "Callout sizes scale with the image.")
    }

    /// Every callout looks the same whatever was drawn before it.
    @MainActor
    func testEveryCalloutIsDrawnInTheAgentColor() async throws {
        let blank = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 480, pixelsHigh: 160, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?.cgImage)
        let anchors = [CGPoint(x: 100, y: 40), CGPoint(x: 260, y: 40), CGPoint(x: 420, y: 40)]
        let dimension = CADAgentCallout.DimensionPlacement(text: "8 mm", start: CGPoint(x: 40, y: 130), end: CGPoint(x: 240, y: 130))
        let second = CADAgentCallout.DimensionPlacement(text: "9 mm", start: CGPoint(x: 260, y: 130), end: CGPoint(x: 460, y: 130))
        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(CADAgentCallout.drawing(
            anchors.map { .init(label: "Lid", anchor: $0) }, dimensions: [dimension, second], scale: 1, over: blank)))
        func color(_ point: CGPoint) throws -> NSColor {
            try XCTUnwrap(image.colorAt(x: Int(point.x), y: image.pixelsHigh - 1 - Int(point.y)))
        }
        let edge = CADAgentCallout.bubbleHeight / 2 - 2
        for anchor in anchors {
            XCTAssertLessThan(difference(try color(anchor), CADAgentHighlight.color), 0.02, "The dot at \(anchor)")
            let bubble = CGPoint(x: anchor.x + CADAgentCallout.leader.dx, y: anchor.y + CADAgentCallout.leader.dy + edge)
            XCTAssertLessThan(difference(try color(bubble), CADAgentHighlight.color), 0.02, "The bubble at \(anchor)")
        }
        for dimension in [dimension, second] {
            XCTAssertLessThan(difference(try color(dimension.start), CADAgentHighlight.color), 0.02, dimension.text)
            XCTAssertLessThan(difference(try color(dimension.end), CADAgentHighlight.color), 0.02, dimension.text)
            let bubble = CGPoint(x: (dimension.start.x + dimension.end.x) / 2, y: dimension.start.y + edge)
            XCTAssertLessThan(difference(try color(bubble), CADAgentHighlight.color), 0.02, dimension.text)
        }
    }

    @MainActor
    func testDimensionsDrawTheirValueBetweenTheirSolidsWherePlaced() async throws {
        let preview = twoPlates()
        let view = try await makeView(preview: preview)
        let dimension = CADAgentHighlight.Dimension(text: "Gap 4 mm", fromSolid: 0, from: SIMD3(-2, 0, 0),
                                                    toSolid: 1, to: SIMD3(2, 0, 0))
        let highlight = CADAgentHighlight(dimensions: [dimension])
        XCTAssertEqual(highlight.shownSolids, [0, 1], "A dimension's parts stay shown.")
        view.update(mesh: preview, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [],
                    agentHighlight: highlight)
        func screen(_ x: Double) -> CGPoint {
            let point = view.projectPoint(SCNVector3(x, 0, 0))
            return CGPoint(x: CGFloat(point.x), y: CGFloat(point.y))
        }
        var placements = view.agentDimensionPlacements(width: Double(view.bounds.width), height: Double(view.bounds.height))
        XCTAssertEqual(placements.map(\.text), ["Gap 4 mm"])
        XCTAssertEqual(placements[0].start.x, screen(-2).x, accuracy: 0.5)
        XCTAssertEqual(placements[0].end.x, screen(2).x, accuracy: 0.5)
        XCTAssertEqual(placements[0].end.y, screen(2).y, accuracy: 0.5)
        let overlay = try XCTUnwrap(view.subviews.compactMap { $0 as? CADAgentCalloutView }.first)
        XCTAssertEqual(overlay.dimensions, placements)
        XCTAssertNil(overlay.hitTest(placements[0].start), "Dimensions must never take the pointer from the viewport.")
        XCTAssertEqual(overlay.accessibilityValue() as? String, "Gap 4 mm", "VoiceOver reads what the overlay shows.")

        let moved: [Double] = [1, 0, 0, 3, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
        view.update(mesh: preview, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [],
                    agentHighlight: highlight, solidTransforms: [1: moved])
        placements = view.agentDimensionPlacements(width: Double(view.bounds.width), height: Double(view.bounds.height))
        XCTAssertEqual(placements[0].end.x, screen(5).x, accuracy: 0.5, "A dimension's end stays on its part where it is placed.")
        XCTAssertEqual(overlay.dimensions, placements)
        view.update(mesh: preview, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [1],
                    agentHighlight: highlight)
        XCTAssertTrue(view.agentDimensionPlacements(width: 400, height: 300).isEmpty, "A dimension to a hidden part is not drawn.")
        XCTAssertFalse(view.subviews.contains { $0 is CADAgentCalloutView })

        let drawn = try await render(preview, dimensions: [dimension])
        let plain = try await render(preview)
        XCTAssertLessThan(difference(try pixel(drawn, -2, 0), CADAgentHighlight.color), 0.02, "The render marks the first end.")
        XCTAssertLessThan(difference(try pixel(drawn, 2, 0), CADAgentHighlight.color), 0.02, "The render marks the second end.")
        let bubble = CGVector(dx: 0, dy: CADAgentCallout.bubbleHeight / 2 - 2)
        XCTAssertLessThan(difference(try pixel(drawn, 0, 0, offset: bubble), CADAgentHighlight.color), 0.02,
                          "The value's bubble sits at the middle of the line.")
        var changed = 0
        for dx in -12...12 {
            for dy in -4...4 {
                let offset = CGVector(dx: CGFloat(dx), dy: CGFloat(dy))
                if difference(try pixel(drawn, 0, 0, offset: offset), try pixel(plain, 0, 0, offset: offset)) > 0.3 { changed += 1 }
            }
        }
        XCTAssertGreaterThan(changed, 20, "The value must be drawn in the render.")
    }

    /// From close up a dimension's far end can be behind the camera. The rest
    /// of its line is still in view, with its value on the part that shows.
    @MainActor
    func testADimensionThatRunsPastTheCameraKeepsItsVisiblePart() async throws {
        let preview = twoPlates()
        let dimension = CADAgentHighlight.Dimension(text: "Gap 4 mm", fromSolid: 0, from: SIMD3(-2, 0, 0),
                                                    toSolid: 1, to: SIMD3(2, 0, 0))
        // Level with the line, beside it, and looking along it past its first end.
        let eye = SIMD3(0.0, 1, 0), target = SIMD3(-4.0, 0, 0)
        for reversed in [false, true] {
            let shown = reversed ? CADAgentHighlight.Dimension(text: dimension.text, fromSolid: 1, from: dimension.to,
                                                               toSolid: 0, to: dimension.from) : dimension
            let view = try await makeView(preview: preview)
            view.update(mesh: preview, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [],
                        agentHighlight: CADAgentHighlight(dimensions: [shown]))
            try view.configureAgentView(named: "top", camera: CADAgentCamera(position: [eye.x, eye.y, eye.z],
                                                                             target: [target.x, target.y, target.z]))
            let placement = try XCTUnwrap(view.agentDimensionPlacements(width: 400, height: 300).first)
            // The sight line is (-4, -1, 0)/√17. The near end is at depth
            // 9/√17, 2/√17 to the left of it; the line leaves the image
            // where that ratio reaches the half width.
            let halfWidth = tan(19 * Double.pi / 180) * 4 / 3
            let end = CGPoint(x: 200 - 200 * (2.0 / 9) / halfWidth, y: 150)
            let (near, far) = reversed ? (placement.end, placement.start) : (placement.start, placement.end)
            XCTAssertEqual(near.x, end.x, accuracy: 0.01)
            XCTAssertEqual(near.y, end.y, accuracy: 0.01)
            XCTAssertEqual(far.x, 0, accuracy: 0.01)
            XCTAssertEqual(far.y, 150, accuracy: 0.01)
            XCTAssertEqual(placement.marksStart, !reversed)
            XCTAssertEqual(placement.marksEnd, reversed, "The line does not end where it leaves the image.")
        }
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 400, pixelsHigh: 100, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        let drawn = NSBitmapImageRep(cgImage: try XCTUnwrap(CADAgentCallout.drawing([], dimensions: [
            .init(text: "8 mm", start: CGPoint(x: 100, y: 50), end: CGPoint(x: 300, y: 50), marksEnd: false)
        ], scale: 1, over: try XCTUnwrap(image?.cgImage))))
        // Just above the line, within a dot's radius.
        XCTAssertGreaterThan(try XCTUnwrap(drawn.colorAt(x: 100, y: 100 - 1 - 51)).alphaComponent, 0.5)
        XCTAssertLessThan(try XCTUnwrap(drawn.colorAt(x: 300, y: 100 - 1 - 51)).alphaComponent, 0.5)
    }

    @MainActor
    func testAgentLayerLiesBeneathTheSelectedLayer() throws {
        let scene = SCNScene()
        scene.background.contents = NSColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 1)
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.usesOrthographicProjection = true
        camera.camera?.orthographicScale = 2.4
        camera.camera?.zNear = 1; camera.camera?.zFar = 20
        camera.position = SCNVector3(0, 0, 10)
        scene.rootNode.addChildNode(camera)
        let device = try XCTUnwrap(ViewportPassTestRenderer.device)
        let source = ViewportPassTestRenderer.source(scene: scene, camera: camera)
        for translucent in [false, true] {
            var frame = CADViewportFrame(width: 256, height: 192, referenceHeight: 192, translucent: translucent,
                                         palette: CADSceneView.highlightPalette,
                                         seeds: [try ViewportPassTestRenderer.seeds([[-1.6, 0, 0, 1.6, 0, 0]], channel: .selectedEdge)])
            frame.agentSeeds = [try ViewportPassTestRenderer.seeds([[0, -1.2, 0, 0, 1.2, 0]], channel: .selectedEdge)]
            frame.highlightBounds = .full
            let renderer = SCNRenderer(device: device, options: nil)
            let image = NSBitmapImageRep(cgImage: try CADViewportCapture.image(of: frame, source: source, renderer: renderer))
            let shot = ViewportPassShot(image: image, renderer: renderer)
            let crossing = try shot.color(at: SCNVector3(0, 0, 0))
            let selectedAway = try shot.color(at: SCNVector3(0.8, 0, 0))
            let agentAway = try shot.color(at: SCNVector3(0, 0.8, 0))
            XCTAssertLessThan(difference(crossing, selectedAway), 0.02, "The selection must win where it crosses the agent highlight.")
            XCTAssertTrue(isAgentColored(agentAway), "The agent seed must draw in the agent color, got \(agentAway).")
            let agentOnly = CADViewportFrame(width: 256, height: 192, referenceHeight: 192, translucent: translucent,
                palette: CADSceneView.highlightPalette, agentSeeds: frame.agentSeeds, highlightBounds: .full)
            let alone = NSBitmapImageRep(cgImage: try CADViewportCapture.image(of: agentOnly, source: source, renderer: renderer))
            XCTAssertTrue(isAgentColored(try ViewportPassShot(image: alone, renderer: renderer).color(at: SCNVector3(0, 0, 0))),
                          "An agent highlight draws without any user highlight.")
        }
    }

    // MARK: Support

    @MainActor
    private func makeView(preview: PreviewMesh) async throws -> CADSceneView {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal is required for highlight pixel tests.") }
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.update(mesh: preview, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [])
        try view.configureAgentView(named: "top")
        let deadline = ContinuousClock.now + .seconds(10)
        while view.isPreparingResources, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(view.isPreparingResources)
        return view
    }

    private struct Shot {
        let image: NSBitmapImageRep
        let projection: AssemblyGrabProjection
    }

    @MainActor
    private func render(_ preview: PreviewMesh, selected: Set<Int> = [], features: [CADFeatureID] = [],
                        highlight: [CADAgentHighlight.Group] = [], dimensions: [CADAgentHighlight.Dimension] = [],
                        colors: [Int: PartColor] = [:], ghosted: Set<Int> = [],
                        view name: String = "top") async throws -> Shot {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal is required for highlight pixel tests.") }
        let captured = try await CADAgentRenderer.renderWithMetadata(preview: preview, view: name, projection: .isometric,
            solidColors: colors, width: 400, height: 300, selectedSolids: selected, selectedFeatures: features,
            agentHighlight: CADAgentHighlight(groups: highlight, dimensions: dimensions), ghostedSolids: ghosted)
        let image = try XCTUnwrap(NSBitmapImageRep(data: captured.png))
        let transform = try XCTUnwrap(captured.metadata["cameraTransform"] as? [Double])
        let scale = try XCTUnwrap(captured.metadata["orthographicScale"] as? Double)
        // Column-major camera axes and position, orthographic.
        let right = SIMD3(transform[0], transform[1], transform[2]) / (scale * 400 / 300)
        let up = SIMD3(transform[4], transform[5], transform[6]) / scale
        let position = SIMD3(transform[12], transform[13], transform[14])
        let matrix = [right.x, right.y, right.z, -simd_dot(right, position), up.x, up.y, up.z, -simd_dot(up, position),
                      0, 0, 0, 0, 0, 0, 0, 1]
        return Shot(image: image, projection: AssemblyGrabProjection(worldToClip: matrix, viewportSize: [400, 300]))
    }

    private func pixel(_ shot: Shot, _ x: Double, _ y: Double, depth: Double = 0, offset: CGVector = .zero) throws -> NSColor {
        let screen = try XCTUnwrap(shot.projection.screen(SIMD3(x, y, depth)))
        let column = Int((screen.x + offset.dx).rounded(.down)), row = shot.image.pixelsHigh - 1 - Int((screen.y + offset.dy).rounded(.down))
        return try XCTUnwrap(shot.image.colorAt(x: column, y: row))
    }

    private func isAgentColored(_ color: NSColor) -> Bool {
        color.blueComponent > color.redComponent + 0.25 && color.greenComponent > color.redComponent + 0.2
    }

    /// Strongly agent-colored pixels on the image border rows of the parts.
    private func cyanOutlinePixels(_ shot: Shot) -> Int {
        var count = 0
        for y in 0..<shot.image.pixelsHigh {
            for x in 0..<shot.image.pixelsWide {
                guard let color = shot.image.colorAt(x: x, y: y) else { continue }
                if difference(color, CADAgentHighlight.color) < 0.08 { count += 1 }
            }
        }
        return count
    }

    private func largestDifference(_ a: Shot, _ b: Shot) throws -> CGFloat {
        var largest: CGFloat = 0
        for y in stride(from: 0, to: a.image.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: a.image.pixelsWide, by: 2) {
                let first = try XCTUnwrap(a.image.colorAt(x: x, y: y)), second = try XCTUnwrap(b.image.colorAt(x: x, y: y))
                largest = max(largest, difference(first, second))
            }
        }
        return largest
    }

    /// Compares sRGB component values; captured pixels hold sRGB values
    /// whatever color space their bitmap reports.
    private func difference(_ a: NSColor, _ b: NSColor) -> CGFloat {
        func rgb(_ color: NSColor) -> NSColor {
            color.colorSpace.colorSpaceModel == .rgb ? color : color.usingColorSpace(.sRGB) ?? color
        }
        let first = rgb(a), second = rgb(b)
        return max(abs(first.redComponent - second.redComponent), abs(first.greenComponent - second.greenComponent),
                   abs(first.blueComponent - second.blueComponent))
    }

    /// Two square plates facing +Z, each a part with one face.
    private func twoPlates() -> PreviewMesh {
        var preview = PreviewMesh(vertices: [[-6, -2, 0], [-2, -2, 0], [-2, 2, 0], [-6, 2, 0],
                                             [2, -2, 0], [6, -2, 0], [6, 2, 0], [2, 2, 0]],
                                  triangles: [[0, 1, 2], [0, 2, 3], [4, 5, 6], [4, 6, 7]], edges: [],
                                  bounds: [-6, -2, 0, 6, 2, 0], volume: 2, area: 32, solids: 2, faces: 2,
                                  buildSeconds: 0, threads: 1, stepPath: "/tmp/viewport-agent-highlight-plates.step",
                                  triangleSolids: [0, 0, 1, 1])
        preview.topology = CADTopology(vertices: [], edges: [], faces: [], parts: [
            CADPart(solidIndex: 0, area: 16, volume: 1, bounds: [-6, -2, 0, -2, 2, 0], centroid: [-4, 0, 0]),
            CADPart(solidIndex: 1, area: 16, volume: 1, bounds: [2, -2, 0, 6, 2, 0], centroid: [4, 0, 0])
        ])
        return preview
    }

    /// A finely triangulated plate whose halves are two planar faces of one part.
    private func plateWithTwoFaces(divisions: Int = 24) -> PreviewMesh {
        var vertices = [[Double]](), triangles = [[Int]](), faces = [Int]()
        for row in 0...divisions {
            for column in 0...divisions {
                vertices.append([-2 + 4 * Double(column) / Double(divisions), -2 + 4 * Double(row) / Double(divisions), 0])
            }
        }
        for row in 0..<divisions {
            for column in 0..<divisions {
                let corner = row * (divisions + 1) + column, above = corner + divisions + 1
                triangles += [[corner, corner + 1, above + 1], [corner, above + 1, above]]
                faces += Array(repeating: column < divisions / 2 ? 0 : 1, count: 2)
            }
        }
        var preview = PreviewMesh(vertices: vertices, triangles: triangles, edges: [], bounds: [-2, -2, 0, 2, 2, 0],
                                  volume: 1, area: 16, solids: 1, faces: 2, buildSeconds: 0, threads: 1,
                                  stepPath: "/tmp/viewport-agent-highlight-faces.step",
                                  triangleSolids: Array(repeating: 0, count: triangles.count))
        func face(_ local: Int, center: [Double]) -> CADFace {
            CADFace(id: CADFeatureID(kind: .face, solidIndex: 0, localIndex: local), type: "PLANE", area: 8, center: center,
                    normal: [0, 0, 1])
        }
        preview.topology = CADTopology(vertices: [], edges: [], faces: [face(0, center: [-1, 0, 0]), face(1, center: [1, 0, 0])],
                                       parts: [CADPart(solidIndex: 0, area: 16, volume: 1, bounds: [-2, -2, 0, 2, 2, 0],
                                                       centroid: [0, 0, 0])])
        preview.triangleFaces = faces
        return preview
    }

    /// A 4 mm box (solid 0) enclosing a 2 mm box (solid 1).
    private func nestedBoxes() -> PreviewMesh {
        let triangles = [[0, 2, 1], [0, 3, 2], [4, 5, 6], [4, 6, 7],
                         [0, 1, 5], [0, 5, 4], [1, 2, 6], [1, 6, 5],
                         [2, 3, 7], [2, 7, 6], [3, 0, 4], [3, 4, 7]]
        func vertices(_ s: Double) -> [[Double]] {
            [[-s, -s, -s], [s, -s, -s], [s, s, -s], [-s, s, -s], [-s, -s, s], [s, -s, s], [s, s, s], [-s, s, s]]
        }
        return PreviewMesh(vertices: vertices(2) + vertices(1), triangles: triangles + triangles.map { $0.map { $0 + 8 } },
                           edges: [], bounds: [-2, -2, -2, 2, 2, 2], volume: 72, area: 120, solids: 2, faces: 12,
                           buildSeconds: 0, threads: 1, stepPath: "/tmp/viewport-agent-highlight-boxes.step",
                           triangleSolids: [Int](repeating: 0, count: 12) + [Int](repeating: 1, count: 12))
    }
}

private extension PartColor {
    func with(alpha: Double) -> PartColor { PartColor(red: red, green: green, blue: blue, alpha: alpha) }
}
