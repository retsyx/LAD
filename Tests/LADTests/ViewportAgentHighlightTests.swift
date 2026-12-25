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
            [.init(label: "B", anchor: CGPoint(x: 160, y: 40))], scale: 2, over: try XCTUnwrap(labelled.image.cgImage))))
        let dot = try XCTUnwrap(image.colorAt(x: 160, y: image.pixelsHigh - 1 - 40))
        let bubble = try XCTUnwrap(image.colorAt(x: 160 - 60 + 12, y: image.pixelsHigh - 1 - (40 + 52)))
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

    /// Anchors at and near every edge and corner of a small drawing, and in its middle.
    private static let small = CGSize(width: 240, height: 160)
    private static let anchors = [0.0, 20, 130, 237, 240].flatMap { x in
        [0.0, 3, 80, 122, 130, 140, 160].map { y in CGPoint(x: x, y: y) }
    }

    /// A callout whose bubble would cross the edge is moved inside, where all
    /// of it can be read, with its leader on its anchor. All others stay.
    @MainActor
    func testACalloutNearAnEdgeIsDrawnInside() throws {
        for scale in [1.0, 2] {
            for label in ["A", "Lid", "Mounting plate, lower one"] {
                let open = try CalloutImage([.init(label: label, anchor: CGPoint(x: 300 * scale, y: 100 * scale))],
                                            size: CGSize(width: 500, height: 200), scale: scale)
                let text = try XCTUnwrap(open.text)
                for anchor in Self.anchors {
                    let name = "\(label) at \(anchor), scale \(scale)"
                    let placement = CADAgentCallout.Placement(label: label, anchor: CGPoint(x: anchor.x * scale, y: anchor.y * scale))
                    let drawn = try CalloutImage([placement], size: Self.small, scale: scale)
                    XCTAssertEqual(drawn.ink, open.ink, accuracy: open.ink * 0.03, "All of the label is there: \(name)")
                    guard let place = drawn.text else { XCTFail("No label: \(name)"); continue }
                    // The bubble has 5 pt beside its text, and is 18 pt high.
                    XCTAssertGreaterThan(place.minX, 4, name)
                    XCTAssertLessThan(place.maxX, 236, name)
                    XCTAssertGreaterThan(place.midY, 8, name)
                    XCTAssertLessThan(place.midY, 152, name)
                    drawn.checkLeader(from: anchor, name)
                    let usual = text.offsetBy(dx: anchor.x - 300, dy: anchor.y - 100)
                    if usual.minX > 6, usual.maxX < 234, usual.midY < 150 {
                        XCTAssertEqual(place.midX, usual.midX, accuracy: 0.6, "It fits at its usual place: \(name)")
                        XCTAssertEqual(place.midY, usual.midY, accuracy: 0.6, "It fits at its usual place: \(name)")
                    } else {
                        // No farther than it must, or on the other side of its anchor.
                        XCTAssertEqual(place.midX, min(max(usual.midX, 5 + text.width / 2), 235 - text.width / 2), accuracy: 1.1, name)
                        XCTAssertLessThanOrEqual(abs(place.midY - anchor.y), 27.5, name)
                    }
                }
            }
        }
    }

    /// What is anchored outside the drawing is drawn as if it went on there.
    @MainActor
    func testACalloutAnchoredOutsideKeepsItsPlace() throws {
        let size = CGSize(width: 400, height: 300), larger = CGSize(width: 800, height: 700)
        for anchor in [CGPoint(x: -4, y: 150), CGPoint(x: 404, y: 150), CGPoint(x: 410, y: 290), CGPoint(x: 200, y: -8), CGPoint(x: 200, y: 304)] {
            let shift = CGVector(dx: 200, dy: 200), far = CGPoint(x: anchor.x + shift.dx, y: anchor.y + shift.dy)
            let line = CGVector(dx: 70, dy: 3)
            func dimension(_ middle: CGPoint) -> CADAgentCallout.DimensionPlacement {
                .init(text: "8 mm", start: CGPoint(x: middle.x - line.dx, y: middle.y - line.dy),
                      end: CGPoint(x: middle.x + line.dx, y: middle.y + line.dy))
            }
            for (inside, outside) in [(try CalloutImage([.init(label: "Lid", anchor: anchor)], size: size, scale: 1),
                                       try CalloutImage([.init(label: "Lid", anchor: far)], size: larger, scale: 1)),
                                      (try CalloutImage(dimensions: [dimension(anchor)], size: size, scale: 1),
                                       try CalloutImage(dimensions: [dimension(far)], size: larger, scale: 1))] {
                var changed = 0
                for y in 0..<300 {
                    for x in 0..<400 where difference(try inside.color(CGPoint(x: x, y: y)),
                                                      try outside.color(CGPoint(x: x + 200, y: y + 200))) > 0.02 { changed += 1 }
                }
                XCTAssertEqual(changed, 0, "\(anchor)")
            }
        }
    }

    /// A dimension's value is moved inside too, without hiding where the line ends.
    @MainActor
    func testADimensionsValueNearAnEdgeIsDrawnInside() throws {
        for scale in [1.0, 2] {
            for text in scale == 1 ? ["8 mm", "Clearance 12.5 mm"] : ["Clearance 12.5 mm"] {
                let open = try CalloutImage(dimensions: [.init(text: text, start: CGPoint(x: 50, y: 100), end: CGPoint(x: 950, y: 100))],
                                            size: CGSize(width: 1_000, height: 200), scale: scale)
                for line in [CGVector(dx: 80, dy: 0), CGVector(dx: 0, dy: 80), CGVector(dx: 6, dy: 0),
                             CGVector(dx: 45, dy: 45)] {
                    for middle in Self.anchors {
                        let name = "\(text) at \(middle) along \(line), scale \(scale)"
                        let start = CGPoint(x: middle.x - line.dx, y: middle.y - line.dy)
                        let end = CGPoint(x: middle.x + line.dx, y: middle.y + line.dy)
                        let placement = CADAgentCallout.DimensionPlacement(text: text, start: CGPoint(x: start.x * scale, y: start.y * scale),
                                                                           end: CGPoint(x: end.x * scale, y: end.y * scale))
                        let drawn = try CalloutImage(dimensions: [placement], size: Self.small, scale: scale)
                        XCTAssertEqual(drawn.ink, open.ink, accuracy: open.ink * 0.03, "All of the value is there: \(name)")
                        guard let place = drawn.text else { XCTFail("No value: \(name)"); continue }
                        XCTAssertGreaterThan(place.minX, 4, name)
                        XCTAssertLessThan(place.maxX, 236, name)
                        XCTAssertGreaterThan(place.midY, 8, name)
                        XCTAssertLessThan(place.midY, 152, name)
                        let bubble = CGRect(x: place.minX - 5, y: place.midY - 9, width: place.width + 10, height: 18)
                        // The value is over the middle of the line, or a leader joins them.
                        if !bubble.insetBy(dx: -3, dy: -1).contains(middle) {
                            drawn.checkLine(from: middle, to: CGPoint(x: place.midX, y: place.midY), name)
                        }
                        guard hypot(line.dx, line.dy) > 40 else { continue }
                        for point in [start, end] where (1...239).contains(point.x) && (1...159).contains(point.y) {
                            XCTAssertFalse(bubble.contains(point), "The end at \(point) is covered: \(name)")
                        }
                    }
                }
            }
        }
    }

    /// Text that cannot fit is cut short: a label at its end, a dimension
    /// before its value.
    @MainActor
    func testTextWiderThanTheDrawingIsCutShort() throws {
        let words = String(repeating: "\u{8231}", count: 24), size = CGSize(width: 256, height: 192), wide = CGSize(width: 1_000, height: 192)
        for anchor in [CGPoint(x: 128, y: 100), CGPoint(x: 5, y: 100), CGPoint(x: 250, y: 185)] {
            let label = try CalloutImage([.init(label: words, anchor: anchor)], size: size, scale: 1)
            let dimension = CADAgentCallout.DimensionPlacement(text: "\(words) 12.5 mm", start: CGPoint(x: anchor.x - 3, y: anchor.y),
                                                               end: CGPoint(x: anchor.x + 3, y: anchor.y))
            let value = try CalloutImage(dimensions: [dimension], size: size, scale: 1)
            for image in [label, value] {
                let text = try XCTUnwrap(image.text)
                XCTAssertGreaterThan(text.minX, 4, "\(anchor)")
                XCTAssertLessThan(text.maxX, 252, "\(anchor)")
                XCTAssertGreaterThan(text.width, 220, "It is as long as it can be.")
                image.checkLine(from: anchor, to: CGPoint(x: text.midX, y: text.midY), "\(anchor)")
            }
            // The last 40 pt of the value are those of the whole text.
            let whole = try CalloutImage(dimensions: [.init(text: dimension.text, start: CGPoint(x: 500, y: 100), end: CGPoint(x: 506, y: 100))],
                                         size: wide, scale: 1)
            let short = try XCTUnwrap(value.text), long = try XCTUnwrap(whole.text)
            XCTAssertEqual(value.ink(in: CGRect(x: short.maxX - 40, y: 0, width: 41, height: 192)),
                           whole.ink(in: CGRect(x: long.maxX - 40, y: 0, width: 41, height: 192)), accuracy: 12)
            XCTAssertGreaterThan(value.ink(in: CGRect(x: short.maxX - 40, y: 0, width: 41, height: 192)), 60)
        }
    }

    /// As the user orbits, a label near the top changes sides once, not back
    /// and forth, and otherwise moves no faster than its anchor.
    @MainActor
    func testALabelInTheViewportDoesNotGoBackAndForth() throws {
        let view = CADAgentCalloutView(frame: NSRect(x: 0, y: 0, width: 240, height: 160))
        func height(_ text: String, x: Double, _ y: Double, dimension: Bool) throws -> Double {
            if dimension {
                view.dimensions = [.init(text: text, start: CGPoint(x: x - 3, y: y), end: CGPoint(x: x + 3, y: y))]
            } else {
                view.placements = [.init(label: text, anchor: CGPoint(x: x, y: y))]
            }
            return try XCTUnwrap(CalloutImage(view).text).midY
        }
        for (text, x, changes) in [("The lower lid", 120.0, true), ("The lid", 4, true), ("The lid", 120, false)] {
            for dimension in [false, true] {
                let name = "\(text) at \(x), \(dimension)"
                view.placements = []; view.dimensions = []
                let usual = try height(text, x: x, 100, dimension: dimension)
                var last = usual, before = 100.0, flips = [Double]()
                func move(to y: Double) throws {
                    let next = try height(text, x: x, y, dimension: dimension)
                    if abs(next - last) > abs(y - before) + 2 { flips.append(y) }
                    last = next; before = y
                }
                for y in stride(from: 101.0, through: 160, by: 1) { try move(to: y) }
                XCTAssertEqual(flips.count, changes ? 1 : 0, "On the way up: \(flips), \(name)")
                // Around the place where it changed sides it now stays.
                let turn = flips.first ?? 140
                for step in 0..<12 { try move(to: turn + (step.isMultiple(of: 2) ? -4 : 4)) }
                XCTAssertEqual(flips.count, changes ? 1 : 0, "Around \(turn): \(flips), \(name)")
                for y in stride(from: turn + 4, through: 100, by: -1) { try move(to: y) }
                XCTAssertEqual(flips.count, changes ? 2 : 0, "On the way down: \(flips), \(name)")
                if let back = flips.last { XCTAssertGreaterThan(turn - back, 8, name) }
                XCTAssertEqual(last, usual, name)
            }
        }
        // Another label starts anew.
        view.dimensions = []
        view.placements = [.init(label: "The lower lid", anchor: CGPoint(x: 120, y: 159))]
        XCTAssertLessThan(try XCTUnwrap(CalloutImage(view).text).midY, 140)
        view.placements = [.init(label: "The lower box", anchor: CGPoint(x: 120, y: 130))]
        XCTAssertGreaterThan(try XCTUnwrap(CalloutImage(view).text).midY, 140)
    }

    /// The viewport and an agent's image keep the labels of parts at their edges inside.
    @MainActor
    func testLabelsOfPartsAtTheEdgesStayInsideTheViewportAndRenders() async throws {
        let preview = twoPlates()
        // The left plate's middle is at the upper left corner of what is shown.
        let camera = CADAgentCamera(target: [5.2, -6.7, 0], zoom: 1)
        let highlight = CADAgentHighlight(groups: [.init(label: "The left plate", solids: [0])])
        let view = try await makeView(preview: preview)
        view.update(mesh: preview, mode: .edges, grid: false, command: nil, selectedSolids: [], hiddenSolids: [], projection: .isometric,
                    agentHighlight: highlight)
        try view.configureAgentView(named: "top", camera: camera)
        let anchor = try XCTUnwrap(view.agentCalloutPlacements(width: 400, height: 300).first).anchor
        XCTAssertTrue((1...30).contains(anchor.x) && (270...299).contains(anchor.y), "\(anchor)")
        let callouts = try XCTUnwrap(view.subviews.compactMap { $0 as? CADAgentCalloutView }.first)
        let shown = try CalloutImage(callouts)
        let open = try CalloutImage([.init(label: "The left plate", anchor: CGPoint(x: 200, y: 150))], size: CGSize(width: 400, height: 300), scale: 1)
        XCTAssertEqual(shown.ink, open.ink, accuracy: open.ink * 0.03)
        let text = try XCTUnwrap(shown.text)

        let captured = try await CADAgentRenderer.renderWithMetadata(preview: preview, view: "top", projection: .isometric, width: 400,
                                                                     height: 300, camera: camera, agentHighlight: highlight)
        let plain = try await CADAgentRenderer.renderWithMetadata(preview: preview, view: "top", projection: .isometric, width: 400,
                                                                  height: 300, camera: camera)
        let image = try XCTUnwrap(NSBitmapImageRep(data: captured.png)), without = try XCTUnwrap(NSBitmapImageRep(data: plain.png))
        // The bubble's ends, beside the text, show the agent color.
        for x in [text.minX - 3, text.maxX + 3] {
            let color = try XCTUnwrap(image.colorAt(x: Int(x), y: 299 - Int(text.midY)))
            XCTAssertLessThan(difference(color, CADAgentHighlight.color), 0.05, "\(x)")
            XCTAssertGreaterThan(difference(try XCTUnwrap(without.colorAt(x: Int(x), y: 299 - Int(text.midY))), CADAgentHighlight.color), 0.3)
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
        let source = ViewportPassTestRenderer.source(scene: scene)
        for translucent in [false, true] {
            var frame = CADViewportFrame(camera: .init(camera), width: 256, height: 192, referenceHeight: 192, translucent: translucent,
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
            let agentOnly = CADViewportFrame(camera: .init(camera), width: 256, height: 192, referenceHeight: 192, translucent: translucent,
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

/// Callouts on white, measured in points with a bottom-left origin.
@MainActor
private struct CalloutImage {
    let image: NSBitmapImageRep
    let scale: Double
    /// How dark the text is, summed over the points it covers.
    let ink: Double
    /// Where there is text.
    let text: CGRect?
    private let darkness: [Double]

    init(_ placements: [CADAgentCallout.Placement] = [], dimensions: [CADAgentCallout.DimensionPlacement] = [], size: CGSize,
         scale: Double) throws {
        let blank = try Self.context(size, scale: scale)
        let drawn = try XCTUnwrap(CADAgentCallout.drawing(placements, dimensions: dimensions, scale: scale, over: try XCTUnwrap(blank.makeImage())))
        try self.init(drawn, scale: scale)
    }

    /// What the viewport's own view draws.
    init(_ view: CADAgentCalloutView) throws {
        let context = try Self.context(view.bounds.size, scale: 1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()
        try self.init(try XCTUnwrap(context.makeImage()), scale: 1)
    }

    private static func context(_ size: CGSize, scale: Double) throws -> CGContext {
        let context = try XCTUnwrap(CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8,
            bytesPerRow: 0, space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        return context
    }

    private init(_ drawn: CGImage, scale: Double) throws {
        let context = try Self.context(CGSize(width: drawn.width, height: drawn.height), scale: 1)
        context.draw(drawn, in: CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        var darkness = [Double](repeating: 0, count: drawn.width * drawn.height)
        var columns = (low: Int.max, high: -1), rows = (low: Int.max, high: -1)
        for y in 0..<drawn.height {
            for x in 0..<drawn.width {
                // White and the agent color are both bright in blue, and so are their mixtures.
                let value = max(0, 0.93 - Double(bytes[y * context.bytesPerRow + 4 * x + 2]) / 255) / 0.76
                guard value > 0 else { continue }
                darkness[(drawn.height - 1 - y) * drawn.width + x] = value
                guard value > 0.25 else { continue }
                columns = (min(columns.low, x), max(columns.high, x))
                rows = (min(rows.low, drawn.height - 1 - y), max(rows.high, drawn.height - 1 - y))
            }
        }
        image = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        self.scale = scale
        self.darkness = darkness
        ink = darkness.reduce(0, +) / scale / scale
        text = columns.high < 0 ? nil : CGRect(x: Double(columns.low) / scale, y: Double(rows.low) / scale,
                                               width: Double(columns.high + 1 - columns.low) / scale, height: Double(rows.high + 1 - rows.low) / scale)
    }

    func ink(in area: CGRect) -> Double {
        var sum = 0.0
        for y in 0..<image.pixelsHigh {
            for x in 0..<image.pixelsWide where area.contains(CGPoint(x: (Double(x) + 0.5) / scale, y: (Double(y) + 0.5) / scale)) {
                sum += darkness[y * image.pixelsWide + x]
            }
        }
        return sum / scale / scale
    }

    /// The color at a point, or beside it if the point is on the edge.
    func color(_ point: CGPoint) throws -> NSColor {
        let x = min(max(Int(point.x * scale), 0), image.pixelsWide - 1), y = min(max(Int(point.y * scale), 0), image.pixelsHigh - 1)
        return try XCTUnwrap(image.colorAt(x: x, y: image.pixelsHigh - 1 - y))
    }

    private func isWhite(_ point: CGPoint) -> Bool { ((try? color(point))?.redComponent ?? 0) > 0.9 }

    /// Nothing is missing from the line between two points.
    func checkLine(from: CGPoint, to: CGPoint, _ name: String) {
        for step in 0...40 {
            let part = Double(step) / 40
            let point = CGPoint(x: from.x + (to.x - from.x) * part, y: from.y + (to.y - from.y) * part)
            let near = [(0.0, 0.0), (1, 0), (-1, 0), (0, 1), (0, -1)].map { CGPoint(x: point.x + $0.0, y: point.y + $0.1) }
            XCTAssertFalse(near.allSatisfy(isWhite), "The line is broken at \(point): \(name)")
        }
    }

    /// The anchor's dot is in the open, with a line from it to the text.
    func checkLeader(from anchor: CGPoint, _ name: String) {
        guard let text else { return }
        checkLine(from: anchor, to: CGPoint(x: text.midX, y: text.midY), name)
        let around = (0..<32).map { index -> CGPoint in
            let angle = Double(index) * .pi / 16
            return CGPoint(x: anchor.x + 4 * cos(angle), y: anchor.y + 4 * sin(angle))
        }.filter { $0.x > 0 && $0.y > 0 && $0.x < Double(image.pixelsWide) / scale && $0.y < Double(image.pixelsHigh) / scale }
        XCTAssertGreaterThan(around.filter(isWhite).count, around.count / 2, "The anchor is covered: \(name)")
    }
}

private extension PartColor {
    func with(alpha: Double) -> PartColor { PartColor(red: red, green: green, blue: blue, alpha: alpha) }
}
