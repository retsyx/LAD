import Foundation
import simd

enum CADSectionHandle: CaseIterable, Hashable {
    case offset, vertical, horizontal
}

/// A viewport-only cut in world CAD coordinates. The normal points into the
/// removed half-space. Angles are relative to the initial section basis.
struct CADSectionPlane: Equatable, Sendable {
    static let renderRoundoff = 8 * Float.ulpOfOne

    let center: SIMD3<Double>
    let origin: SIMD3<Double>
    let normal: SIMD3<Double>
    let horizontal: SIMD3<Double>
    let vertical: SIMD3<Double>

    private let initialNormal: SIMD3<Double>
    private let initialHorizontal: SIMD3<Double>
    private let offset: Double
    private let tilt: Double
    private let swing: Double

    var equation: SIMD4<Float> {
        SIMD4(SIMD3<Float>(normal), Float(-simd_dot(origin, normal)))
    }

    init?(bounds: [Double], toward cameraBackward: SIMD3<Double>, cameraRight: SIMD3<Double>? = nil) {
        guard bounds.count == 6, bounds.allSatisfy({ Float($0).isFinite }),
              bounds[0] <= bounds[3], bounds[1] <= bounds[4], bounds[2] <= bounds[5],
              cameraBackward.x.isFinite else { return nil }
        let low = SIMD3(bounds[0], bounds[1], bounds[2])
        let high = SIMD3(bounds[3], bounds[4], bounds[5])
        let center = (low + high) / 2
        let side = cameraBackward.x < 0 ? -1.0 : 1.0
        var origin = center
        if let right = cameraRight {
            // Place the hub at the edge of the initial cut just once. Orbiting
            // never chooses another edge, and rotation keeps this pivot fixed.
            let axis = abs(right.y) >= abs(right.z) ? 1 : 2
            if abs(right[axis]) > 1e-6 {
                let left = side * right.x < 0
                let towardHigh = left == (right[axis] < 0)
                origin[axis] = towardHigh ? high[axis] : low[axis]
            }
        }
        self.init(center: center, origin: origin, initialNormal: SIMD3(side, 0, 0),
                  initialHorizontal: SIMD3(0, side, 0), offset: 0, tilt: 0, swing: 0)
    }

    /// Align to an exact planar face, retaining material behind its outward normal.
    init?(point: SIMD3<Double>, normal: SIMD3<Double>, cameraRight: SIMD3<Double>) {
        let normalLength = simd_length(normal)
        guard (0..<3).allSatisfy({ Float(point[$0]).isFinite && cameraRight[$0].isFinite }),
              normalLength.isFinite, normalLength > 1e-12 else { return nil }
        let unitNormal = normal / normalLength
        let rightInPlane = cameraRight - unitNormal * simd_dot(cameraRight, unitNormal)
        let rightLength = simd_length(rightInPlane)
        let horizontal: SIMD3<Double>
        if rightLength.isFinite, rightLength > 1e-6 {
            horizontal = rightInPlane / rightLength
        } else {
            // An edge-on face can have no component of camera right in its plane.
            let up = abs(unitNormal.z) < 0.9 ? SIMD3(0.0, 0, 1) : SIMD3(0.0, 1, 0)
            horizontal = simd_normalize(simd_cross(up, unitNormal))
        }
        self.init(center: point, origin: point, initialNormal: unitNormal,
                  initialHorizontal: horizontal, offset: 0, tilt: 0, swing: 0)
        guard equation.w.isFinite else { return nil }
    }

    /// Restores a recorded plane with its basis, which places its hatch pattern.
    init?(center: SIMD3<Double>, origin: SIMD3<Double>, normal: SIMD3<Double>, horizontal: SIMD3<Double>) {
        let normalLength = simd_length(normal)
        guard (0..<3).allSatisfy({ Float(center[$0]).isFinite && Float(origin[$0]).isFinite }),
              normalLength.isFinite, normalLength > 1e-12 else { return nil }
        let unitNormal = normal / normalLength
        let inPlane = horizontal - unitNormal * simd_dot(horizontal, unitNormal)
        let inPlaneLength = simd_length(inPlane)
        guard inPlaneLength.isFinite, inPlaneLength > 1e-9 else { return nil }
        self.init(center: center, origin: origin, initialNormal: unitNormal, initialHorizontal: inPlane / inPlaneLength,
                  tilt: 0, swing: 0)
        guard equation.w.isFinite else { return nil }
    }

    private init(center: SIMD3<Double>, origin: SIMD3<Double>, initialNormal: SIMD3<Double>, initialHorizontal: SIMD3<Double>,
                 offset: Double? = nil, tilt: Double, swing: Double) {
        self.center = center
        self.origin = origin
        self.initialNormal = initialNormal
        self.initialHorizontal = initialHorizontal
        self.tilt = tilt
        self.swing = swing

        let pitch = tilt.remainder(dividingBy: 360) * .pi / 180
        let yaw = swing.remainder(dividingBy: 360) * .pi / 180
        let yawNormal = cos(yaw) * initialNormal + sin(yaw) * initialHorizontal
        let initialVertical = simd_cross(initialNormal, initialHorizontal)
        normal = cos(pitch) * yawNormal + sin(pitch) * initialVertical
        horizontal = cos(yaw) * initialHorizontal - sin(yaw) * initialNormal
        vertical = simd_cross(normal, horizontal)
        self.offset = offset ?? simd_dot(origin - center, normal)
    }

    func value(for handle: CADSectionHandle) -> Double {
        switch handle {
        case .offset: return offset
        case .vertical: return tilt
        case .horizontal: return swing
        }
    }

    func setting(_ value: Double, for handle: CADSectionHandle) -> CADSectionPlane? {
        guard value.isFinite else { return nil }
        if value == self.value(for: handle) { return self }
        let nextOrigin = handle == .offset ? origin + normal * (value - offset) : origin
        let plane = CADSectionPlane(center: center, origin: nextOrigin, initialNormal: initialNormal,
                                    initialHorizontal: initialHorizontal,
                                    offset: handle == .offset ? value : nil,
                                    tilt: handle == .vertical ? value : tilt,
                                    swing: handle == .horizontal ? value : swing)
        return plane.equation.w.isFinite ? plane : nil
    }

    /// Slides the hub to the point of this plane nearest `point`, keeping the
    /// cut. Later rotations pivot about the new hub and offsets move it.
    func movingHub(to point: SIMD3<Double>) -> CADSectionPlane? {
        let hub = point - normal * signedDistance(to: point)
        guard (0..<3).allSatisfy({ Float(hub[$0]).isFinite }) else { return nil }
        if hub == origin { return self }
        let plane = CADSectionPlane(center: center, origin: hub, initialNormal: initialNormal,
                                    initialHorizontal: initialHorizontal, offset: offset, tilt: tilt, swing: swing)
        return plane.equation.w.isFinite ? plane : nil
    }

    /// How far from the middle of a design a hub is in reach, over the design's
    /// radius. `CameraRig.fit` shows a little more, from every side.
    private static let reach = 1.05

    /// Brings the hub to the nearest point of this plane in reach of the
    /// design with `bounds`. The cut stays the same, except that a plane which
    /// passes the design by comes back to where it just clears it.
    func inReach(of bounds: [Double]) -> CADSectionPlane {
        guard bounds.count == 6 else { return self }
        let low = SIMD3(bounds[0], bounds[1], bounds[2]), high = SIMD3(bounds[3], bounds[4], bounds[5])
        let middle = (low + high) / 2, reach = Self.reach * simd_length(high - low) / 2
        let tolerance = 1e-9 * reach
        guard reach.isFinite, reach > 0, simd_distance(origin, middle) > reach + tolerance else { return self }
        var plane = self
        let distance = signedDistance(to: middle)
        if abs(distance) > reach + tolerance {
            guard let nearer = setting(offset + distance - copysign(reach, distance), for: .offset) else { return self }
            plane = nearer
        }
        let depth = plane.signedDistance(to: middle), foot = middle - depth * normal, aside = plane.origin - foot
        let radius = max(reach * reach - depth * depth, 0).squareRoot(), length = simd_length(aside)
        guard length > radius + tolerance else { return plane }
        return plane.movingHub(to: foot + radius / length * aside) ?? plane
    }

    /// Whether both planes make the same cut, wherever their hubs lie.
    func sharesCut(with other: CADSectionPlane) -> Bool {
        center == other.center && initialNormal == other.initialNormal && initialHorizontal == other.initialHorizontal
            && offset == other.offset && tilt == other.tilt && swing == other.swing
    }

    func signedDistance(to point: SIMD3<Double>) -> Double {
        simd_dot(point - origin, normal)
    }

    /// The signed distance of `point` from `plane`, which is zero where the
    /// rendered cut keeps the point despite roundoff: a feature in the plane
    /// lies on the cut, as when the cut starts from its face.
    static func renderedDistance(of point: SIMD4<Double>, from plane: SIMD4<Double>) -> Double {
        let distance = simd_dot(plane, point)
        let roundoff = Double(renderRoundoff) * max(1, simd_dot(abs(point), abs(plane)))
        return abs(distance) <= roundoff ? 0 : distance
    }

    private func renderedDistance(to point: SIMD3<Double>) -> Double {
        Self.renderedDistance(of: SIMD4(point, 1), from: SIMD4(normal, -simd_dot(origin, normal)))
    }

    func contains(_ point: SIMD3<Double>) -> Bool {
        renderedDistance(to: point) <= 0
    }

    /// Clip a native feature segment in world space before projecting it.
    func clippedSegment(from start: SIMD3<Double>, to end: SIMD3<Double>)
        -> (from: SIMD3<Double>, to: SIMD3<Double>)? {
        let fromDistance = renderedDistance(to: start)
        let toDistance = renderedDistance(to: end)
        if fromDistance <= 0 && toDistance <= 0 { return (start, end) }
        if fromDistance > 0 && toDistance > 0 { return nil }
        let crossing = start + (end - start) * (fromDistance / (fromDistance - toDistance))
        return fromDistance <= 0 ? (start, crossing) : (crossing, end)
    }
}
