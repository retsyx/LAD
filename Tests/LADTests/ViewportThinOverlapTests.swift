import AppKit
import SceneKit
import simd
import XCTest
@testable import LAD

/// Overlaps of 0.01 and 0.02 mm in a design 400 mm wide, and wide ones.
final class ViewportThinOverlapTests: XCTestCase {
    private typealias Parts = RoundTestParts

    /// Where the cut across x shows red: along these lines in y and z.
    private static let ring = circle(SIMD2(-150, 0), 10.005), pin = circle(SIMD2(30, 0), 1.0025)
    private static let seam = (0...40).map { SIMD2(90.01, -10 + 0.5 * Double($0)) }
    private static let corner = (low: SIMD2(150.0, 0), high: SIMD2(160.0, 10))

    private static func circle(_ center: SIMD2<Double>, _ radius: Double) -> [SIMD2<Double>] {
        (0...180).map { center + radius * SIMD2(cos(Double($0) * .pi / 90), sin(Double($0) * .pi / 90)) }
    }

    private func design() -> PreviewMesh {
        var parts = Parts()
        parts.add(boxFrom: SIMD3(-5, -200, -80), to: SIMD3(5, 200, -60))
        // A press fit, a clearance, a shaft that fills its bore, and a small press fit.
        for (y, bore, fit) in [(-150.0, 10.0, 0.02), (-90, 10, -0.02), (-30, 10, 0), (30, 1, 0.01)] {
            parts.add(Parts.sleeve(bore: bore, bore * 1.6, -5...5), corners: 96, center: SIMD2(y, 0))
            parts.add(Parts.shaft(bore + fit / 2, -5...5), corners: 96, turned: 0.01, center: SIMD2(y, 0))
        }
        parts.add(boxFrom: SIMD3(-5, 70, -10), to: SIMD3(5, 90.02, 10))
        parts.add(boxFrom: SIMD3(-5, 90, -10), to: SIMD3(5, 110, 10))
        parts.add(boxFrom: SIMD3(-5, 130, -10), to: SIMD3(5, 160, 10))
        parts.add(boxFrom: SIMD3(-5, 150, 0), to: SIMD3(5, 180, 20))
        return parts.preview("thin-overlaps")
    }

    @MainActor
    func testThinOverlapsAreTwoPointsWideAtEveryZoomAndTouchingPartsStayClear() async throws {
        let preview = design()
        // The second cut is just below the design's nearest end.
        for (projection, mode, x) in [(ViewportProjectionMode.isometric, ViewportDisplayMode.edges, 0.0), (.perspective, .edges, 4.99), (.isometric, .shaded, 4.99),
                                      (.perspective, .shaded, 0), (.isometric, .translucent, 0), (.perspective, .translucent, 4.99),
                                      (.isometric, .wireframe, 0), (.perspective, .wireframe, 4.99)] {
            let view = try await view(of: preview, cutAt: x, mode: mode, projection: projection)
            let cut = try XCTUnwrap(caps(in: view).geometry)
            var cameras = [(0.0, 0.0, 1.0, nil), (50, 20, 6, -150.0), (78, 0, 2, 0)]
            if mode == .edges { cameras += [(0, 0, 0.3, nil), (0, 0, 6, -150), (0, 0, 60, -160), (0, 0, 8, 80), (35, 30, 1, nil), (0, 80, 1, nil)] }
            for (yaw, elevation, zoom, target) in cameras {
                try view.configureAgentView(named: "right", camera: CADAgentCamera(yawDegrees: yaw, elevationDegrees: elevation,
                                                                                  target: target.map { [x, $0, 0] }, zoom: zoom))
                for scale in [1.0, 2] {
                    let picture = try Picture(view, scale: scale)
                    let message = "\(projection) \(mode) at \(x), turned \(yaw) and \(elevation), zoom \(zoom), \(scale)x"
                    let lines = [Self.ring, Self.pin, Self.seam].map { line in Line(line.map { picture.place($0, x: x) }) }
                    let (low, high) = Self.corner
                    let wide = Line([low, SIMD2(high.x, low.y), high, SIMD2(low.x, high.y), low].map { picture.place($0, x: x) })
                    // Red is nowhere but along the overlaps.
                    let red = picture.red(above: 0.02), reach = scale * 2.squareRoot() + 0.75
                    for (place, share) in red where share > 0.2 {
                        guard wide.surrounds(place) || (lines + [wide]).contains(where: { $0.isNear(place, reach) }) else {
                            return XCTFail("\(message): red at \(place), away from any overlap")
                        }
                    }
                    // They are nowhere missing, and as wide as they should be.
                    for (name, line) in zip(["ring", "pin", "seam"], lines) {
                        let shown = line.points.filter(picture.contains), ends = [line.points[0], line.points.last!]
                        // Pixels at the seam's ends are shared with what is beyond.
                        for place in shown where name != "seam" || ends.allSatisfy({ simd_distance(place, $0) > 1.5 }) {
                            guard picture.redness(Int(place.x), Int(place.y)) > 0.25 else { return XCTFail("\(message): \(name) is not red at \(place)") }
                        }
                        let length = line.sides.reduce(0) { $0 + simd_distance($1.0, $1.1) }
                        guard name != "pin", shown.count == line.points.count, length > 25 * scale else { continue }
                        let area = red.reduce(0) { $0 + (line.isNear($1.place, 3 * scale) ? $1.share : 0) }
                        XCTAssertEqual(area / length / scale, 2, accuracy: mode == .wireframe ? 0.4 : 0.2, "\(message): \(name)")
                    }
                }
            }
            XCTAssertIdentical(try caps(in: view).geometry, cut, "The camera must not take a new cut.")
        }
    }

    @MainActor
    func testPartsHideTheThinOverlapsOfACutBehindThem() async throws {
        let preview = design()
        for projection in ViewportProjectionMode.allCases {
            for mode in [ViewportDisplayMode.edges, .shaded, .translucent] {
                let view = try await view(of: preview, cutAt: 0, mode: mode, projection: projection)
                for (yaw, elevation) in [(180.0, 0.0), (140, 25), (105, 0), (180, 80), (94, 0)] {
                    for (zoom, target) in [(1.0, nil), (6, -150.0), (8, 90)] {
                        try view.configureAgentView(named: "right", camera: CADAgentCamera(yawDegrees: yaw, elevationDegrees: elevation,
                                                                                         target: target.map { [0, $0, 0] }, zoom: zoom))
                        for scale in [1.0, 2] {
                            let red = try Picture(view, scale: scale).red(above: 0.12)
                            // The wide overlap ends at the parts' outside, and shares a pixel there.
                            XCTAssertLessThan(red.count, 3, "\(projection) \(mode), turned \(yaw) and \(elevation), zoom \(zoom), \(scale)x: red at \(red.first?.place ?? .zero)")
                        }
                    }
                }
            }
        }
    }

    @MainActor
    func testPartsThatCanBeSeenThroughShowThinOverlapsBehindThem() async throws {
        let preview = design()
        for (mode, colors) in [(ViewportDisplayMode.wireframe, [:]), (.shaded, [1: PartColor(red: 1, green: 1, blue: 1, alpha: 0.2),
                                                                             2: PartColor(red: 1, green: 1, blue: 1, alpha: 0.2)])] {
            let view = try await view(of: preview, cutAt: 0, mode: mode, projection: .perspective, colors: colors)
            try view.configureAgentView(named: "right", camera: CADAgentCamera(yawDegrees: 160, elevationDegrees: 20, target: [0, -150, 0], zoom: 6))
            let picture = try Picture(view, scale: 1)
            let least = Self.ring.map { picture.place($0, x: 0) }.map { picture.redness(Int($0.x), Int($0.y)) }.min()!
            XCTAssertGreaterThan(least, 0.1, "\(mode)")
        }
    }

    @MainActor
    func testWideOverlapsAreDrawnAsWithoutAnyWidening() async throws {
        var parts = Parts()
        parts.add(boxFrom: SIMD3(-5, 0, 0), to: SIMD3(5, 30, 20))
        parts.add(boxFrom: SIMD3(-5, 20, 10), to: SIMD3(5, 50, 30))
        for center in [70.0, 85] { parts.add(Parts.shaft(10, -5...5), corners: 64, center: SIMD2(center, 10)) }
        for (first, second) in [(-45.0, 0.0), (-20.0, 0.3)] {
            parts.add(Parts.shaft(8, -5...5), corners: 64, turned: second, center: SIMD2(first, 10))
            parts.add(Parts.shaft(9, -5...5), corners: 64, center: SIMD2(first + 4, 12))
        }
        let preview = parts.preview("wide-overlaps")
        for projection in ViewportProjectionMode.allCases {
            for mode in ViewportDisplayMode.allCases {
                let view = try await view(of: preview, cutAt: 1, mode: mode, projection: projection)
                let strips = try XCTUnwrap(caps(in: view).childNodes.first { $0.categoryBitMask == CADViewportCategory.sectionStrips })
                XCTAssertNotNil(strips.geometry)
                for (yaw, elevation) in [(0.0, 0.0), (30, 40)] {
                    try view.configureAgentView(named: "right", camera: CADAgentCamera(yawDegrees: yaw, elevationDegrees: elevation))
                    for scale in [1.0, 2] {
                        strips.isHidden = false
                        let shown = try Picture(view, scale: scale)
                        strips.isHidden = true
                        let without = try Picture(view, scale: scale)
                        XCTAssertGreaterThan(without.red(above: 0.3).count, 500)
                        guard shown.bytes != without.bytes else { continue }
                        // See-through parts blend in no fixed order, which may round differently.
                        let changed = zip(shown.bytes, without.bytes).enumerated().filter { abs(Int($1.0) - Int($1.1)) > 1 }
                            .map { ($0.offset / 4 % shown.width, $0.offset / 4 / shown.width) }
                        XCTAssertEqual(changed.count, 0, "\(projection) \(mode), turned \(yaw), \(scale)x: \(changed.prefix(3))")
                    }
                }
            }
        }
    }

    /// Drawn from a copy of the scene, at the size and density asked for.
    @MainActor
    func testImagesForAgentsShowThinOverlaps() async throws {
        let preview = design()
        for density in [1.0, 2] {
            let png = try await CADAgentRenderer.renderWithMetadata(preview: preview, view: "right", width: Int(700 * density), height: Int(500 * density),
                                                                    sectionPlane: try plane(at: 0), pixelsPerPoint: density).png
            let picture = try Picture(try XCTUnwrap(NSBitmapImageRep(data: png)?.cgImage), view: nil, scale: density)
            var groups = [ClosedRange<Int>]()
            for column in Set(picture.red(above: 0.3).map { Int($0.place.x) }).sorted() {
                if let last = groups.last, column - last.upperBound <= Int(3 * density) {
                    groups[groups.count - 1] = last.lowerBound...column
                } else {
                    groups.append(column...column)
                }
            }
            // The ring, the pin, the seam, and the wide overlap of 10 mm.
            guard groups.count == 4 else { return XCTFail("\(density)x: red in columns \(groups)") }
            let millimeter = Double(groups[3].count) / 10
            XCTAssertLessThan(millimeter, 3 * density)
            for (group, width) in zip(groups, [20 * millimeter + 2 * density, 2 * millimeter + 2 * density, 2 * density]) {
                XCTAssertEqual(Double(group.count), width, accuracy: 1 + 0.5 * density, "\(density)x: red in columns \(groups)")
            }
        }
    }

    // MARK: Pictures

    private struct Picture {
        let bytes: [UInt8], width, height: Int, scale: Double
        private let view: CADSceneView?

        @MainActor
        init(_ view: CADSceneView, scale: Double) throws {
            let size = SIMD2(Int(view.bounds.width * scale), Int(view.bounds.height * scale))
            try self.init(CADViewportCapture(view: view, width: size.x, height: size.y).image(), view: view, scale: scale)
        }

        init(_ image: CGImage, view: CADSceneView?, scale: Double) throws {
            (width, height, self.scale, self.view) = (image.width, image.height, scale, view)
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            try bytes.withUnsafeMutableBytes { buffer in
                let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            self.bytes = bytes
        }

        /// A place of the cut in pixels from the picture's upper left.
        @MainActor
        func place(_ point: SIMD2<Double>, x: Double) -> SIMD2<Double> {
            let shown = view!.projectPoint(SCNVector3(x, point.x, point.y))
            return SIMD2(shown.x * scale, Double(height) - shown.y * scale)
        }

        func contains(_ place: SIMD2<Double>) -> Bool { place.x >= 2 && place.y >= 2 && place.x < Double(width) - 2 && place.y < Double(height) - 2 }

        func redness(_ x: Int, _ y: Int) -> Double {
            let index = (y * width + x) * 4
            return Double(Int(bytes[index]) - Int(max(bytes[index + 1], bytes[index + 2]))) / 255
        }

        /// The middles of the pixels that are red, and how much of each is.
        func red(above least: Double) -> [(place: SIMD2<Double>, share: Double)] {
            var red = [(place: SIMD2<Double>, share: Double)]()
            bytes.withUnsafeBufferPointer { bytes in
                var index = 0
                while index < width * height {
                    let excess = Int(bytes[index * 4]) - Int(max(bytes[index * 4 + 1], bytes[index * 4 + 2]))
                    // Red itself has an excess of 0.69.
                    if excess > Int(least * 255) { red.append((SIMD2(Double(index % width) + 0.5, Double(index / width) + 0.5), min(1, Double(excess) / 176))) }
                    index += 1
                }
            }
            return red
        }
    }

    /// A line in a picture, or the outline of a convex area.
    private struct Line {
        let points: [SIMD2<Double>], low, high: SIMD2<Double>
        var sides: Zip2Sequence<[SIMD2<Double>], ArraySlice<SIMD2<Double>>> { zip(points, points.dropFirst()) }

        init(_ points: [SIMD2<Double>]) {
            self.points = points
            low = points.reduce(points[0]) { simd_min($0, $1) }
            high = points.reduce(points[0]) { simd_max($0, $1) }
        }

        func isNear(_ place: SIMD2<Double>, _ reach: Double) -> Bool {
            guard simd_distance(place, simd_clamp(place, low, high)) <= reach else { return false }
            return sides.contains { start, end in
                let along = end - start, square = simd_length_squared(along)
                let share = square > 0 ? min(1, max(0, simd_dot(place - start, along) / square)) : 0
                return simd_distance(place, start + share * along) <= reach
            }
        }

        func surrounds(_ place: SIMD2<Double>) -> Bool {
            let turns = sides.map { simd_cross($1 - $0, place - $0).z }
            return turns.allSatisfy { $0 >= 0 } || turns.allSatisfy { $0 <= 0 }
        }
    }

    @MainActor
    private func view(of preview: PreviewMesh, cutAt x: Double, mode: ViewportDisplayMode, projection: ViewportProjectionMode,
                      colors: [Int: PartColor] = [:]) async throws -> CADSceneView {
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        view.preparesRendererResources = false
        view.update(mesh: preview, mode: mode, grid: false, command: nil, selectedSolids: [], hiddenSolids: [], projection: projection, solidColors: colors)
        // Installing a mesh ends the section.
        _ = try await view.waitForCaptureResources(until: .now + .seconds(30))
        view.configureAgentSection(try plane(at: x))
        _ = try await view.waitForCaptureResources(until: .now + .seconds(30))
        return view
    }

    private func plane(at x: Double) throws -> CADSectionPlane {
        try XCTUnwrap(CADSectionPlane(point: SIMD3(x, 0, 0), normal: SIMD3(1, 0, 0), cameraRight: SIMD3(0, 1, 0)))
    }

    @MainActor
    private func caps(in view: CADSceneView) throws -> SCNNode {
        try XCTUnwrap(view.scene.rootNode.childNodes.first { $0.categoryBitMask == CADViewportCategory.sectionCaps })
    }
}
