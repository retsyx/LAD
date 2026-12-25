import Foundation
import simd

/// Where overlaps are narrow, for drawing them no narrower than can be seen.
///
/// A press fit is a ring around the shaft, far thinner than a pixel unless one
/// looks closely. How wide it must be drawn follows from the camera, so a
/// strip has its true width, and the graphics processor widens it.
enum CADSectionOverlapStrips {
    /// A stretch of an overlap between two sides that run beside each other.
    struct Strip {
        /// What is beyond an end.
        enum End { case nothing, more }
        /// Halfway between both sides.
        var start, end: SIMD2<Double>
        /// The overlap's width at both ends.
        var startWidth, endWidth: Double
        var beyondStart = End.nothing, beyondEnd = End.nothing
        /// Stands for a whole overlap, by the box around it, and is of use
        /// only where that is too small to see both ways.
        var isWhole = false
    }

    /// The strips of all overlaps that are certain. One is not if moving its
    /// outline in by what is uncertain about it could leave nothing: those of
    /// parts that only touch are at most that wide.
    static func strips(of overlaps: [CADSectionSweep.Trapezoid], tolerance: Double, limit: CADSectionSweep.Limit) throws -> [Strip] {
        guard !overlaps.isEmpty else { return [] }
        let seams = try Seams(between: overlaps, tolerance: tolerance)
        var regions = [Int: Region]()
        for (index, area) in overlaps.enumerated() { regions[seams.region(of: index), default: Region()].add(area) }
        for side in seams.levelSides { regions[seams.region(of: side.area)]?.add(side) }
        regions = regions.filter { $0.value.isCertain }

        var strips = regions.values.map(\.whole)
        // The distance across is known where the sides are steep. For the
        // others the overlaps are divided once more, turned on their side.
        var turned = [CADSectionSweep.Edge]()
        for (index, area) in overlaps.enumerated() where regions[seams.region(of: index)] != nil {
            if let strip = strip(along: area, goingOn: (seams.goesOnBelow[index], seams.goesOnAbove[index])) { strips.append(strip) }
            for (start, end, change) in [(area.bottomLeft, area.topLeft, 1), (area.bottomRight, area.topRight, -1)] where start.x != end.x {
                turned.append(start.x < end.x ? .init(start: turn(start), end: turn(end), change: -change)
                              : .init(start: turn(end), end: turn(start), change: change))
            }
        }
        for side in seams.levelSides where regions[seams.region(of: side.area)] != nil {
            turned.append(.init(start: SIMD2(side.y, side.low), end: SIMD2(side.y, side.high), change: side.isBottom ? 1 : -1))
        }
        var fill = CADSectionOutlines.Fill(), limit = limit
        guard let areas = try CADSectionSweep.trapezoids(between: turned, filling: &fill, tolerance: tolerance, limit: &limit) else { return strips }
        let turnedSeams = try Seams(between: areas, tolerance: tolerance)
        for (index, area) in areas.enumerated() {
            guard var strip = strip(along: area, goingOn: (turnedSeams.goesOnBelow[index], turnedSeams.goesOnAbove[index])) else { continue }
            strip.start = turn(strip.start)
            strip.end = turn(strip.end)
            strips.append(strip)
        }
        return strips
    }

    private static func turn(_ point: SIMD2<Double>) -> SIMD2<Double> { SIMD2(point.y, point.x) }

    /// The strip between the sides of a trapezoid. Nil where they are not
    /// steep, and where they open like a wedge: a corner of a wide overlap
    /// comes to a point on screen as it does in the cut.
    private static func strip(along area: CADSectionSweep.Trapezoid, goingOn: (below: Bool, above: Bool)) -> Strip? {
        let left = simd_normalize(area.topLeft - area.bottomLeft), right = simd_normalize(area.topRight - area.bottomRight)
        guard simd_dot(left, right) > 0, abs(left.x * right.y - left.y * right.x) < 0.2 else { return nil }
        let along = simd_normalize(left + right)
        // Both divisions differ, so each goes on a little into the other's part.
        guard along.y >= 0.75 * abs(along.x) else { return nil }
        return Strip(start: (area.bottomLeft + area.bottomRight) / 2, end: (area.topLeft + area.topRight) / 2,
                     startWidth: (area.bottomRight.x - area.bottomLeft.x) * along.y, endWidth: (area.topRight.x - area.topLeft.x) * along.y,
                     beyondStart: goingOn.below ? .more : .nothing, beyondEnd: goingOn.above ? .more : .nothing)
    }

    /// One overlap, of all trapezoids that hang together.
    private struct Region {
        private var low = SIMD2(repeating: Double.infinity), high = SIMD2(repeating: -Double.infinity)
        private var area = 0.0, sides = 0.0, levelSides = 0.0
        /// The sum of the sides' lengths times their doubts.
        private var doubt = 0.0

        mutating func add(_ part: CADSectionSweep.Trapezoid) {
            low = simd_min(low, simd_min(part.bottomLeft, part.topLeft))
            high = simd_max(high, simd_max(part.bottomRight, part.topRight))
            area += (part.bottomRight.x - part.bottomLeft.x + part.topRight.x - part.topLeft.x) / 2 * (part.topLeft.y - part.bottomLeft.y)
            let left = simd_distance(part.bottomLeft, part.topLeft), right = simd_distance(part.bottomRight, part.topRight)
            sides += left + right
            doubt += left * part.leftDoubt + right * part.rightDoubt
        }

        mutating func add(_ side: Seams.LevelSide) { levelSides += side.high - side.low }

        /// Level sides are taken to be as uncertain as the others.
        var isCertain: Bool { area > doubt * (1 + levelSides / sides) }

        var whole: Strip {
            let middle = (low.y + high.y) / 2
            return Strip(start: SIMD2(low.x, middle), end: SIMD2(high.x, middle), startWidth: high.y - low.y, endWidth: high.y - low.y, isWhole: true)
        }
    }

    /// Where trapezoids meet at the same height, give or take rounding.
    private struct Seams {
        /// A bottom or top, or the part of one, at which the overlap ends.
        struct LevelSide {
            let area: Int
            let y, low, high: Double
            let isBottom: Bool
        }
        private(set) var goesOnBelow, goesOnAbove: [Bool]
        private(set) var levelSides = [LevelSide]()
        private var parents: [Int]

        init(between areas: [CADSectionSweep.Trapezoid], tolerance: Double) throws {
            goesOnBelow = Array(repeating: false, count: areas.count)
            goesOnAbove = goesOnBelow
            parents = Array(areas.indices)
            struct Side { let area: Int; let y, low, high: Double; var level = 0 }
            var bottoms = areas.enumerated().map { Side(area: $0, y: $1.bottomLeft.y, low: $1.bottomLeft.x, high: $1.bottomRight.x) }
            var tops = areas.enumerated().map { Side(area: $0, y: $1.topLeft.y, low: $1.topLeft.x, high: $1.topRight.x) }
            bottoms.sort { $0.y < $1.y }
            tops.sort { $0.y < $1.y }
            // Rows no higher than rounding are left out between trapezoids.
            var (bottom, top) = (0, 0), level = 0, height = -Double.infinity
            while bottom < bottoms.count || top < tops.count {
                let isBottom = top == tops.count || bottom < bottoms.count && bottoms[bottom].y <= tops[top].y
                let y = isBottom ? bottoms[bottom].y : tops[top].y
                if y > height + tolerance { (level, height) = (level + 1, y) }
                if isBottom {
                    bottoms[bottom].level = level
                    bottom += 1
                } else {
                    tops[top].level = level
                    top += 1
                }
            }
            bottoms.sort { ($0.level, $0.low) < ($1.level, $1.low) }
            tops.sort { ($0.level, $0.low) < ($1.level, $1.low) }
            /// Finds what lies across `sides`, and what is left of them.
            func compare(_ sides: [Side], with others: [Side], areBottoms: Bool) {
                var first = 0
                for side in sides {
                    while first < others.count, others[first].level < side.level || others[first].level == side.level && others[first].high <= side.low { first += 1 }
                    var from = side.low, next = first
                    while next < others.count, others[next].level == side.level, others[next].low < side.high {
                        let other = others[next]
                        if min(other.high, side.high) - max(other.low, side.low) > tolerance {
                            if areBottoms { goesOnBelow[side.area] = true } else { goesOnAbove[side.area] = true }
                            join(side.area, other.area)
                        }
                        if other.low - from > tolerance { levelSides.append(LevelSide(area: side.area, y: side.y, low: from, high: other.low, isBottom: areBottoms)) }
                        from = max(from, other.high)
                        next += 1
                    }
                    if side.high - from > tolerance { levelSides.append(LevelSide(area: side.area, y: side.y, low: from, high: side.high, isBottom: areBottoms)) }
                }
            }
            compare(bottoms, with: tops, areBottoms: true)
            try Task.checkCancellation()
            compare(tops, with: bottoms, areBottoms: false)
            for index in parents.indices { parents[index] = root(of: index) }
        }

        /// A number all trapezoids of one overlap share.
        func region(of area: Int) -> Int { parents[area] }

        private mutating func join(_ first: Int, _ second: Int) {
            let one = root(of: first), two = root(of: second)
            if one != two { parents[max(one, two)] = min(one, two) }
        }

        private mutating func root(of area: Int) -> Int {
            var place = area
            while parents[place] != place {
                parents[place] = parents[parents[place]]
                place = parents[place]
            }
            return place
        }
    }
}
