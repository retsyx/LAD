import simd
import XCTest
@testable import LAD

/// The viewport's camera and its target stay within the range of a render's
/// camera arguments, so an agent can reproduce every view of the user's.
final class CameraRangeTests: XCTestCase {
    private static let width = 1200.0, height = 800.0
    /// An ordinary design, one of 10 m, and one far from the origin.
    private static let designs: [[Double]] = [[115, -107, -6, 177, -75, 8], [-5_000, -4_000, 0, 5_000, 4_000, 3_000],
                                              [700_000, -900_000, 0, 700_200, -899_900, 80]]

    private func rigs() -> [CameraRig] {
        Self.designs.flatMap { bounds in
            [false, true].map { orthographic in
                var rig = CameraRig()
                rig.usesOrthographicProjection = orthographic
                rig.fit(bounds: bounds, width: Self.width, height: Self.height)
                rig.orbit(dx: 40, dy: 15, around: rig.orbitCenter)
                return rig
            }
        }
    }

    /// How far out the camera or its target is on the axis where it is farthest.
    private func reach(_ rig: CameraRig) -> Double {
        simd_reduce_max(simd_max(simd_abs(rig.position), simd_abs(rig.target)))
    }

    private func screen(_ point: SIMD3<Double>, _ rig: CameraRig) -> SIMD2<Double> {
        rig.project(point, width: Self.width, height: Self.height)
    }

    /// Millimetres across the view at the depth of `point`.
    private func extent(at point: SIMD3<Double>, _ rig: CameraRig) -> Double {
        let depth = rig.usesOrthographicProjection ? rig.distance : simd_dot(rig.position - point, rig.backward)
        return 2 * depth * rig.tangent * Self.width / Self.height
    }

    func testTheRangeIsThatOfARendersCameraArguments() throws {
        let catalog = try JSONSerialization.jsonObject(with: Data(contentsOf:
            ResourcePaths.root.appendingPathComponent("Engine/agent-tools.json")))
        var limits = [Double]()
        func find(_ value: Any) {
            if let list = value as? [Any] { list.forEach(find) }
            guard let object = value as? [String: Any] else { return }
            for (name, value) in object {
                if ["cameraPosition", "cameraTarget"].contains(name), let argument = value as? [String: Any],
                   let items = argument["items"] as? [String: Any] {
                    limits += [items["minimum"], items["maximum"]].compactMap { ($0 as? NSNumber)?.doubleValue }
                }
                find(value)
            }
        }
        find(catalog)
        XCTAssertGreaterThanOrEqual(limits.count, 4)
        XCTAssertEqual(Set(limits), [-CameraRig.maximumCoordinate, CameraRig.maximumCoordinate])
    }

    /// The limit only ends moves: up to it, input moves the camera exactly as far as it asks.
    func testTheRangeChangesNothingWithinIt() {
        for var rig in rigs() {
            for step in 0..<400 {
                let x = 600 + 500 * cos(Double(step)), y = 400 + 300 * sin(Double(step) * 0.7)
                let anchor = rig.planeAnchor(x: x, y: y, width: Self.width, height: Self.height), factor = exp(sin(Double(step) * 0.37) * 0.3)
                let before = rig
                rig.zoom(factor: factor, anchor: anchor)
                let actual = before.distance * factor / before.distance
                XCTAssertEqual(rig.distance, before.distance * factor)
                XCTAssertEqual(rig.target, anchor + (before.target - anchor) * actual)
                let zoomed = rig, units = 2 * zoomed.orthographicScale / Self.height
                rig.pan(dx: 40 * sin(Double(step)), dy: 30 * cos(Double(step)), height: Self.height)
                XCTAssertEqual(rig.target, zoomed.target + (zoomed.right * (-40 * sin(Double(step)) * units)
                                                                + zoomed.up * (30 * cos(Double(step)) * units)))
                XCTAssertEqual(rig.distance, zoomed.distance)
                rig.orbit(dx: 30, dy: 12, around: rig.orbitCenter)
                XCTAssertEqual(rig.distance, zoomed.distance)
                rig.pan(dx: -40 * sin(Double(step)), dy: -30 * cos(Double(step)), height: Self.height)
                let kept = rig
                rig.keepInRange()
                XCTAssertEqual(rig, kept)
            }
        }
    }

    func testZoomingOutStopsInRangeWithoutMovingTheAnchorOrTurning() {
        for fitted in rigs() {
            // In front of the target and off the middle of the view, so the
            // target goes far behind the design.
            for anchor in [fitted.orbitCenter + (fitted.backward + fitted.right * 0.5 - fitted.up * 0.3) * (fitted.radius * 0.6),
                           fitted.planeAnchor(x: 1_100, y: 90, width: Self.width, height: Self.height)] {
                var rig = fitted
                let cursor = screen(anchor, rig)
                var largest = extent(at: anchor, rig)
                for _ in 0..<120 {
                    rig.zoom(factor: 1.25, anchor: anchor)
                    XCTAssertLessThanOrEqual(reach(rig), 1_000_000)
                    XCTAssertLessThan(simd_distance(screen(anchor, rig), cursor), 1e-3)
                    XCTAssertEqual([rig.yaw, rig.elevation, rig.roll], [fitted.yaw, fitted.elevation, fitted.roll])
                    let shown = extent(at: anchor, rig)
                    XCTAssertGreaterThanOrEqual(shown, largest * (1 - 1e-9), "Zooming out must never zoom in.")
                    largest = shown
                }
                XCTAssertGreaterThan(reach(rig), 999_999.9, "The view must stop at the end of the range, not before it.")
                // The stop is one: further input leaves the view where it is.
                let stopped = rig
                for _ in 0..<50 { rig.zoom(factor: 1.25, anchor: anchor) }
                XCTAssertLessThan(simd_distance(rig.target, stopped.target), 1e-3)
                XCTAssertEqual(rig.distance, stopped.distance, accuracy: 1e-3)
                // And the way back starts at once.
                rig.zoom(factor: 0.8, anchor: anchor)
                XCTAssertEqual(extent(at: anchor, rig), extent(at: anchor, stopped) * 0.8, accuracy: extent(at: anchor, stopped) * 1e-8)
                XCTAssertLessThan(simd_distance(screen(anchor, rig), cursor), 1e-3)
            }
        }
    }

    /// A target behind the design is not a zoomed-out view: the zoom goes on
    /// until the camera itself, from which the design is seen, ends its range.
    func testATargetBehindTheDesignDoesNotEndTheZoomEarly() {
        for orthographic in [false, true] {
            var rig = CameraRig()
            rig.usesOrthographicProjection = orthographic
            rig.fit(bounds: Self.designs[1], width: Self.width, height: Self.height)
            rig.yaw = -.pi / 2; rig.elevation = 0
            let anchor = rig.orbitCenter + rig.backward * 4_000
            for _ in 0..<120 { rig.zoom(factor: 1.25, anchor: anchor) }
            XCTAssertEqual(rig.position.y, -1_000_000, accuracy: 0.1)
            XCTAssertGreaterThan(rig.distance, 990_000)
        }
    }

    func testPanningStopsInRangeAndSlidesAlongIt() {
        for var rig in rigs() {
            for _ in 0..<12 { rig.zoom(factor: 2, anchor: rig.orbitCenter) }
            let start = rig
            for _ in 0..<400 {
                rig.pan(dx: 300, dy: 0, height: Self.height)
                XCTAssertLessThanOrEqual(reach(rig), 1_000_000)
                XCTAssertEqual(rig.distance, start.distance, "Panning must not zoom.")
                XCTAssertEqual([rig.yaw, rig.elevation, rig.roll], [start.yaw, start.elevation, start.roll])
            }
            // Across is used up. A drag that also goes back up the screen still does.
            let edge = rig
            rig.pan(dx: 300, dy: -0.01 * Self.height, height: Self.height)
            XCTAssertLessThan(abs(simd_dot(rig.target - edge.target, rig.right)), 1)
            // The way back starts at once and is as long as the drag.
            let back = rig
            rig.pan(dx: -30, dy: 0, height: Self.height)
            let moved = screen(rig.orbitCenter, rig) - screen(rig.orbitCenter, back)
            XCTAssertEqual(moved.x, -30, accuracy: 0.5)
            XCTAssertEqual(moved.y, 0, accuracy: 0.5)
        }
    }

    func testOrbitingAtTheLimitKeepsThePivotAndTurnsAsFarAsAnywhere() {
        for fitted in rigs() {
            var rig = fitted
            let pivot = fitted.orbitCenter + (fitted.right - fitted.up) * (fitted.radius * 0.5)
            for _ in 0..<120 { rig.zoom(factor: 1.25, anchor: fitted.orbitCenter) }
            var near = fitted
            let start = screen(pivot, rig)
            for step in 0..<200 {
                let dx = 35 * cos(Double(step) * 0.05), dy = 20 * sin(Double(step) * 0.11)
                rig.orbit(dx: dx, dy: dy, around: pivot)
                near.orbit(dx: dx, dy: dy, around: pivot)
                XCTAssertLessThanOrEqual(reach(rig), 1_000_000)
                XCTAssertLessThan(simd_distance(screen(pivot, rig), start), 1e-3)
                XCTAssertEqual([rig.yaw, rig.elevation, rig.roll], [near.yaw, near.elevation, near.roll])
            }
        }
    }

    func testMovesBetweenViewsAtTheLimitStayInRange() {
        for fitted in rigs() {
            var from = fitted
            from.pan(dx: 500, dy: -300, height: Self.height)
            for _ in 0..<120 { from.zoom(factor: 1.25, anchor: fitted.orbitCenter + fitted.backward * fitted.radius) }
            for _ in 0..<40 { from.pan(dx: 200, dy: 90, height: Self.height) }
            for to in [fitted, { var rig = from; rig.orbit(dx: 200, dy: 100, around: rig.orbitCenter); return rig }()] {
                let transition = CameraTransition(from: from, to: to)
                XCTAssertEqual(transition.rig(at: 0), from)
                XCTAssertEqual(transition.rig(at: 1), to)
                for step in 0...100 { XCTAssertLessThanOrEqual(reach(transition.rig(at: Double(step) / 100)), 1_000_000) }
            }
        }
    }

    /// A design can reach the end of the range itself. Its fitted view, from
    /// every side, may be farther out, and an agent can still reproduce it.
    func testADesignAsLargeAsTheRangeIsFittedAndReproduced() throws {
        let bounds = [-1_000_000.0, -1_000_000, -1_000_000, 1_000_000, 1_000_000, 1_000_000]
        for orthographic in [false, true] {
            var rig = CameraRig()
            rig.usesOrthographicProjection = orthographic
            rig.fit(bounds: bounds, width: 500, height: 900)
            // Half the diagonal over the sine of the angle of view that fits its width.
            let radius = 1_000_000 * 3.0.squareRoot()
            let distance = radius / sin(atan(tan(19 * .pi / 180) * 500 / 900)) * 1.12
            XCTAssertEqual(rig.distance, distance, accuracy: 1)
            let fitted = rig
            rig.keepInRange()
            XCTAssertEqual(rig, fitted)
            for _ in 0..<30 {
                rig.orbit(dx: 90, dy: 35, around: rig.orbitCenter)
                XCTAssertEqual(rig.distance, distance, accuracy: 1, "Orbiting the fitted design must not zoom.")
            }
            rig.zoom(factor: 0.5, anchor: rig.orbitCenter)
            XCTAssertEqual(rig.distance, distance / 2, accuracy: 1)
            rig.zoom(factor: 2, anchor: rig.orbitCenter)

            let camera = CADAgentCamera.reproducing(rig)
            let pose = try camera.resolved(view: "isometric", bounds: bounds, width: 500, height: 900, orthographic: orthographic)
            XCTAssertLessThan(simd_distance(pose.position, rig.position), 1)
            XCTAssertThrowsError(try CADAgentCamera(position: camera.position, target: camera.target).validate(),
                                 "An agent's own arguments keep their range.")
            let view = ProjectRequestView(revisionID: UUID(), viewport: ProjectRequestViewport(width: 500, height: 900, scale: 2,
                display: .shaded, grid: false, orthographic: orthographic, target: [900_000, 0, 1_100_000],
                yaw: rig.yaw, elevation: rig.elevation, roll: rig.roll, distance: rig.distance))
            XCTAssertNoThrow(try view.validate())
        }
    }

    /// An agent can zoom a demonstration's camera out as far as a render's.
    func testADemonstrationsCameraIsOneTheViewportCanShow() throws {
        for (view, zoom) in [("isometric", 0.000001), ("top", 0.00001), ("front", 0.5)] {
            let request = ProjectDemonstrationCameraRequest(view: view, camera: CADAgentCamera(zoom: zoom))
            let camera = try request.resolved(bounds: Self.designs[0])
            XCTAssertTrue(camera.isValid)
            XCTAssertLessThanOrEqual(reach(camera.rig()), 1_000_000)
            let exact = try request.camera.resolved(view: view, bounds: Self.designs[0], width: 1_024, height: 768, orthographic: false).rig
            XCTAssertEqual(camera.target, [146, -91, 1])
            XCTAssertEqual([camera.yaw, camera.elevation, camera.roll], [exact.yaw, exact.elevation, exact.roll])
            if zoom == 0.5 { XCTAssertEqual(camera.distance, exact.distance) } else { XCTAssertGreaterThan(reach(camera.rig()), 999_999) }
        }
    }
}
