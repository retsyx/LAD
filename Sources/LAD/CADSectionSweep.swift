import Foundation
import simd

/// Which of the areas between the edges of one row are filled.
protocol CADSectionFill {
    /// Whether the row can be filled at all.
    func covers(edges count: Int) -> Bool
    /// Starts a row at its left end, outside all material.
    mutating func begin()
    /// Whether the area to the right of `edge`, the next one in the row, is filled.
    mutating func cross(_ edge: CADSectionSweep.Edge) -> Bool
}

/// Divides the area between straight edges in the section plane into
/// trapezoids. Each reaches up and down until one of the two edges at its
/// sides changes, so their number grows with the edges and their crossings
/// rather than with the detail elsewhere at the same height.
struct CADSectionSweep {
    /// `start` is the lower end. `change` is 1 where material of `owner`
    /// begins to the right of the edge and -1 where it ends.
    struct Edge {
        let start, end: SIMD2<Double>
        var owner = 0
        var change = 0
        /// How far the exact outline may still be from the edge.
        var doubt = 0.0

        /// Exact at both ends, so that edges sharing an end meet there.
        func x(at y: Double) -> Double {
            if y <= start.y { return start.x }
            if y >= end.y { return end.x }
            return start.x + (end.x - start.x) * ((y - start.y) / (end.y - start.y))
        }
    }

    struct Trapezoid {
        let bottomLeft, bottomRight, topRight, topLeft: SIMD2<Double>
        /// The doubts of the edges at its sides.
        var leftDoubt = 0.0, rightDoubt = 0.0
    }

    /// The most edges visited, in all rows, and trapezoids found.
    struct Limit {
        var visits: Int
        var trapezoids: Int
    }

    /// An edge in the current row, with the trapezoid open to its right.
    private struct Active {
        let index: Int
        let edge: Edge
        let slope: Double
        /// Where the edge crosses the bottom, the top and the middle of the row.
        var low = 0.0
        var high: Double
        var middle = 0.0
        var openRight = -1
        var openBottom = 0.0
        var openTop = 0.0

        init(_ index: Int, _ edge: Edge) {
            self.index = index
            self.edge = edge
            slope = (edge.end.x - edge.start.x) / (edge.end.y - edge.start.y)
            high = edge.start.x
        }

        func x(at y: Double) -> Double { y >= edge.end.y ? edge.end.x : edge.start.x + (y - edge.start.y) * slope }
    }

    private let edges: [Edge]
    /// Lengths up to this are rounding.
    private let tolerance: Double
    private var active = [Active]()
    private var limit: Limit
    private var trapezoids = [Trapezoid]()

    /// Returns nil when the limit is reached.
    static func trapezoids(between edges: [Edge], filling fill: inout some CADSectionFill, tolerance: Double,
                           limit: inout Limit) throws -> [Trapezoid]? {
        let ordered = edges.sorted { ($0.start.y, $0.start.x) < ($1.start.y, $1.start.x) }
        var sweep = CADSectionSweep(edges: ordered, tolerance: tolerance, limit: limit)
        defer { limit = sweep.limit }
        guard try sweep.run(&fill) else { return nil }
        sweep.limit.trapezoids -= sweep.trapezoids.count
        return sweep.trapezoids
    }

    private init(edges: [Edge], tolerance: Double, limit: Limit) {
        self.edges = edges
        self.tolerance = tolerance
        self.limit = limit
    }

    private mutating func run(_ fill: inout some CADSectionFill) throws -> Bool {
        var ends = edges.map(\.end.y)
        ends.sort()
        var next = 0, nextEnd = 0
        var bottom = edges.first?.start.y ?? 0
        while nextEnd < ends.count {
            var started = next
            while started < edges.count, edges[started].start.y <= bottom { started += 1 }
            replaceEnded(at: bottom, with: next..<started)
            next = started
            while nextEnd < ends.count, ends[nextEnd] <= bottom { nextEnd += 1 }
            guard nextEnd < ends.count else { break }
            let top = next < edges.count ? min(ends[nextEnd], edges[next].start.y) : ends[nextEnd]
            var crosses = advance(to: top)
            if fill.covers(edges: active.count) {
                if crosses {
                    guard try order() else { return false }
                    crosses = hasCrossings
                }
                guard try crosses ? fillCrossedRow(from: bottom, to: top, &fill) : fillRow(from: bottom, to: top, &fill) else {
                    return false
                }
            }
            bottom = top
        }
        return trapezoids.count <= limit.trapezoids
    }

    /// Moves to the next row. Returns whether its edges may be out of order or cross.
    private mutating func advance(to top: Double) -> Bool {
        active.withUnsafeMutableBufferPointer { active in
            var low = -Double.infinity, high = -Double.infinity, middle = -Double.infinity
            var disordered = false
            for index in active.indices {
                let bottomX = active[index].high, topX = active[index].x(at: top), middleX = (bottomX + topX) * 0.5
                active[index].low = bottomX
                active[index].high = topX
                active[index].middle = middleX
                disordered = disordered || bottomX < low - tolerance || topX < high - tolerance || middleX < middle - tolerance
                low = max(low, bottomX)
                high = max(high, topX)
                middle = max(middle, middleX)
            }
            return disordered
        }
    }

    private mutating func fillCrossedRow(from bottom: Double, to top: Double, _ fill: inout some CADSectionFill) throws -> Bool {
        guard let crossings = try crossings(from: bottom, to: top),
              crossings.count <= limit.visits / active.count else { return false }
        var start = bottom
        for end in crossings + [top] where end > start {
            let middle = (start + end) * 0.5
            for index in active.indices { active[index].middle = active[index].x(at: middle) }
            guard try order(), try fillRow(from: start, to: end, &fill) else { return false }
            start = end
        }
        return true
    }

    /// Whether edges ordered by the middle of the row cross in it by more than rounding.
    private var hasCrossings: Bool {
        var low = -Double.infinity, high = -Double.infinity
        for edge in active {
            if edge.low < low - tolerance || edge.high < high - tolerance { return true }
            low = max(low, edge.low)
            high = max(high, edge.high)
        }
        return false
    }

    /// Sorts the row by its middle. Few edges change places from one row to
    /// the next. Coincident ones keep theirs, so that rounding does not divide
    /// the area beside them.
    private mutating func order() throws -> Bool {
        for index in active.indices.dropFirst() where active[index - 1].middle > active[index].middle + tolerance {
            let moved = active[index]
            var place = index
            while place > 0, active[place - 1].middle > moved.middle + tolerance {
                active[place] = active[place - 1]
                place -= 1
            }
            active[place] = moved
            guard try visit(index - place) else { return false }
        }
        return true
    }

    private mutating func visit(_ count: Int) throws -> Bool {
        if limit.visits / 65_536 != (limit.visits - count) / 65_536 { try Task.checkCancellation() }
        limit.visits -= count
        return limit.visits >= 0
    }

    /// Fills a row in which no edges cross.
    private mutating func fillRow(from bottom: Double, to top: Double, _ fill: inout some CADSectionFill) throws -> Bool {
        guard try visit(active.count), trapezoids.count <= limit.trapezoids else { return false }
        fill.begin()
        var left = -1
        for index in active.indices {
            let filled = fill.cross(active[index].edge)
            guard filled != (left >= 0) else { continue }
            if left >= 0 {
                let right = active[index].index
                if active[left].openRight != right || active[left].openTop != bottom {
                    if let area = area(beside: active[left]) { trapezoids.append(area) }
                    active[left].openRight = right
                    active[left].openBottom = bottom
                }
                active[left].openTop = top
            }
            left = filled ? index : -1
        }
        return true
    }

    /// The heights at which edges cross within a row, from the pairs whose
    /// order at its top differs from that at its bottom.
    private mutating func crossings(from bottom: Double, to top: Double) throws -> [Double]? {
        var row = active.map { (low: $0.low, high: $0.high) }.sorted { ($0.low, $0.high) < ($1.low, $1.high) }
        var crossings = [Double]()
        for index in row.indices {
            let edge = row[index]
            var place = index
            while place > 0, row[place - 1].high > edge.high {
                let other = row[place - 1]
                let low = edge.low - other.low, high = other.high - edge.high
                if low > tolerance, high > tolerance { crossings.append(bottom + (top - bottom) * (low / (low + high))) }
                row[place] = other
                place -= 1
            }
            row[place] = edge
            guard try visit(index - place) else { return nil }
        }
        return crossings.sorted()
    }

    /// Retires the edges that end at `y` and adds those that start there. A
    /// contour continues in the place of its last edge, which keeps the order.
    private mutating func replaceEnded(at y: Double, with started: Range<Int>) {
        var next = started.lowerBound, kept = 0
        var added = [Active]()
        for index in active.indices {
            if active[index].edge.end.y <= y {
                if let area = area(beside: active[index]) { trapezoids.append(area) }
                let x = active[index].edge.end.x
                while next < started.upperBound, edges[next].start.x < x {
                    added.append(Active(next, edges[next]))
                    next += 1
                }
                guard next < started.upperBound, edges[next].start.x == x else { continue }
                active[kept] = Active(next, edges[next])
                next += 1
            } else if kept != index {
                active[kept] = active[index]
            }
            kept += 1
        }
        active.removeLast(active.count - kept)
        for index in next..<started.upperBound { added.append(Active(index, edges[index])) }
        guard !added.isEmpty else { return }
        // Both are in order at `y`, where new edges start.
        active.append(contentsOf: added)
        var place = active.count - 1
        while let edge = added.last {
            if kept > 0, active[kept - 1].high > edge.high {
                kept -= 1
                active[place] = active[kept]
            } else {
                active[place] = added.removeLast()
            }
            place -= 1
        }
    }

    /// The trapezoid open beside an edge, unless it is no thicker than rounding.
    private func area(beside left: Active) -> Trapezoid? {
        guard left.openRight >= 0 else { return nil }
        let right = edges[left.openRight], bottom = left.openBottom, top = left.openTop
        let area = Trapezoid(bottomLeft: SIMD2(left.edge.x(at: bottom), bottom), bottomRight: SIMD2(right.x(at: bottom), bottom),
                             topRight: SIMD2(right.x(at: top), top), topLeft: SIMD2(left.edge.x(at: top), top),
                             leftDoubt: left.edge.doubt, rightDoubt: right.doubt)
        let low = area.bottomRight.x - area.bottomLeft.x, high = area.topRight.x - area.topLeft.x
        let longest = max(low, high, simd_length(area.topLeft - area.bottomLeft), simd_length(area.topRight - area.bottomRight))
        return (low + high) * 0.5 * (top - bottom) > tolerance * longest ? area : nil
    }
}
