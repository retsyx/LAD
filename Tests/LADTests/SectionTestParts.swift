import simd
import XCTest
@testable import LAD

/// Parts extruded along x, for cuts across x that show their outlines, with
/// exact areas to compare the cuts with. Outlines are in y and z.
struct SectionTestParts {
    typealias Point = SIMD2<Double>
    private var parts = [[[Point]]]()

    /// Outlines inside another are holes.
    mutating func add(_ outlines: [[Point]]) { parts.append(outlines) }
    mutating func add(_ outline: [Point]) { add([outline]) }

    /// The parts' walls from x -5 to 5 and, for those of one outline, their ends.
    func preview(_ name: String = "section-parts") -> PreviewMesh {
        var positions = [Float](), indices = [UInt32](), owners = [Int]()
        var low = SIMD3(repeating: Double.infinity), high = SIMD3(repeating: -Double.infinity)
        for (solid, part) in parts.enumerated() {
            let first = indices.count
            for outline in part {
                let base = UInt32(positions.count / 3), count = UInt32(outline.count)
                for x in [-5.0, 5] {
                    for point in outline {
                        let vertex = SIMD3(x, point.x, point.y)
                        positions += [Float(vertex.x), Float(vertex.y), Float(vertex.z)]
                        low = min(low, vertex)
                        high = max(high, vertex)
                    }
                }
                for i in 0..<count {
                    let j = (i + 1) % count
                    indices += [base + i, base + j, base + j + count, base + i, base + j + count, base + i + count]
                }
                if part.count == 1 {
                    for i in 1..<count - 1 { indices += [base, base + i + 1, base + i, base + count, base + count + i, base + count + i + 1] }
                }
            }
            owners += Array(repeating: solid, count: (indices.count - first) / 3)
        }
        var preview = PreviewMesh(positions: positions, triangleIndices: indices, bounds: [low.x, low.y, low.z, high.x, high.y, high.z],
                                  volume: 1, area: 1, solids: parts.count, faces: 1, buildSeconds: 0, threads: 1, stepPath: name)
        preview.triangleSolids = owners
        preview.parts = parts.indices.map { PartNode(id: "part-\($0)", name: "Part \($0)", solidIndices: [$0]) }
        return preview
    }

    static func circle(_ center: Point, _ radius: Double, corners: Int = 64, turned: Double = 0) -> [Point] {
        (0..<corners).map { index in
            let angle = turned + 2 * .pi * Double(index) / Double(corners)
            return center + radius * Point(cos(angle), sin(angle))
        }
    }

    static func rectangle(_ low: Point, _ high: Point) -> [Point] { [low, Point(high.x, low.y), high, Point(low.x, high.y)] }

    /// The area of a simple outline.
    static func area(_ outline: [Point]) -> Double {
        abs(outline.indices.reduce(0) { sum, index in
            let a = outline[index], b = outline[(index + 1) % outline.count]
            return sum + a.x * b.y - a.y * b.x
        }) / 2
    }

    /// The common part of an outline and a convex one that turns
    /// counterclockwise: the first is cut along each side of the second.
    static func common(_ outline: [Point], _ convex: [Point]) -> [Point] {
        var kept = outline
        for index in convex.indices {
            let from = convex[index], along = convex[(index + 1) % convex.count] - from
            func side(_ point: Point) -> Double { along.x * (point.y - from.y) - along.y * (point.x - from.x) }
            let current = kept
            kept = []
            for (a, b) in zip(current, current.dropFirst() + current.prefix(1)) {
                if side(a) >= 0 { kept.append(a) }
                if (side(a) < 0) != (side(b) < 0) { kept.append(a + (b - a) * (side(a) / (side(a) - side(b)))) }
            }
        }
        return kept
    }

    // MARK: Designs

    /// Round parts in one enclosure, 12 mm apart. One in ten is moved into the next.
    static func enclosure(_ count: Int) -> (parts: SectionTestParts, overlaps: [Point], clear: [Point], overlapArea: Double) {
        var design = SectionTestParts()
        let columns = Int(Double(count).squareRoot().rounded(.up)), rows = (count + columns - 1) / columns
        let size = Point(Double(columns) * 12, Double(rows) * 12)
        design.add([rectangle(Point(-10, -10), size), rectangle(Point(-8, -8), size - Point(2, 2))])
        let moved = Set((0..<count - 1).filter { $0 % 10 == 3 && $0 % columns != columns - 1 })
        let centers = (0..<count).map { index in
            place(index, columns, spacing: 12) + (moved.contains(index) ? Point(5, 0) : .zero)
        }
        let outlines = centers.enumerated().map { index, center in circle(center, 4.5, turned: Double(index) * 0.37) }
        for outline in outlines { design.add(outline) }
        let shared = moved.sorted().map { common(outlines[$0], outlines[$0 + 1]) }
        return (design, shared.map { $0.reduce(.zero, +) / Double($0.count) },
                centers.indices.filter { !moved.contains($0) && !moved.contains($0 - 1) }.map { centers[$0] }, shared.reduce(0) { $0 + area($1) })
    }

    /// Places on a grid, each a little off, so that no two share a height.
    private static func place(_ index: Int, _ columns: Int, spacing: Double) -> Point {
        spacing * Point(Double(index % columns), Double(index / columns)) + 0.4 * Point(sin(Double(index) * 2.1), cos(Double(index) * 1.7))
    }

    /// A plate with round holes, 10 mm apart, and a bar run into its side
    /// across the first of them.
    static func plate(holes count: Int) -> (parts: SectionTestParts, overlaps: [Point], clear: [Point], plateArea: Double, overlapArea: Double) {
        var design = SectionTestParts()
        let columns = Int(Double(count).squareRoot().rounded(.up)), rows = (count + columns - 1) / columns
        let outline = rectangle(Point(-10, -10), Point(Double(columns) * 10, Double(rows) * 10))
        let holes = (0..<count).map { index in
            circle(place(index, columns, spacing: 10), 3, corners: 48, turned: Double(index) * 0.37)
        }
        let bar = rectangle(Point(-16, -2), Point(5, 2.5))
        design.add([outline] + holes)
        design.add(bar)
        return (design, [Point(-6, 0)], [Point(-6, 5), Point(5, 5), Point(Double(columns) * 10 - 5, Double(rows) * 10 - 5)],
                area(outline) - holes.reduce(0) { $0 + area($1) }, area(common(outline, bar)) - holes.reduce(0) { $0 + area(common($1, bar)) })
    }

    /// Two gratings of slanted bars across each other. Their bars cross
    /// hundreds of thousands of times, more than LAD divides a section by.
    static func gratings(bars: Int = 300) -> SectionTestParts {
        var design = SectionTestParts()
        for grating in gratingOutlines(bars: bars) { design.add(grating) }
        return design
    }

    static func gratingOutlines(bars: Int) -> [[[Point]]] {
        let width = Double(bars) * 4
        return [width, -width].map { slant in
            (0..<bars).map { index in
                let start = Double(index) * 4 + (slant < 0 ? width : 0)
                return [Point(start, 0), Point(start + 2, 0), Point(start + 2 + slant, width), Point(start + slant, width)]
            }
        }
    }
}

extension CADSectionCapMesh {
    var materialArea: Double { area(materialIndices) }
    var overlapArea: Double { area(overlapIndices) }

    /// The sum of the triangles, which counts a place covered twice twice.
    private func area(_ indices: Data) -> Double {
        vertices.withUnsafeBytes { vertices in
            indices.withUnsafeBytes { indices in
                let points = vertices.bindMemory(to: SIMD3<Float>.self), corners = indices.bindMemory(to: UInt32.self)
                return stride(from: 0, to: corners.count, by: 3).reduce(0) { total, index in
                    let (a, b, c) = (SIMD3<Double>(points[Int(corners[index])]), SIMD3<Double>(points[Int(corners[index + 1])]),
                                     SIMD3<Double>(points[Int(corners[index + 2])]))
                    return total + simd_length(simd_cross(b - a, c - a)) / 2
                }
            }
        }
    }
}
