import Foundation
import simd

/// Orbit camera in the Z-up CAD coordinate system. All arithmetic stays in Double precision.
struct CameraRig: Equatable {
    var target = SIMD3<Double>(0, 0, 0)
    /// Design bounds center, independent of cursor zoom and view panning.
    /// Orbits that start off the design turn about it.
    var orbitCenter = SIMD3<Double>(0, 0, 0)
    var distance: Double = 180
    var radius: Double = 50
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
    /// This preserves the anchor's projection in either camera mode.
    mutating func zoom(factor: Double, anchor: SIMD3<Double>) {
        guard factor.isFinite, factor > 0, anchor.x.isFinite, anchor.y.isFinite, anchor.z.isFinite else { return }
        let next = min(max(distance * factor, radius * 0.003), radius * 100_000)
        let actual = next / distance
        target = anchor + (target - anchor) * actual
        distance = next
    }

    mutating func pan(dx: Double, dy: Double, height: Double) {
        let units = 2 * orthographicScale / max(height, 1)
        target += right * (-dx * units) + up * (dy * units)
    }

    /// Each drag increment turns the camera about `pivot`, around the current
    /// viewport's up and right axes. The pivot keeps its screen position.
    mutating func orbit(dx: Double, dy: Double, around pivot: SIMD3<Double>) {
        let travel = hypot(dx, dy)
        guard travel > 0, travel.isFinite, pivot.x.isFinite, pivot.y.isFinite, pivot.z.isFinite else { return }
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
