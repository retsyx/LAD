import Foundation
import simd

/// Where parts overlap in the section plane. The input covers each solid's
/// filled interior, so cavities and open contours are already excluded.
enum CADSectionInterference {
    struct Material {
        let owner: Int
        let area: CADSectionSweep.Trapezoid
    }

    /// The areas that two or more owners cover, each once. Empty when no
    /// parts overlap, and nil when finding out would exceed `limit`.
    static func overlaps(in material: [Material], tolerance: Double, limit: CADSectionSweep.Limit) throws
        -> [CADSectionSweep.Trapezoid]? {
        var limit = limit
        guard let overlapping = try candidates(in: material, tolerance: tolerance, limit: &limit) else { return nil }
        guard !overlapping.isEmpty else { return [] }
        var owners = [Int: Int]()
        var edges = [CADSectionSweep.Edge]()
        edges.reserveCapacity(overlapping.count * 2)
        for item in overlapping {
            let owner = owners[item.owner] ?? owners.count
            owners[item.owner] = owner
            edges.append(.init(start: item.area.bottomLeft, end: item.area.topLeft, owner: owner, change: 1, doubt: item.area.leftDoubt))
            edges.append(.init(start: item.area.bottomRight, end: item.area.topRight, owner: owner, change: -1, doubt: item.area.rightDoubt))
        }
        var fill = Fill(owners: owners.count)
        return try CADSectionSweep.trapezoids(between: edges, filling: &fill, tolerance: tolerance, limit: &limit)
    }

    /// The areas that may overlap another owner's: only these are divided
    /// further, so parts with room between them cost little.
    private static func candidates(in material: [Material], tolerance: Double, limit: inout CADSectionSweep.Limit) throws
        -> [Material]? {
        guard let first = material.first, material.contains(where: { $0.owner != first.owner }) else { return [] }
        struct Box {
            let index, owner: Int
            let minX, maxX, top: Double
        }
        let order = material.indices.sorted { material[$0].area.bottomLeft.y < material[$1].area.bottomLeft.y }
        var overlapping = [Bool](repeating: false, count: material.count)
        var active = [Box]()
        for (count, index) in order.enumerated() {
            if count.isMultiple(of: 128) { try Task.checkCancellation() }
            limit.visits -= active.count
            guard limit.visits >= 0 else { return nil }
            let area = material[index].area, bottom = area.bottomLeft.y + tolerance
            let box = Box(index: index, owner: material[index].owner, minX: min(area.bottomLeft.x, area.topLeft.x) + tolerance,
                          maxX: max(area.bottomRight.x, area.topRight.x) - tolerance, top: area.topLeft.y)
            var kept = 0
            for place in active.indices {
                let other = active[place]
                guard other.top > bottom else { continue }
                if other.minX < box.maxX, other.maxX > box.minX, other.owner != box.owner,
                   material[other.index].area.overlaps(area, tolerance: tolerance) {
                    overlapping[other.index] = true
                    overlapping[index] = true
                }
                if kept != place { active[kept] = other }
                kept += 1
            }
            active.removeLast(active.count - kept)
            active.append(box)
        }
        return material.indices.filter { overlapping[$0] }.map { material[$0] }
    }

    private struct Fill: CADSectionFill {
        private var depths: [Int]
        private var covering = 0

        init(owners: Int) { depths = Array(repeating: 0, count: owners) }

        func covers(edges count: Int) -> Bool { true }
        mutating func begin() {}
        mutating func cross(_ edge: CADSectionSweep.Edge) -> Bool {
            let depth = depths[edge.owner]
            depths[edge.owner] = depth + edge.change
            if depth == 0 { covering += 1 } else if depth + edge.change == 0 { covering -= 1 }
            return covering >= 2
        }
    }
}

private extension CADSectionSweep.Trapezoid {
    /// Whether two trapezoids whose heights overlap also do from side to side.
    func overlaps(_ other: Self, tolerance: Double) -> Bool {
        let bottom = max(bottomLeft.y, other.bottomLeft.y), top = min(topLeft.y, other.topLeft.y)
        let (low, high, otherLow, otherHigh) = (sides(at: bottom), sides(at: top), other.sides(at: bottom), other.sides(at: top))
        return max(low.right - otherLow.left, high.right - otherHigh.left) > tolerance
            && max(otherLow.right - low.left, otherHigh.right - high.left) > tolerance
    }

    private func sides(at y: Double) -> (left: Double, right: Double) {
        let share = (y - bottomLeft.y) / (topLeft.y - bottomLeft.y)
        return (bottomLeft.x + share * (topLeft.x - bottomLeft.x), bottomRight.x + share * (topRight.x - bottomRight.x))
    }
}
