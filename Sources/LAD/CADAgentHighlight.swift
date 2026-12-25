import AppKit
import CoreText
import simd

/// Parts and features the agent points out in a design display. The viewport
/// and agent renders draw them in the agent color, under the user's
/// selection and hover, which win where both apply. Labelled groups also
/// get a callout, and measured dimensions a line with their value. The
/// highlight never affects picking or selection.
struct CADAgentHighlight: Equatable, Sendable {
    struct Group: Equatable, Sendable {
        var label: String? = nil
        var solids: Set<Int> = []
        var features: [CADFeatureID] = []
    }

    /// A measured dimension between points on two solids, each in the
    /// solid's built coordinates, so it follows the solids' placements.
    struct Dimension: Equatable, Sendable {
        var text: String
        var fromSolid: Int
        var from: SIMD3<Double>
        var toSolid: Int
        var to: SIMD3<Double>
    }

    var groups: [Group] = []
    var dimensions: [Dimension] = []

    /// The agent color, sRGB.
    static let color = NSColor(srgbRed: 0.24, green: 0.80, blue: 0.95, alpha: 1)

    var isEmpty: Bool { groups.allSatisfy { $0.solids.isEmpty && $0.features.isEmpty } && dimensions.isEmpty }
    var solids: Set<Int> { groups.reduce(into: Set()) { $0.formUnion($1.solids) } }
    /// Every highlighted feature once, in group order.
    var features: [CADFeatureID] {
        var seen = Set<CADFeatureID>()
        return groups.flatMap(\.features).filter { seen.insert($0).inserted }
    }
    /// Solids that must stay shown: highlighted parts, the owners of
    /// highlighted features and the solids dimensions measure.
    var shownSolids: Set<Int> {
        solids.union(groups.flatMap(\.features).map(\.solidIndex)).union(dimensions.flatMap { [$0.fromSolid, $0.toSolid] })
    }
}

extension ProjectDemonstrationTargets {
    /// A demonstration's highlight groups and dimensions in a version's
    /// current geometry. Features that no longer match their recorded kind
    /// and surface or curve type are left out, as are solids beyond
    /// `solidCount`; a dimension missing either end is left out.
    static func highlight(_ groups: [ProjectDemonstrationHighlightGroup],
                          dimensions: [ProjectDemonstrationDimension] = [], nodes: [PartNode], topology: CADTopology?,
                          solidCount: Int) -> CADAgentHighlight {
        let owners = partSolids(in: nodes)
        func part(_ part: ProjectSelectedPart) -> Int? {
            solid(part.solidIndex, partID: part.partID, owners: owners).flatMap { (0..<solidCount).contains($0) ? $0 : nil }
        }
        func feature(_ feature: ProjectSelectedFeature) -> CADFeatureID? {
            guard let index = solid(feature.id.solidIndex, partID: feature.partID, owners: owners),
                  (0..<solidCount).contains(index) else { return nil }
            var id = feature.id
            id.solidIndex = index
            let type: String?
            switch id.kind {
            case .vertex: type = topology?.vertex(for: id) == nil ? nil : "vertex"
            case .edge: type = topology?.edge(for: id)?.type
            case .face: type = topology?.face(for: id)?.type
            }
            guard let type, feature.anchor?.geometryType.map({ $0 == type }) ?? true else { return nil }
            return id
        }
        func end(_ end: ProjectDemonstrationDimension.End) -> (solid: Int, point: SIMD3<Double>)? {
            let solid = end.part.flatMap(part) ?? end.feature.flatMap { feature($0)?.solidIndex }
            guard end.point.count == 3, let solid else { return nil }
            return (solid, SIMD3(end.point[0], end.point[1], end.point[2]))
        }
        return CADAgentHighlight(groups: groups.map { group in
            var seen = Set<CADFeatureID>()
            return CADAgentHighlight.Group(label: group.label, solids: Set(group.parts.compactMap(part)),
                                           features: group.features.compactMap(feature).filter { seen.insert($0).inserted })
        }, dimensions: dimensions.compactMap { dimension in
            guard let from = end(dimension.from), let to = end(dimension.to) else { return nil }
            return CADAgentHighlight.Dimension(text: dimension.text, fromSolid: from.solid, from: from.point,
                                               toSolid: to.solid, to: to.point)
        })
    }
}

/// A labelled highlight group's callout: a dot on the group, a leader and a
/// label bubble above and to its left. A measured dimension: a line between
/// two dots with its value in a bubble at the middle, or beside the line
/// when it is too short to hold it. A bubble that would cross the edge of the
/// drawing moves inside. The viewport and agent captures draw the same
/// callouts.
enum CADAgentCallout {
    struct Placement: Equatable, Sendable {
        var label: String
        /// The group's anchor in pixels with a bottom-left origin.
        var anchor: CGPoint
    }

    struct DimensionPlacement: Equatable, Sendable {
        var text: String
        /// The dimension's ends in pixels with a bottom-left origin.
        var start: CGPoint
        var end: CGPoint
        /// False where the line leaves the image on its way past the camera,
        /// rather than ending there.
        var marksStart = true
        var marksEnd = true
    }

    /// The side of its anchor a bubble is on.
    enum Side { case over, above, below }

    /// A place for a bubble, and the points it must leave uncovered there.
    private struct Place {
        var side: Side
        var center: CGPoint
        var marks: [CGPoint]
    }

    /// Screen points from the anchor to the bubble's center.
    static let leader = CGVector(dx: -30, dy: 26)
    static let bubbleHeight: CGFloat = 18
    /// Screen points between a bubble and the points it leaves uncovered, and
    /// how many more it takes for a bubble to come back to a side it left.
    private static let clearance: CGFloat = 5, returning: CGFloat = 11
    private static let textColor = CGColor(srgbRed: 0.027, green: 0.137, blue: 0.169, alpha: 1)

    /// The place for a bubble whose anchor is in the drawing, moved inside
    /// where it crosses the edge. The first of `places` is its usual one,
    /// which it takes wherever it fits. Near an edge it leaves the side it had
    /// only when it must, and comes back once there is ample room, so it does
    /// not go back and forth as its anchor moves.
    private static func place(_ places: [Place], bubble: CGSize, in drawing: CGRect, scale: CGFloat, keeping side: Side?) -> Place {
        func rect(_ place: Place) -> CGRect {
            CGRect(x: place.center.x - bubble.width / 2, y: place.center.y - bubble.height / 2, width: bubble.width, height: bubble.height)
        }
        if drawing.contains(rect(places[0])) { return places[0] }
        func within(_ value: CGFloat, _ length: CGFloat, _ range: (low: CGFloat, high: CGFloat)) -> CGFloat {
            let low = range.low + length / 2, high = range.high - length / 2
            return low < high ? min(max(value, low), high) : (low + high) / 2
        }
        let moved = places.map { place in
            var place = place
            place.center = CGPoint(x: within(place.center.x, bubble.width, (drawing.minX, drawing.maxX)),
                                   y: within(place.center.y, bubble.height, (drawing.minY, drawing.maxY)))
            return place
        }
        func isClear(_ place: Place, by distance: CGFloat) -> Bool {
            let covered = rect(place).insetBy(dx: -distance * scale, dy: -distance * scale)
            return !place.marks.contains { drawing.contains($0) && covered.contains($0) }
        }
        return moved.first { isClear($0, by: side == nil || side == $0.side ? clearance : clearance + returning) }
            ?? moved.first { isClear($0, by: clearance) } ?? moved[0]
    }

    /// Draws a drawing of `size` into a context whose origin is bottom-left;
    /// sizes are screen points multiplied by `scale`. `sides` has the side of
    /// each dimension's and then each callout's bubble, as last drawn and as
    /// drawn now.
    static func draw(_ placements: [Placement], dimensions: [DimensionPlacement] = [], in context: CGContext, size: CGSize,
                     scale: CGFloat, sides: inout [Side]) {
        guard !placements.isEmpty || !dimensions.isEmpty else { return }
        let agent = CADAgentHighlight.color.cgColor
        let font = NSFont.systemFont(ofSize: 10.5 * scale, weight: .semibold)
        context.saveGState()
        defer { context.restoreGState() }
        context.setStrokeColor(agent.copy(alpha: 0.9) ?? agent)
        context.setLineWidth(1.2 * scale)
        // An anchor on the edge is still in the drawing.
        let drawing = CGRect(origin: .zero, size: size).insetBy(dx: -1e-6, dy: -1e-6)
        let last = sides
        sides = []
        func stroke(_ from: CGPoint, _ to: CGPoint) {
            context.beginPath()
            context.move(to: from)
            context.addLine(to: to)
            context.strokePath()
        }
        func dot(_ point: CGPoint) {
            let radius = 2.2 * scale
            context.setFillColor(agent)
            context.fillEllipse(in: CGRect(x: point.x - radius, y: point.y - radius, width: 2 * radius, height: 2 * radius))
        }
        func line(_ string: String) -> CTLine {
            CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [
                .font: font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): textColor
            ]))
        }
        /// Text wider than the drawing is cut short if its anchor is there to see.
        func label(_ string: String, at anchor: CGPoint,
                   cutting end: CTLineTruncationType) -> (line: CTLine, bounds: CGRect, width: CGFloat) {
            var text = line(string), bounds = CTLineGetBoundsWithOptions(text, .useOpticalBounds)
            let widest = size.width - 10 * scale
            if bounds.width > widest, drawing.contains(anchor),
               let cut = CTLineCreateTruncatedLine(text, Double(widest), end, line("\u{2026}")) {
                text = cut
                bounds = CTLineGetBoundsWithOptions(text, .useOpticalBounds)
            }
            return (text, bounds, max(bubbleHeight * scale, bounds.width + 10 * scale))
        }
        func bubble(_ text: (line: CTLine, bounds: CGRect, width: CGFloat), at center: CGPoint) {
            let height = bubbleHeight * scale
            let rect = CGRect(x: center.x - text.width / 2, y: center.y - height / 2, width: text.width, height: height)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: height / 2, cornerHeight: height / 2, transform: nil))
            // Drawing a line of text leaves its color as the fill color.
            context.setFillColor(agent)
            context.fillPath()
            context.textPosition = CGPoint(x: center.x - text.bounds.width / 2 - text.bounds.minX,
                                           y: center.y - text.bounds.height / 2 - text.bounds.minY)
            CTLineDraw(text.line, context)
        }
        func beside(_ anchor: CGPoint, marks: [CGPoint] = []) -> [Place] {
            [Side.above, .below].map { side in
                Place(side: side, center: CGPoint(x: anchor.x + leader.dx * scale,
                                                  y: anchor.y + (side == .above ? leader.dy : -leader.dy) * scale), marks: marks + [anchor])
            }
        }
        func choose(_ places: [Place], for text: (line: CTLine, bounds: CGRect, width: CGFloat), at anchor: CGPoint) -> Place {
            let chosen = !drawing.contains(anchor) ? places[0]
                : place(places, bubble: CGSize(width: text.width, height: bubbleHeight * scale), in: drawing, scale: scale,
                        keeping: sides.count < last.count ? last[sides.count] : nil)
            sides.append(chosen.side)
            return chosen
        }
        for dimension in dimensions {
            let middle = CGPoint(x: (dimension.start.x + dimension.end.x) / 2, y: (dimension.start.y + dimension.end.y) / 2)
            let text = label(dimension.text, at: middle, cutting: .start)
            stroke(dimension.start, dimension.end)
            if dimension.marksStart { dot(dimension.start) }
            if dimension.marksEnd { dot(dimension.end) }
            let length = hypot(dimension.end.x - dimension.start.x, dimension.end.y - dimension.start.y)
            var places = beside(middle)
            if length >= text.width + 16 * scale {
                let ends = (dimension.marksStart ? [dimension.start] : []) + (dimension.marksEnd ? [dimension.end] : [])
                places = [Place(side: .over, center: middle, marks: ends)] + beside(middle, marks: ends)
            }
            let place = choose(places, for: text, at: middle)
            if place.side != .over { stroke(middle, place.center) }
            bubble(text, at: place.center)
        }
        for placement in placements {
            let anchor = placement.anchor, text = label(placement.label, at: anchor, cutting: .end)
            let place = choose(beside(anchor), for: text, at: anchor)
            stroke(anchor, place.center)
            dot(anchor)
            bubble(text, at: place.center)
        }
    }

    /// `image` with the callouts drawn over it.
    static func drawing(_ placements: [Placement], dimensions: [DimensionPlacement] = [], scale: CGFloat,
                        over image: CGImage) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
                                          | CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        var sides = [Side]()
        draw(placements, dimensions: dimensions, in: context, size: CGSize(width: image.width, height: image.height), scale: scale,
             sides: &sides)
        return context.makeImage()
    }
}

extension CADAgentCallout.DimensionPlacement {
    /// The dimension between two points of the world. A line to an end behind
    /// the camera is still seen: it is cut to the part the image shows.
    init?(text: String, from: SIMD3<Double>, to: SIMD3<Double>, projection: AssemblyGrabProjection) {
        guard projection.worldToClip.count == 16 else { return nil }
        if let start = projection.screen(from), let end = projection.screen(to) {
            self.init(text: text, start: CGPoint(x: start.x, y: start.y), end: CGPoint(x: end.x, y: end.y))
            return
        }
        let first = projection.clip(from), last = projection.clip(to)
        var visible = (from: 0.0, to: 1.0)
        // What the image shows lies within ±W of both axes, and so ahead of the eye.
        for (a, b) in [(first.w + first.x, last.w + last.x), (first.w - first.x, last.w - last.x),
                       (first.w + first.y, last.w + last.y), (first.w - first.y, last.w - last.y)] {
            if a < 0, b < 0 { return nil }
            if a < 0 { visible.from = max(visible.from, a / (a - b)) }
            if b < 0 { visible.to = min(visible.to, a / (a - b)) }
        }
        guard visible.from < visible.to, let start = projection.screen(from + (to - from) * visible.from),
              let end = projection.screen(from + (to - from) * visible.to) else { return nil }
        self.init(text: text, start: CGPoint(x: start.x, y: start.y), end: CGPoint(x: end.x, y: end.y),
                  marksStart: visible.from == 0, marksEnd: visible.to == 1)
    }
}

/// Draws the viewport's callouts over its rendered frames. It never takes
/// mouse events, so picking and navigation pass through.
final class CADAgentCalloutView: NSView {
    var placements: [CADAgentCallout.Placement] = [] {
        didSet {
            if placements != oldValue { needsDisplay = true }
            if placements.map(\.label) != oldValue.map(\.label) { sides = [] }
        }
    }
    var dimensions: [CADAgentCallout.DimensionPlacement] = [] {
        didSet {
            if dimensions != oldValue { needsDisplay = true }
            if dimensions.map(\.text) != oldValue.map(\.text) { sides = [] }
        }
    }
    private var sides = [CADAgentCallout.Side]()

    override var isFlipped: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        CADAgentCallout.draw(placements, dimensions: dimensions, in: context, size: bounds.size, scale: 1, sides: &sides)
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityLabel() -> String? { "Demonstration labels" }
    override func accessibilityValue() -> Any? { (placements.map(\.label) + dimensions.map(\.text)).joined(separator: ", ") }
}
