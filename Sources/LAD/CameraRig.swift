import Foundation
import simd

/// Orbit camera in the Z-up CAD coordinate system. All arithmetic stays in Double precision.
struct CameraRig: Equatable {
    /// How far along each world axis, in millimetres, the camera and its target
    /// can be from the origin: the range of a render's camera arguments, so an
    /// agent can reproduce every view of the user's.
    static let maximumCoordinate = 1_000_000.0

    var target = SIMD3<Double>(0, 0, 0)
    /// Design bounds center, independent of cursor zoom and view panning.
    /// Orbits that start off the design turn about it.
    var orbitCenter = SIMD3<Double>(0, 0, 0)
    var distance: Double = 180
    var radius: Double = 50
    /// The distance the design was last fitted at, in design radii.
    private(set) var fittedRadii: Double = 3.6
    var yaw: Double = -.pi / 4
    var elevation: Double = 0.6154797087
    /// Positive roll turns the image counterclockwise.
    var roll: Double = 0
    var usesOrthographicProjection = false
    let fieldOfView: Double = 38

    var backward: SIMD3<Double> {
        SIMD3(cos(elevation) * cos(yaw), cos(elevation) * sin(yaw), sin(elevation))
    }
    private var viewAxes: (right: SIMD3<Double>, up: SIMD3<Double>) {
        let levelRight = SIMD3(-sin(yaw), cos(yaw), 0)
        let levelUp = simd_cross(backward, levelRight)
        return (right: levelRight * cos(roll) - levelUp * sin(roll),
                up: levelRight * sin(roll) + levelUp * cos(roll))
    }
    var right: SIMD3<Double> { viewAxes.right }
    var up: SIMD3<Double> { viewAxes.up }
    var position: SIMD3<Double> { target + backward * distance }
    /// Where the view is drawn from. A parallel projection looks the same from
    /// anywhere on its sightline, so its eye stays clear of the design. Zooming
    /// in then only magnifies, and never takes the eye into the design, where
    /// the near plane would cut it away.
    var eye: SIMD3<Double> { position + backward * orthographicSetback }
    /// How far a parallel projection's eye stands behind `position`. The design
    /// lies within `radius` of its center; the same again keeps parts moved
    /// since it was framed ahead of the eye.
    var orthographicSetback: Double {
        guard usesOrthographicProjection else { return 0 }
        return max(simd_dot(orbitCenter - target, backward) + 2 * radius - distance, 0)
    }
    var tangent: Double { tan(fieldOfView * .pi / 360) }
    /// Half the visible vertical extent, matching perspective at the target.
    var orthographicScale: Double { distance * tangent }

    /// The sphere around `bounds`, or nil where they are too large to calculate one.
    private static func sphere(around bounds: [Double]) -> (center: SIMD3<Double>, radius: Double)? {
        guard bounds.count == 6 else { return nil }
        let low = SIMD3(bounds[0], bounds[1], bounds[2])
        let high = SIMD3(bounds[3], bounds[4], bounds[5])
        let center = (low + high) / 2, radius = simd_length(high - low) / 2
        guard radius.isFinite, (0..<3).allSatisfy({ center[$0].isFinite }) else { return nil }
        return (center, max(radius, 0.001))
    }

    mutating func fit(bounds: [Double], width: Double, height: Double) {
        guard let sphere = Self.sphere(around: bounds) else { return }
        target = sphere.center
        orbitCenter = target
        radius = sphere.radius
        let aspect = max(width, 1) / max(height, 1)
        let angle = atan(tangent * min(aspect, 1))
        distance = radius / sin(angle) * 1.12
        fittedRadii = distance / radius
    }

    /// Orbit about and limit zoom by new design bounds without moving the
    /// camera, for another display of the same design.
    mutating func adoptBounds(_ bounds: [Double]) {
        guard let sphere = Self.sphere(around: bounds) else { return }
        orbitCenter = sphere.center
        radius = sphere.radius
    }

    /// Intersect a screen ray at design-center depth while it is ahead of the
    /// camera, or in a parallel view at the target's depth while that lies on
    /// the design. Surface zoom can move `target` far behind the design;
    /// using that target's depth after a missed hit can zoom past the design.
    func planeAnchor(x: Double, y: Double, width: Double, height: Double) -> SIMD3<Double> {
        let centerOffset = simd_dot(orbitCenter - target, backward)
        let depthOffset: Double
        if usesOrthographicProjection {
            // Depth leaves a parallel view unchanged, but perspective is seen
            // from `distance` in front of the target. Keep the depth surface
            // zoom reached on the design, so a missed hit close up does not
            // sink the target into it.
            depthOffset = abs(centerOffset) <= radius ? 0 : centerOffset
        } else {
            // A close surface zoom can intentionally pass the design center.
            // Keep the fallback in front of the camera in that case.
            depthOffset = distance > centerOffset ? centerOffset : 0
        }
        let extent = usesOrthographicProjection ? orthographicScale : (distance - depthOffset) * tangent
        let units = 2 * extent / max(height, 1)
        return target + backward * depthOffset
            + right * ((x - width / 2) * units) + up * ((y - height / 2) * units)
    }

    /// Uniformly scales camera and orbit target around the world-space anchor.
    /// This preserves the anchor's projection in either camera mode. Zooming out
    /// ends where the view would leave its range.
    mutating func zoom(factor: Double, anchor: SIMD3<Double>) {
        guard factor.isFinite, factor > 0, anchor.x.isFinite, anchor.y.isFinite, anchor.z.isFinite else { return }
        let next = min(max(distance * factor, radius * 0.003), radius * 100_000)
        let actual = next / distance
        var zoomed = self
        zoomed.target = anchor + (target - anchor) * actual
        zoomed.distance = next
        let range = range.including(self), start = self
        if let view = zoomed.inside(range) {
            self = view
        } else if actual > 1 {
            self = Self.farthest(from: 1, toward: actual, in: range) { start.scaled(by: $0, about: anchor) } ?? self
        } else {
            // The anchor is out of range: come closer without all of the way to it.
            self = Self.farthest(from: 0, toward: 1, in: range) { amount in
                var view = zoomed
                view.target = start.target + (zoomed.target - start.target) * amount
                return view
            } ?? self
        }
    }

    /// Follows the pointer, in each screen direction as far as the view's range goes.
    mutating func pan(dx: Double, dy: Double, height: Double) {
        let units = 2 * orthographicScale / max(height, 1)
        let across = right * (-dx * units), along = up * (dy * units)
        func moved(_ camera: CameraRig, by offset: SIMD3<Double>) -> CameraRig {
            var view = camera
            view.target += offset
            return view
        }
        let range = range.including(self)
        if let view = moved(self, by: across + along).inside(range) {
            self = view
            return
        }
        for step in [across, along] {
            let start = self
            self = Self.farthest(from: 0, toward: 1, in: range) { moved(start, by: step * $0) } ?? self
        }
    }

    /// Each drag increment turns the camera about `pivot`, around the current
    /// viewport's up and right axes. The pivot keeps its screen position, also
    /// where the camera has to come closer to it to stay in range.
    mutating func orbit(dx: Double, dy: Double, around pivot: SIMD3<Double>) {
        let travel = hypot(dx, dy)
        guard travel > 0, travel.isFinite, pivot.x.isFinite, pivot.y.isFinite, pivot.z.isFinite else { return }
        let start = self
        defer { keepInRange(about: pivot, orAsFarAs: [start]) }
        let axes = viewAxes
        let axis = axes.up * (dx / travel) + axes.right * (dy / travel)
        let rotation = simd_quatd(angle: -0.008 * travel, axis: axis)
        let rotatedRight = rotation.act(axes.right)
        let rotatedBack = rotation.act(backward)
        target = pivot + rotation.act(target - pivot)

        let horizontal = hypot(rotatedBack.x, rotatedBack.y)
        guard horizontal > 1e-12 else {
            // At a pole the right vector alone determines the heading.
            yaw = atan2(-rotatedRight.x, rotatedRight.y)
            elevation = copysign(.pi / 2, rotatedBack.z)
            roll = 0
            return
        }
        // Either heading represents the same sightline. Use the one closer to
        // screen right so crossing a pole continues into an inverted elevation.
        var levelRight = SIMD3(-rotatedBack.y, rotatedBack.x, 0) / horizontal
        let inverted = simd_dot(rotatedRight, levelRight) < 0
        if inverted { levelRight = -levelRight }
        yaw = atan2(-levelRight.x, levelRight.y)
        elevation = atan2(rotatedBack.z, inverted ? -horizontal : horizontal)
        let levelUp = simd_cross(rotatedBack, levelRight)
        roll = atan2(-simd_dot(rotatedRight, levelUp), simd_dot(rotatedRight, levelRight))
    }

    /// The box the camera and its target stay in: `maximumCoordinate`, and the
    /// fitted view from every side of a design too large or too far out for that.
    private struct Box {
        var low: SIMD3<Double>
        var high: SIMD3<Double>

        func contains(_ point: SIMD3<Double>) -> Bool { all(point .>= low) && all(point .<= high) }

        /// Also as far out as `camera` already is, which a change never brings back.
        func including(_ camera: CameraRig) -> Box {
            let position = camera.position
            return Box(low: simd_min(low, simd_min(camera.target, position)),
                       high: simd_max(high, simd_max(camera.target, position)))
        }

        /// How far `point` can move along `direction` and be inside.
        func slides(of point: SIMD3<Double>, along direction: SIMD3<Double>) -> (low: Double, high: Double) {
            var slides = (low: -Double.infinity, high: Double.infinity)
            for axis in 0..<3 {
                guard direction[axis] != 0 else {
                    if point[axis] < low[axis] || point[axis] > high[axis] { return (.infinity, -.infinity) }
                    continue
                }
                // Rounding the slid point must not take it out again.
                let margin = max(abs(low[axis]), abs(high[axis])) * 1e-12
                let first = (low[axis] + margin - point[axis]) / direction[axis]
                let last = (high[axis] - margin - point[axis]) / direction[axis]
                slides = (max(slides.low, min(first, last)), min(slides.high, max(first, last)))
            }
            return slides
        }
    }

    private var range: Box {
        let limit = SIMD3(repeating: Self.maximumCoordinate), reach = SIMD3(repeating: fittedRadii * radius)
        return Box(low: simd_min(-limit, orbitCenter - reach), high: simd_max(limit, orbitCenter + reach))
    }

    /// This view with the camera and its target in `range`, or nil if that
    /// needs another view. The depth of the target does not show, so a target
    /// that a zoom left behind or ahead of the design can come back to it: a
    /// perspective camera stays where it is, and a parallel one, which shows
    /// the same from anywhere on its sightline, moves along at its distance.
    private func inside(_ range: Box) -> CameraRig? {
        let position = position
        if range.contains(target), range.contains(position) { return self }
        let depth = simd_dot(orbitCenter - target, backward)
        var low = min(depth, 0), high = max(depth, 0)
        var slides = [range.slides(of: target, along: backward)]
        if usesOrthographicProjection {
            slides.append(range.slides(of: position, along: backward))
        } else {
            guard range.contains(position) else { return nil }
            high = min(high, distance - radius * 0.003)
        }
        for slide in slides { low = max(low, slide.low); high = min(high, slide.high) }
        guard low <= high else { return nil }
        let slide = min(max(0, low), high)
        var view = self
        view.target += backward * slide
        if !usesOrthographicProjection { view.distance -= slide }
        return range.contains(view.target) && range.contains(view.position) ? view : nil
    }

    private func scaled(by scale: Double, about anchor: SIMD3<Double>) -> CameraRig {
        var view = self
        view.target = anchor + (target - anchor) * scale
        view.distance = distance * scale
        return view
    }

    /// The last of the views from `start`, which is in `range`, to `end`, which
    /// is not, that is in `range`. Nil if there is none but the one at `start`.
    private static func farthest(from start: Double, toward end: Double, in range: Box,
                                 _ view: (Double) -> CameraRig) -> CameraRig? {
        var inside = start, outside = end, found: CameraRig?
        while true {
            let middle = (inside + outside) / 2
            guard middle != inside, middle != outside else { return found }
            if let view = view(middle).inside(range) { found = view; inside = middle } else { outside = middle }
        }
    }

    /// Brings a view that is out of range closer to `anchor`, or else to the
    /// design's center, which keeps its place on the screen. It may be as far
    /// out as any of `others`.
    mutating func keepInRange(about anchor: SIMD3<Double>? = nil, orAsFarAs others: [CameraRig] = []) {
        let range = others.reduce(range) { $0.including($1) }
        if let view = inside(range) { self = view; return }
        let start = self
        for anchor in [anchor, orbitCenter].compactMap({ $0 }) {
            guard let view = Self.farthest(from: 0, toward: 1, in: range, { start.scaled(by: $0, about: anchor) }) else { continue }
            self = view
            return
        }
    }

    /// The equivalent angle in [-π, π], keeping repeated turns bounded.
    static func wrappedAngle(_ angle: Double) -> Double {
        angle.remainder(dividingBy: 2 * .pi)
    }

    /// Pixel coordinates with a bottom-left origin, used to verify anchored zoom.
    func project(_ point: SIMD3<Double>, width: Double, height: Double) -> SIMD2<Double> {
        projection(width: width, height: height).project(point).screen
    }

    /// Snapshot of this pose's projection. Evaluating the trigonometric basis
    /// once keeps repeated projection of many points cheap. A camera that
    /// magnifies a parallel projection passes its own scale.
    func projection(width: Double, height: Double, orthographicScale: Double? = nil) -> Projection {
        Projection(position: eye, right: right, up: up, backward: backward, tangent: tangent,
                   orthographic: usesOrthographicProjection, orthographicScale: orthographicScale ?? self.orthographicScale,
                   width: width, height: height)
    }

    struct Projection {
        let position: SIMD3<Double>
        let right: SIMD3<Double>
        let up: SIMD3<Double>
        let backward: SIMD3<Double>
        let tangent: Double
        let orthographic: Bool
        let orthographicScale: Double
        let width: Double
        let height: Double

        /// Pixel coordinates with a bottom-left origin, and the point's
        /// distance in front of the eye. Points at or behind the eye have a
        /// nonpositive depth and no meaningful perspective screen position.
        func project(_ point: SIMD3<Double>) -> (screen: SIMD2<Double>, depth: Double) {
            let delta = point - position
            let depth = -simd_dot(delta, backward)
            let extent = orthographic ? orthographicScale : depth * tangent
            let units = 2 * extent / max(height, 1)
            return (SIMD2(width / 2 + simd_dot(delta, right) / units,
                          height / 2 + simd_dot(delta, up) / units), depth)
        }

        /// The sightline through pixel coordinates with a bottom-left origin:
        /// where it leaves the eye, or the image plane in parallel projection,
        /// and its unit direction.
        func ray(through screen: SIMD2<Double>) -> (origin: SIMD3<Double>, direction: SIMD3<Double>) {
            let units = 2 * (orthographic ? orthographicScale : tangent) / max(height, 1)
            let offset = (screen.x - width / 2) * units * right + (screen.y - height / 2) * units * up
            return orthographic ? (position + offset, -backward) : (position, simd_normalize(offset - backward))
        }
    }
}
