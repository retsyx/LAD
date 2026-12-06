import AppKit
import CoreText
import simd

/// Parts and features the agent points out in a design display. The viewport
/// and agent renders draw them in the agent color, under the user's
/// selection and hover, which win where both apply. Labelled groups also
/// get a callout. The highlight never affects picking or selection.
struct CADAgentHighlight: Equatable, Sendable {
    struct Group: Equatable, Sendable {
        var label: String? = nil
        var solids: Set<Int> = []
        var features: [CADFeatureID] = []
    }

    var groups: [Group] = []

    /// The agent color, sRGB.
    static let color = NSColor(srgbRed: 0.24, green: 0.80, blue: 0.95, alpha: 1)

    var isEmpty: Bool { groups.allSatisfy { $0.solids.isEmpty && $0.features.isEmpty } }
    var solids: Set<Int> { groups.reduce(into: Set()) { $0.formUnion($1.solids) } }
    /// Every highlighted feature once, in group order.
    var features: [CADFeatureID] {
        var seen = Set<CADFeatureID>()
        return groups.flatMap(\.features).filter { seen.insert($0).inserted }
    }
    /// Solids that must stay shown: highlighted parts and the owners of highlighted features.
    var shownSolids: Set<Int> { solids.union(groups.flatMap(\.features).map(\.solidIndex)) }
}

extension ProjectDemonstrationTargets {
    /// A demonstration's highlight groups in a version's current geometry.
    /// Features that no longer match their recorded kind and surface or
    /// curve type are left out, as are solids beyond `solidCount`.
    static func highlight(_ groups: [ProjectDemonstrationHighlightGroup], nodes: [PartNode], topology: CADTopology?,
                          solidCount: Int) -> CADAgentHighlight {
        let owners = partSolids(in: nodes)
        return CADAgentHighlight(groups: groups.map { group in
            let solids = Set(group.parts.compactMap { solid($0.solidIndex, partID: $0.partID, owners: owners) }
                .filter { (0..<solidCount).contains($0) })
            var seen = Set<CADFeatureID>()
            let features = group.features.compactMap { feature -> CADFeatureID? in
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
                guard let type, feature.anchor?.geometryType.map({ $0 == type }) ?? true,
                      seen.insert(id).inserted else { return nil }
                return id
            }
            return CADAgentHighlight.Group(label: group.label, solids: solids, features: features)
        })
    }
}

/// A labelled highlight group's callout: a dot on the group, a leader and a
/// label bubble above and to its left. The viewport and agent captures draw
/// the same callouts.
enum CADAgentCallout {
    struct Placement: Equatable, Sendable {
        var label: String
        /// The group's anchor in pixels with a bottom-left origin.
        var anchor: CGPoint
    }

    /// Screen points from the anchor to the bubble's center.
    static let leader = CGVector(dx: -30, dy: 26)
    static let bubbleHeight: CGFloat = 18
    private static let textColor = CGColor(srgbRed: 0.027, green: 0.137, blue: 0.169, alpha: 1)

    /// Draws into a context whose origin is bottom-left; sizes are screen
    /// points multiplied by `scale`.
    static func draw(_ placements: [Placement], in context: CGContext, scale: CGFloat) {
        guard !placements.isEmpty else { return }
        let agent = CADAgentHighlight.color.cgColor
        let font = NSFont.systemFont(ofSize: 10.5 * scale, weight: .semibold)
        context.saveGState()
        defer { context.restoreGState() }
        for placement in placements {
            let anchor = placement.anchor
            let center = CGPoint(x: anchor.x + leader.dx * scale, y: anchor.y + leader.dy * scale)
            let text = NSAttributedString(string: placement.label, attributes: [
                .font: font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): textColor
            ])
            let line = CTLineCreateWithAttributedString(text)
            let textBounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
            let height = bubbleHeight * scale
            let width = max(height, textBounds.width + 10 * scale)
            context.setStrokeColor(agent.copy(alpha: 0.9) ?? agent)
            context.setLineWidth(1.2 * scale)
            context.beginPath()
            context.move(to: anchor)
            context.addLine(to: center)
            context.strokePath()
            context.setFillColor(agent)
            let dot = 2.2 * scale
            context.fillEllipse(in: CGRect(x: anchor.x - dot, y: anchor.y - dot, width: 2 * dot, height: 2 * dot))
            let bubble = CGRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height)
            context.addPath(CGPath(roundedRect: bubble, cornerWidth: height / 2, cornerHeight: height / 2, transform: nil))
            context.fillPath()
            context.textPosition = CGPoint(x: center.x - textBounds.width / 2 - textBounds.minX,
                                           y: center.y - textBounds.height / 2 - textBounds.minY)
            CTLineDraw(line, context)
        }
    }

    /// `image` with the callouts drawn over it.
    static func drawing(_ placements: [Placement], scale: CGFloat, over image: CGImage) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
                                          | CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        draw(placements, in: context, scale: scale)
        return context.makeImage()
    }
}

/// Draws the viewport's callouts over its rendered frames. It never takes
/// mouse events, so picking and navigation pass through.
final class CADAgentCalloutView: NSView {
    var placements: [CADAgentCallout.Placement] = [] {
        didSet { if placements != oldValue { needsDisplay = true } }
    }

    override var isFlipped: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        CADAgentCallout.draw(placements, in: context, scale: 1)
    }
}
