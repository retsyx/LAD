import Foundation
import simd

/// The outlines of the parts in a section plane, near enough to the exact ones
/// to tell which parts overlap.
///
/// The display mesh follows a round surface by chords. They stray from it by
/// as much as a fit is tight or loose, so in the displayed outlines a pin that
/// only touches its hole overlaps it in slivers, and a press fit has gaps. But
/// the corners of the mesh and their normals are those of the exact surfaces,
/// which tells the surface between them: exactly on planes, cylinders, cones
/// and balls, and within a few percent of the chord's distance on others.
///
/// The sweep takes straight edges. So arcs of different parts that nearly
/// touch are divided at the same places, where the distances between their
/// chords are those between the arcs. Each outline is also drawn in by what
/// is uncertain about it: parts that touch stay apart, and any overlap that is
/// certain remains.
struct CADSectionOutlines {
    /// The line in which the plane cuts one triangle.
    struct Segment {
        let start, end: SIMD2<Double>
        /// The place of the triangle's first corner in its solid's indices.
        let triangle: Int
    }

    /// A solid's triangles, with the plane and its axes in their coordinates.
    struct Source {
        let positions, normals: [Float]
        let indices: [Int32]
        /// The face of each triangle.
        let faces: [CADFeatureID?]
        let plane, horizontal, vertical: SIMD4<Double>
    }

    /// The part of an outline between two nodes on one face, bent as the
    /// normals at its ends tell. They point out of the material.
    private struct Arc {
        let outline: Int
        /// The triangle whose surface tells the points between the ends better than their normals do, if so.
        let triangle: Int?
        let start, end: SIMD2<Double>
        let startNormal, endNormal: SIMD2<Double>
        /// 1 where the material is on the right on the way from `start` to `end`, and -1 where it is on the left.
        let side: Int
        /// How far the arc strays from its chord, at most.
        let height: Double
        /// How far it strays from the displayed outline, at most.
        let stray: Double
        /// How far it may be from the exact outline.
        let doubt: Double

        init(outline: Int, triangle: Int?, side: Int, start: SIMD2<Double>, startNormal: SIMD2<Double>, end: SIMD2<Double>,
             endNormal: SIMD2<Double>, moved: Double, doubt: Double) {
            self.outline = outline
            self.triangle = triangle
            self.side = side
            self.start = start
            self.end = end
            self.startNormal = startNormal
            self.endNormal = endNormal
            let chord = end - start
            let isBent = isGentle(startNormal, endNormal) || triangle != nil && simd_dot(startNormal, endNormal) > -0.9
            height = !isBent ? 0 : 0.6 * max(abs(simd_dot(chord, startNormal)), abs(simd_dot(chord, endNormal)))
                / (1 + simd_length(startNormal + endNormal) / 2)
            stray = height + moved
            self.doubt = doubt
        }

        /// `share` is the place on the chord that the point lies beside.
        func point(at share: Double) -> SIMD2<Double> {
            let chord = end - start, place = start + share * chord
            guard height > 0 else { return place }
            let normal = startNormal + share * (endNormal - startNormal), length = simd_length(normal)
            // How far a round arc rises above its chord.
            let rise = 2 * share * (1 - share) * (share * simd_dot(chord, endNormal) - (1 - share) * simd_dot(chord, startNormal)) / (1 + length)
            return place + rise / length * normal
        }

        /// The place on the chord that a point lies beside, which can be beyond its ends.
        func share(of point: SIMD2<Double>) -> Double {
            let chord = end - start, turn = endNormal - startNormal, offset = point - start
            guard height > 0 else { return simd_dot(offset, chord) / simd_length_squared(chord) }
            /// How far ahead of the place at a share the point is.
            func ahead(_ share: Double) -> Double { Double(side) * determinant(offset - share * chord, startNormal + share * turn) }
            let first = ahead(0), last = ahead(1)
            if first <= 0 { return first / simd_length(chord) }
            if last >= 0 { return 1 + last / simd_length(chord) }
            // Linear along a round arc, and all but so along others.
            var (low, high) = ((share: 0.0, ahead: first), (share: 1.0, ahead: last)), share = 0.0
            for _ in 0..<4 {
                share = low.share + (high.share - low.share) * low.ahead / (low.ahead - high.ahead)
                let found = ahead(share)
                if abs(found) < 1e-9 { break }
                if found > 0 { low = (share, found) } else { high = (share, found) }
            }
            return share
        }

        /// How far outside the arc a point lies.
        func distance(to point: SIMD2<Double>) -> Double {
            let share = share(of: point)
            return simd_dot(point - self.point(at: share), simd_normalize(startNormal + share * (endNormal - startNormal)))
        }
    }

    private struct Outline {
        /// The caller's place for the solid.
        let place: Int
        let owner: Int
        let source: Source
        let arcs: Range<Int>
        var nearlyTouches = false
    }

    private var arcs = [Arc]()
    private var outlines = [Outline]()
    /// Where arcs are divided, as shares of their chords.
    private var divisions = [(arc: Int, share: Double, isNew: Bool)]()
    /// How far every outline is drawn in at least, in millimeters. It exceeds
    /// what rounding and the CAD kernel's tolerances do to surfaces that touch.
    private let inset: Double
    private let mesh: PreviewMesh
    private lazy var cones = Set((mesh.topology?.faces ?? []).filter { $0.type == "CONE" }.map(\.id))

    init(mesh: PreviewMesh) {
        self.mesh = mesh
        inset = max(1e-4, 4 * Double(Float(mesh.bounds.map(abs).max() ?? 0).ulp))
    }

    // MARK: From the mesh to arcs

    /// Where two segments meet, and what the faces beside it tell about its exact place.
    private struct Node {
        var place: SIMD2<Double>
        /// The squares of the normals and their products with the distances, for a least squares fit.
        private var xx = 0.0, xy = 0.0, yy = 0.0
        private var distances = SIMD2<Double>.zero, insets = SIMD2<Double>.zero
        private(set) var skew = 0.0
        /// The side of the mesh that the node lies on, and the first two segments that meet there.
        private var side = SIMD2<Int32>.zero
        private var segments = (0, 0)
        private var count = 0
        /// Two faces that meet here at an edge, if just two do.
        private var faces: (SurfacePoint, SurfacePoint?)?

        init(place: SIMD2<Double>) { self.place = place }

        mutating func add(_ point: SurfacePoint, of segment: Int) {
            xx += point.normal.x * point.normal.x
            xy += point.normal.x * point.normal.y
            yy += point.normal.y * point.normal.y
            distances += point.distance * point.normal
            insets -= point.inset * point.normal
            skew = max(skew, point.skew)
            count += 1
            if count == 1 {
                side = point.side
                segments.0 = segment
                faces = (point, nil)
            } else if count == 2, side == point.side {
                segments.1 = segment
                faces = nil
            } else {
                faces = count == 2 ? faces.map { ($0.0, point) } : nil
                count = 3
            }
        }

        /// The two segments between which one face goes on.
        var continued: (Int, Int)? { count == 2 ? segments : nil }

        var distance: SIMD2<Double> { edge ?? solve(distances) }
        var inset: SIMD2<Double> { solve(insets) }

        /// Where two faces meet at an angle, however flat. As one of them bends, that can be far along both.
        private var edge: SIMD2<Double>? {
            guard case let (one, two?)? = faces else { return nil }
            let along = SIMD2(one.normal.y, -one.normal.x), slope = simd_dot(two.normal, along), alike = simd_dot(one.normal, two.normal)
            let bend = alike * (alike * two.bend - one.bend) / 2, apart = alike * one.distance - two.distance
            let square = slope * slope - 4 * bend * apart
            guard square > 1e-4 else { return nil }
            // Of the two places where they cross, the one where they do so as in the display.
            let root = determinant(one.displayed, two.displayed) < 0 ? square.squareRoot() : -square.squareRoot()
            let way = slope * root > 0 ? -2 * apart / (slope + root) : (root - slope) / (2 * bend)
            return way * along + (one.distance - one.bend * way * way / 2) * one.normal
        }

        private func solve(_ sum: SIMD2<Double>) -> SIMD2<Double> {
            let middle = (xx + yy) / 2, half = (xx - yy) / 2, spread = simd_length(SIMD2(half, xy))
            // Faces that meet smoothly leave the way along them open.
            guard middle - spread < 1e-3 * (middle + spread) else {
                return SIMD2(yy * sum.x - xy * sum.y, xx * sum.y - xy * sum.x) / (xx * yy - xy * xy)
            }
            let axis = simd_normalize(half > 0 ? SIMD2(half + spread, xy) : SIMD2(xy, spread - half))
            return axis * (simd_dot(axis, sum) / (middle + spread))
        }
    }

    mutating func add(_ segments: [Segment], at place: Int, owner: Int, from source: Source) throws {
        var places = [SIMD2<Double>: Int](minimumCapacity: segments.count)
        var nodes = [Node]()
        nodes.reserveCapacity(segments.count)
        func node(at place: SIMD2<Double>) -> Int {
            if let known = places[place] { return known }
            places[place] = nodes.count
            nodes.append(Node(place: place))
            return nodes.count - 1
        }
        var ends = [(start: (node: Int, normal: SIMD2<Double>), end: (node: Int, normal: SIMD2<Double>), side: Int, triangle: Int?, doubt: Double)]()
        ends.reserveCapacity(segments.count)
        var bends = [Double]()
        bends.reserveCapacity(segments.count)
        for (index, segment) in segments.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            let patch = patch(of: segment.triangle, in: source), sides = patch.ends
            var first = patch.surface(at: sides.start), second = patch.surface(at: sides.end)
            let chord = segment.end - segment.start
            if !patch.isRound {
                // The normals at both ends do not tell all about the bend between.
                let error = 0.1 * max(abs(simd_dot(chord, first.normal)), abs(simd_dot(chord, second.normal))) * (1 - simd_dot(first.normal, second.normal))
                first.inset += error
                second.inset += error
                first.doubt += 4 * error
                second.doubt += 4 * error
            }
            first.bend = simd_dot(second.normal - first.normal, chord) / simd_length_squared(chord)
            second.bend = first.bend
            let side = determinant(chord, first.normal + second.normal) > 0 ? 1 : -1
            first.displayed = Double(side) * SIMD2(-chord.y, chord.x)
            second.displayed = first.displayed
            let start = node(at: segment.start), end = node(at: segment.end)
            nodes[start].add(first, of: index)
            nodes[end].add(second, of: index)
            bends.append(first.bend)
            ends.append(((start, first.normal), (end, second.normal), side,
                         patch.isRound || patch.isSmooth && !isGentle(first.normal, second.normal) ? segment.triangle : nil, max(first.doubt, second.doubt)))
        }
        let distances = nodes.map { $0.distance }
        for index in nodes.indices { nodes[index].place += distances[index] }
        for index in ends.indices {
            func turn(_ end: inout (node: Int, normal: SIMD2<Double>)) {
                let along = SIMD2(end.normal.y, -end.normal.x)
                end.normal = simd_normalize(end.normal + bends[index] * simd_dot(distances[end.node], along) * along)
            }
            turn(&ends[index].start)
            turn(&ends[index].end)
        }

        // Between corners of the mesh a normal is less certain than the place.
        // The bend of a surface goes on across its triangles, which gives it
        // from the places and normals on both sides.
        let known = ends
        func normal(_ segment: Int, at node: Int) -> SIMD2<Double> {
            known[segment].start.node == node ? known[segment].start.normal : known[segment].end.normal
        }
        for index in nodes.indices where nodes[index].skew > inset {
            guard let (one, two) = nodes[index].continued else { continue }
            let up = normal(one, at: index), along = SIMD2(up.y, -up.x)
            var turn = 0.0, weight = 0.0, longest = 0.0
            for segment in [one, two] {
                let other = known[segment].start.node == index ? known[segment].end : known[segment].start
                let chord = nodes[other.node].place - nodes[index].place, length = simd_length(chord)
                guard length > 0 else { continue }
                let x = simd_dot(chord, along), y = simd_dot(chord, up)
                turn += (3 * atan2(x < 0 ? -y : y, abs(x)) + atan2(simd_dot(other.normal, along), simd_dot(other.normal, up))) / length
                weight += 2 / length
                longest = max(longest, length)
            }
            guard weight > 0 else { continue }
            let limit = nodes[index].skew / longest, angle = min(max(turn / weight, -limit), limit)
            let turned = up * cos(angle) - along * sin(angle)
            for segment in [one, two] {
                if known[segment].start.node == index { ends[segment].start.normal = turned } else { ends[segment].end.normal = turned }
            }
        }

        let insets = nodes.map { $0.inset }, first = arcs.count
        for (start, end, side, triangle, doubt) in ends {
            let from = nodes[start.node].place + insets[start.node], to = nodes[end.node].place + insets[end.node]
            guard from != to else { continue }
            arcs.append(Arc(outline: outlines.count, triangle: triangle, side: side, start: from, startNormal: start.normal, end: to, endNormal: end.normal,
                            moved: max(simd_length(distances[start.node]) + simd_length(insets[start.node]),
                                       simd_length(distances[end.node]) + simd_length(insets[end.node])),
                            doubt: doubt))
        }
        outlines.append(Outline(place: place, owner: owner, source: source, arcs: first..<arcs.count))
    }

    private mutating func patch(of triangle: Int, in source: Source) -> Patch {
        Patch(triangle: triangle, of: source, inset: inset, isCone: source.faces[triangle / 3].map { cones.contains($0) } ?? false)
    }

    /// The exact surface beside a point of the displayed outline, in the section plane.
    private struct SurfacePoint {
        /// How far the surface is along `normal`, and how far to draw it in.
        var distance = 0.0
        var inset: Double
        /// How far the surface may be from there.
        var doubt: Double
        var normal: SIMD2<Double>
        /// How unevenly the surface bends over the triangle, in millimeters.
        var skew = 0.0
        /// How fast the normal turns along the outline.
        var bend = 0.0
        /// The way out of the displayed outline.
        var displayed = SIMD2<Double>.zero
        /// The corners of the mesh between which the point lies.
        var side = SIMD2<Int32>.zero
    }

    /// The exact surface over one triangle, as its corners and their normals
    /// tell it. Points are given by their shares of the three corners.
    private struct Patch {
        private let horizontal, vertical: SIMD4<Double>
        private let ids: SIMD3<Int32>
        private let places, normals: (SIMD3<Double>, SIMD3<Double>, SIMD3<Double>)
        /// How far the corners are from the plane.
        private let distances: SIMD3<Double>
        private let facing: SIMD3<Double>
        /// Whether the normals tell one gentle bend, and whether that keeps to the triangle.
        let isSmooth: Bool
        private let isFlat: Bool
        private let inset, skew: Double
        /// Whether the surface is that of a plane, a cylinder, a cone or a ball, whose every point is known.
        let isRound: Bool
        /// The distances of the corners from the tip of a cone, or alike where it is none.
        private var reach = SIMD3<Double>(repeating: 1)
        /// How the normals at the ends of each side lean along it, for the
        /// sides from the first corner to the second and on around.
        private let leans: (SIMD2<Double>, SIMD2<Double>, SIMD2<Double>)

        init(triangle: Int, of source: Source, inset: Double, isCone: @autoclosure () -> Bool) {
            horizontal = source.horizontal
            vertical = source.vertical
            self.inset = inset
            let ids = SIMD3(source.indices[triangle], source.indices[triangle + 1], source.indices[triangle + 2])
            func corner(_ id: Int32, _ values: [Float]) -> SIMD3<Double> {
                let start = Int(id) * 3
                return SIMD3(Double(values[start]), Double(values[start + 1]), Double(values[start + 2]))
            }
            let (a, b, c) = (corner(ids.x, source.positions), corner(ids.y, source.positions), corner(ids.z, source.positions))
            let (na, nb, nc) = (corner(ids.x, source.normals), corner(ids.y, source.normals), corner(ids.z, source.normals))
            self.ids = ids
            places = (a, b, c)
            normals = (na, nb, nc)
            func distance(_ place: SIMD3<Double>) -> Double { CADSectionPlane.renderedDistance(of: SIMD4(place, 1), from: source.plane) }
            distances = SIMD3(distance(a), distance(b), distance(c))
            leans = (SIMD2(simd_dot(b - a, na), simd_dot(b - a, nb)), SIMD2(simd_dot(c - b, nb), simd_dot(c - b, nc)),
                     SIMD2(simd_dot(a - c, nc), simd_dot(a - c, na)))
            isSmooth = isGentle(na, nb) && isGentle(nb, nc) && isGentle(nc, na)
            guard isSmooth else {
                let across = simd_cross(b - a, c - a)
                facing = simd_length(across) > 0 ? simd_normalize(across) : na
                (isFlat, isRound, skew) = (true, false, 0)
                return
            }
            facing = na
            isFlat = max(simd_reduce_max(abs(leans.0)), simd_reduce_max(abs(leans.1)), simd_reduce_max(abs(leans.2))) < inset / 8
            guard !isFlat else {
                (isRound, skew) = (true, 0)
                return
            }
            // A surface that bends evenly leaves both ends of a side at the same angle.
            let uneven = max(abs(leans.0.sum()), abs(leans.1.sum()), abs(leans.2.sum()))
            guard uneven > inset else {
                // A cylinder has a straight side, and a ball bends alike along all three.
                let lengths = SIMD3(simd_distance(a, b), simd_distance(b, c), simd_distance(c, a))
                let turns = lengths * SIMD3(simd_distance(na, nb), simd_distance(nb, nc), simd_distance(nc, na))
                let bends = SIMD3(leans.0.y, leans.1.y, leans.2.y) / (lengths * lengths)
                (isRound, skew) = (turns.min() < inset || (bends.max() - bends.min()) * pow(lengths.max(), 2) < inset, uneven)
                return
            }
            // A cone bends the less the farther from its tip. The two sides that
            // bend most tell how much farther their ends are than their common corner.
            let bends = SIMD3(leans.0.x * leans.0.y, leans.1.x * leans.1.y, leans.2.x * leans.2.y)
            let least = bends.x == bends.max() ? 0 : bends.y == bends.max() ? 1 : 2
            let (from, to) = least == 0 ? (leans.1, leans.2) : least == 1 ? (leans.2, leans.0) : (leans.0, leans.1)
            isRound = isCone() && from.x * from.y < 0 && to.x * to.y < 0
            skew = isRound ? 0 : uneven
            guard isRound else { return }
            reach[least] = abs(to.x / to.y)
            reach[(least + 1) % 3] = abs(from.y / from.x)
        }

        /// Where the plane crosses two sides of the triangle, in the order in which the ends of its segment were found.
        var ends: (start: SIMD3<Double>, end: SIMD3<Double>) {
            func crossing(_ from: Int, _ to: Int) -> SIMD3<Double> {
                var shares = SIMD3<Double>.zero
                shares[to] = distances[from] / (distances[from] - distances[to])
                shares[from] = 1 - shares[to]
                return shares
            }
            let isKept = (distances.x <= 0, distances.y <= 0, distances.z <= 0)
            return (isKept.0 != isKept.1 ? crossing(0, 1) : crossing(1, 2),
                    isKept.0 != isKept.1 && isKept.1 != isKept.2 ? crossing(1, 2) : crossing(2, 0))
        }

        /// The exact outline beside a point of the displayed one, drawn in.
        func point(at shares: SIMD3<Double>) -> SIMD2<Double> {
            let place = SIMD4(blend(places, shares), 1), found = surface(at: shares)
            return SIMD2(simd_dot(horizontal, place), simd_dot(vertical, place)) + (found.distance - found.inset) * found.normal
        }

        func surface(at shares: SIMD3<Double>) -> SurfacePoint {
            let weights = shares * reach, whole = weights.sum()
            let blended = blend(normals, weights) / whole, length = simd_length(blended)
            let normal = isSmooth ? blended / length : simd_dot(facing, blended) < 0 ? -facing : facing
            let across = inPlane(normal), slope = simd_length(across)
            var side = SIMD2<Int32>.zero
            if shares.min() == 0 {
                let (one, two) = shares.z == 0 ? (ids.x, ids.y) : shares.x == 0 ? (ids.y, ids.z) : (ids.z, ids.x)
                side = SIMD2(min(one, two), max(one, two))
            }
            // The surface all but lies in the plane, where its outline is anyone's guess.
            guard slope > 1e-3 else { return SurfacePoint(inset: inset, doubt: 1_000 * inset, normal: slope > 0 ? across / slope : SIMD2(1, 0), side: side) }
            // A distance from the surface is longer within the plane that crosses it.
            var found = SurfacePoint(inset: (inset + 0.05 * skew) / slope, doubt: (inset + 0.2 * skew) / slope, normal: across / slope, skew: skew, side: side)
            guard !isFlat else { return found }
            func rise(_ from: Int, _ to: Int, _ lean: SIMD2<Double>) -> Double {
                let (start, end) = (reach[from] * lean.x, reach[to] * lean.y)
                return shares[from] * shares[to] * (end - start + (end + start) * (shares[to] - shares[from]))
            }
            let height = (rise(0, 1, leans.0) + rise(1, 2, leans.1) + rise(2, 0, leans.2)) / whole / (1 + length)
            // The way there, and how the normal turns on it.
            let way = found.normal.x * horizontal + found.normal.y * vertical
            let along = SIMD3(way.x, way.y, way.z) - slope * normal, turn = turning(along: along, from: blended, whole: whole)
            // The slope at which the surface meets the plane there. The less it
            // is, the farther an error reaches, and the more it differs from
            // the slope here, the more depends on how evenly the surface bends.
            let steepness = max(0, slope * slope + 2 * simd_dot(along, turn) * height).squareRoot()
            let distance = 2 * height / (slope + steepness)
            found.doubt = (inset + 0.2 * skew) / max(1e-3, min(slope, steepness)) + 4 * abs(distance) * abs(slope - steepness) / max(slope, steepness)
            guard abs(distance) < simd_length(places.1 - places.0) + simd_length(places.2 - places.0) else { return found }
            found.distance = distance
            let turned = inPlane(normal + distance * turn)
            if isGentle(turned, found.normal * simd_length(turned)) { found.normal = simd_normalize(turned) }
            return found
        }

        /// How fast the normal turns in a direction along the triangle.
        private func turning(along direction: SIMD3<Double>, from normal: SIMD3<Double>, whole: Double) -> SIMD3<Double> {
            let first = places.1 - places.0, second = places.2 - places.0
            let aa = simd_length_squared(first), ab = simd_dot(first, second), bb = simd_length_squared(second), area = aa * bb - ab * ab
            guard area > 1e-12 * aa * bb else { return .zero }
            let x = simd_dot(first, direction), y = simd_dot(second, direction)
            let (one, two) = ((bb * x - ab * y) / area, (aa * y - ab * x) / area)
            let weights = SIMD3(-one - two, one, two) * reach
            return (blend(normals, weights) - weights.sum() * normal) / whole
        }

        private func blend(_ corners: (SIMD3<Double>, SIMD3<Double>, SIMD3<Double>), _ shares: SIMD3<Double>) -> SIMD3<Double> {
            shares.x * corners.0 + shares.y * corners.1 + shares.z * corners.2
        }

        private func inPlane(_ vector: SIMD3<Double>) -> SIMD2<Double> {
            SIMD2(simd_dot(horizontal, SIMD4(vector, 0)), simd_dot(vertical, SIMD4(vector, 0)))
        }
    }

    // MARK: Where parts nearly touch

    /// Divides the outlines of different owners alike where they nearly
    /// touch. Returns false if that would exceed `limit`.
    mutating func divideAlike(limit: inout CADSectionSweep.Limit) throws -> Bool {
        /// `column` is the first of the columns that it reaches into.
        struct Box {
            let arc, owner, column: Int
            let low, high: SIMD2<Double>
        }
        guard let first = outlines.first, outlines.contains(where: { $0.owner != first.owner }) else { return true }
        let left = arcs.reduce(Double.infinity) { min($0, $1.start.x, $1.end.x) }
        let right = arcs.reduce(-Double.infinity) { max($0, $1.start.x, $1.end.x) }
        // Columns keep an arc from meeting all others at its height.
        let columns = min(64, 1 + arcs.count / 64), scale = Double(columns) / max(right - left, inset)
        func column(at x: Double) -> Int { max(0, min(columns - 1, Int((x - left) * scale))) }
        let boxes = arcs.enumerated().map { index, arc in
            let low = simd_min(arc.start, arc.end) - arc.stray
            return Box(arc: index, owner: outlines[arc.outline].owner, column: column(at: low.x), low: low, high: simd_max(arc.start, arc.end) + arc.stray)
        }.sorted { $0.low.y < $1.low.y }
        var active = [[Box]](repeating: [], count: columns), beside = [(Int, Int)]()
        for (count, box) in boxes.enumerated() {
            if count.isMultiple(of: 128) { try Task.checkCancellation() }
            for column in box.column...column(at: box.high.x) {
                limit.visits -= active[column].count
                guard limit.visits >= 0 else { return false }
                var kept = 0
                for place in active[column].indices {
                    let other = active[column][place]
                    guard other.high.y >= box.low.y else { continue }
                    if other.low.x <= box.high.x, other.high.x >= box.low.x, other.owner != box.owner, max(box.column, other.column) == column,
                       nearlyTouch(arcs[box.arc], arcs[other.arc]) {
                        outlines[arcs[box.arc].outline].nearlyTouches = true
                        outlines[arcs[other.arc].outline].nearlyTouches = true
                        if divideAlike(box.arc, other.arc) { beside.append((box.arc, other.arc)) }
                    }
                    if kept != place { active[column][kept] = other }
                    kept += 1
                }
                active[column].removeLast(active[column].count - kept)
                active[column].append(box)
            }
        }
        // An arc is also divided where those beside it are for others' sake.
        sortDivisions()
        for _ in 0..<4 where divisions.contains(where: \.isNew) {
            var places = [Int](repeating: 0, count: arcs.count + 1)
            for division in divisions { places[division.arc + 1] += 1 }
            for index in arcs.indices { places[index + 1] += places[index] }
            let known = divisions
            for index in divisions.indices { divisions[index].isNew = false }
            for (one, two) in beside {
                for (arc, other) in [(one, two), (two, one)] {
                    for division in known[places[arc]..<places[arc + 1]] where division.isNew { divide(other, beside: arcs[arc].point(at: division.share)) }
                }
            }
            limit.visits -= divisions.count
            guard limit.visits >= 0 else { return false }
            sortDivisions()
        }
        return true
    }

    /// Whether two arcs may be nearer than their parts are drawn wrong.
    private func nearlyTouch(_ first: Arc, _ second: Arc) -> Bool {
        let reach = first.stray + second.stray
        func isNear(_ arc: Arc, _ other: Arc) -> Bool {
            let along = simd_normalize(arc.end - arc.start)
            let start = determinant(along, other.start - arc.start), end = determinant(along, other.end - arc.start)
            return min(start, end) <= reach && max(start, end) >= -reach
        }
        return isNear(first, second) && isNear(second, first)
    }

    /// Divides two arcs at each other's ends, and further where they bend
    /// apart. Returns whether they run beside each other.
    private mutating func divideAlike(_ first: Int, _ second: Int) -> Bool {
        let a = arcs[first], b = arcs[second]
        guard max(a.height, b.height) > inset / 8,
              abs(simd_dot(simd_normalize(a.startNormal + a.endNormal), simd_normalize(b.startNormal + b.endNormal))) > 0.9 else { return false }
        let ends = (a.share(of: b.start), a.share(of: b.end))
        let low = max(0, min(ends.0, ends.1)), high = min(1, max(ends.0, ends.1))
        guard low < high else { return false }
        // The distance between the arcs, and what it is not between their chords.
        func distance(_ share: Double) -> Double { b.distance(to: a.point(at: share)) }
        let start = distance(low), middle = distance((low + high) / 2), end = distance(high)
        let bend = abs(middle - (start + end) / 2)
        // Far enough apart, or into each other, their chords tell the same.
        if start * end > 0, min(abs(start), abs(middle), abs(end)) > a.height + b.height + inset { return false }
        let count = min(32, max(1, Int((4 * bend / inset).squareRoot().rounded(.up))))
        for step in 0...count {
            let point = a.point(at: low + (high - low) * Double(step) / Double(count))
            divide(first, beside: point)
            divide(second, beside: point)
        }
        return true
    }

    private mutating func divide(_ arc: Int, beside point: SIMD2<Double>) {
        guard arcs[arc].height > inset / 8 else { return }
        let share = arcs[arc].share(of: point)
        if share > 0, share < 1 { divisions.append((arc, share, true)) }
    }

    /// Puts the divisions in order and drops new ones that repeat another or an end.
    private mutating func sortDivisions() {
        divisions.sort { Double($0.arc) + $0.share < Double($1.arc) + $1.share }
        var kept = 0
        for division in divisions where division.share > 1e-6 && division.share < 1 - 1e-6 {
            // So near to each other, the chords from both tell the same.
            let near = max(1e-6, inset / (32 * arcs[division.arc].height))
            if kept > 0, divisions[kept - 1].arc == division.arc, division.share <= divisions[kept - 1].share + near {
                divisions[kept - 1].isNew = divisions[kept - 1].isNew && division.isNew
            } else {
                divisions[kept] = division
                kept += 1
            }
        }
        divisions.removeLast(divisions.count - kept)
    }

    /// The outlines that nearly touch those of another owner. The displayed
    /// ones tell enough about the rest.
    mutating func nearlyTouching() -> [(place: Int, edges: [CADSectionSweep.Edge])] {
        var next = 0
        return outlines.filter(\.nearlyTouches).map { outline in
            var edges = [CADSectionSweep.Edge]()
            edges.reserveCapacity(outline.arcs.count)
            while next < divisions.count, divisions[next].arc < outline.arcs.lowerBound { next += 1 }
            for index in outline.arcs {
                let arc = arcs[index]
                var from = arc.start
                func go(to point: SIMD2<Double>) {
                    if from.y < point.y {
                        edges.append(.init(start: from, end: point, change: arc.side, doubt: arc.doubt))
                    } else if from.y > point.y {
                        edges.append(.init(start: point, end: from, change: -arc.side, doubt: arc.doubt))
                    }
                    from = point
                }
                if next < divisions.count, divisions[next].arc == index {
                    let patch = arc.triangle.map { self.patch(of: $0, in: outline.source) }, ends = patch?.ends
                    /// Beside a place on the displayed outline.
                    func point(_ share: Double) -> SIMD2<Double>? {
                        guard let patch, let ends else { return nil }
                        return patch.point(at: ends.start + share * (ends.end - ends.start))
                    }
                    var longer = 1.0
                    if let start = point(0), let end = point(1), start != end { longer = simd_distance(arc.start, arc.end) / simd_distance(start, end) }
                    while next < divisions.count, divisions[next].arc == index {
                        let share = divisions[next].share
                        let near = point(share).flatMap { point(share + longer * (share - arc.share(of: $0))) }
                        go(to: near ?? arc.point(at: share))
                        next += 1
                    }
                }
                go(to: arc.end)
            }
            // A solid that is inside out has its normals inside.
            let area = edges.reduce(0) { $0 - Double($1.change) * ($1.start.x + $1.end.x) * ($1.end.y - $1.start.y) }
            if area < 0 { for index in edges.indices { edges[index].change *= -1 } }
            return (outline.place, edges)
        }
    }
}

extension CADSectionOutlines {
    /// Where the exact surface leaves a place out that the plane cuts from the
    /// mesh, its outline turns back around it. That is not material.
    struct Fill: CADSectionFill {
        private var depth = 0
        func covers(edges count: Int) -> Bool { count.isMultiple(of: 2) }
        mutating func begin() { depth = 0 }
        mutating func cross(_ edge: CADSectionSweep.Edge) -> Bool {
            depth += edge.change
            return depth > 0
        }
    }
}

/// Whether normals at both ends of a chord belong to one gentle bend.
private func isGentle<Vector: SIMD>(_ first: Vector, _ second: Vector) -> Bool where Vector.Scalar == Double {
    (first * second).sum() > 0.5
}

private func determinant(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double { a.x * b.y - a.y * b.x }
