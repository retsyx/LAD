import XCTest
import simd
@testable import LAD

final class CameraRigTests: XCTestCase {
    func testOrthographicProjectionHasNoDepthForeshortening() {
        var rig = CameraRig()
        rig.usesOrthographicProjection = true
        let near = rig.target + rig.backward * 25
        let far = rig.target - rig.backward * 25
        let nearLength = rig.project(near + rig.right * 20, width: 900, height: 700)
            - rig.project(near, width: 900, height: 700)
        let farLength = rig.project(far + rig.right * 20, width: 900, height: 700)
            - rig.project(far, width: 900, height: 700)
        XCTAssertEqual(nearLength.x, farLength.x, accuracy: 1e-9)
        XCTAssertEqual(nearLength.y, farLength.y, accuracy: 1e-9)

        rig.usesOrthographicProjection = false
        let nearPerspective = rig.project(near + rig.right * 20, width: 900, height: 700)
            - rig.project(near, width: 900, height: 700)
        let farPerspective = rig.project(far + rig.right * 20, width: 900, height: 700)
            - rig.project(far, width: 900, height: 700)
        XCTAssertGreaterThan(simd_length(nearPerspective), simd_length(farPerspective))
    }

    func testChangingProjectionPreservesScaleOnTargetPlane() {
        var rig = CameraRig()
        let point = rig.target + rig.right * 23 + rig.up * 17
        let before = rig.project(point, width: 900, height: 700)
        rig.usesOrthographicProjection = true
        let after = rig.project(point, width: 900, height: 700)
        XCTAssertEqual(before.x, after.x, accuracy: 1e-9)
        XCTAssertEqual(before.y, after.y, accuracy: 1e-9)
    }

    func testOrthographicZoomPreservesSurfaceAnchorIncludingClamps() {
        var rig = CameraRig()
        rig.usesOrthographicProjection = true
        rig.fit(bounds: [115, -107, -6, 177, -75, 8], width: 1200, height: 800)
        let anchor = SIMD3<Double>(165, -80, 7)
        let before = rig.project(anchor, width: 1200, height: 800)
        for factor in [0.37, 3, 1e10, 1e-15] {
            rig.zoom(factor: factor, anchor: anchor)
            let after = rig.project(anchor, width: 1200, height: 800)
            XCTAssertEqual(before.x, after.x, accuracy: 1e-5)
            XCTAssertEqual(before.y, after.y, accuracy: 1e-5)
        }
        XCTAssertEqual(rig.distance, rig.radius * 0.003)
    }

    func testOrthographicEmptySpaceZoomAndPanKeepCursorAnchor() {
        var rig = CameraRig()
        rig.usesOrthographicProjection = true
        let anchor = rig.planeAnchor(x: 125, y: 510, width: 900, height: 700)
        rig.zoom(factor: 0.4, anchor: anchor)
        let zoomed = rig.project(anchor, width: 900, height: 700)
        XCTAssertEqual(zoomed.x, 125, accuracy: 1e-9)
        XCTAssertEqual(zoomed.y, 510, accuracy: 1e-9)
        rig.pan(dx: 32, dy: -18, height: 700)
        let panned = rig.project(anchor, width: 900, height: 700)
        XCTAssertEqual(panned.x, zoomed.x + 32, accuracy: 1e-9)
        XCTAssertEqual(panned.y, zoomed.y + 18, accuracy: 1e-9)
    }

    func testOrthographicOrbitPreservesOffsetModelPivotAfterZoomAndPan() {
        var rig = CameraRig()
        rig.usesOrthographicProjection = true
        rig.fit(bounds: [115, -107, -6, 177, -75, 8], width: 1200, height: 800)
        let center = rig.orbitCenter
        rig.pan(dx: 45, dy: -23, height: 800)
        rig.zoom(factor: 0.6, anchor: SIMD3(165, -80, 7))
        let before = rig.project(center, width: 1200, height: 800)
        rig.orbit(dx: 80, dy: 25, around: rig.orbitCenter)
        let after = rig.project(center, width: 1200, height: 800)
        XCTAssertEqual(before.x, after.x, accuracy: 1e-9)
        XCTAssertEqual(before.y, after.y, accuracy: 1e-9)
        XCTAssertEqual(rig.orbitCenter, center)
    }

    func testZoomPreservesCursorProjectionOnSurface() {
        var rig = CameraRig()
        rig.fit(bounds: [-50, -20, 0, 50, 20, 35], width: 1200, height: 800)
        let anchor = SIMD3<Double>(23, -8, 12)
        let before = rig.project(anchor, width: 1200, height: 800)
        rig.zoom(factor: 0.37, anchor: anchor)
        let after = rig.project(anchor, width: 1200, height: 800)
        XCTAssertEqual(before.x, after.x, accuracy: 1e-9)
        XCTAssertEqual(before.y, after.y, accuracy: 1e-9)
    }

    func testEmptySpaceAnchorAndInverseZoom() {
        var rig = CameraRig()
        let target = rig.target
        let distance = rig.distance
        let anchor = rig.planeAnchor(x: 100, y: 550, width: 900, height: 700)
        let projection = rig.project(anchor, width: 900, height: 700)
        XCTAssertEqual(projection.x, 100, accuracy: 1e-9)
        XCTAssertEqual(projection.y, 550, accuracy: 1e-9)
        rig.zoom(factor: 0.5, anchor: anchor)
        rig.zoom(factor: 2, anchor: anchor)
        XCTAssertEqual(simd_length(rig.target - target), 0, accuracy: 1e-9)
        XCTAssertEqual(rig.distance, distance, accuracy: 1e-9)
    }

    func testEmptySpaceAnchorStaysAtDesignDepthAfterSurfaceZoom() {
        for orthographic in [false, true] {
            var rig = CameraRig()
            rig.usesOrthographicProjection = orthographic
            rig.fit(bounds: [115, -107, -6, 177, -75, 8], width: 1200, height: 800)
            rig.pan(dx: 35, dy: -20, height: 800)
            rig.orbit(dx: 40, dy: 15, around: rig.orbitCenter)
            let surface = rig.orbitCenter + rig.backward * (rig.radius * 0.6)
            rig.zoom(factor: 1e10, anchor: surface)
            XCTAssertGreaterThan(abs(simd_dot(rig.target - rig.orbitCenter, rig.backward)), rig.radius * 1000,
                                 "The surface zoom must exercise a target displaced from design depth.")
            let anchor = rig.planeAnchor(x: 530, y: 470, width: 1200, height: 800)
            XCTAssertEqual(simd_dot(anchor - rig.orbitCenter, rig.backward), 0, accuracy: 1e-7)
            let projected = rig.project(anchor, width: 1200, height: 800)
            XCTAssertEqual(projected.x, 530, accuracy: 1e-7)
            XCTAssertEqual(projected.y, 470, accuracy: 1e-7)
        }
    }

    func testZoomRecoversFromMaximumDistanceAfterSurfaceHitsBecomeEmptySpace() {
        for orthographic in [false, true] {
            var rig = CameraRig()
            rig.usesOrthographicProjection = orthographic
            rig.fit(bounds: [115, -107, -6, 177, -75, 8], width: 1200, height: 800)
            rig.pan(dx: 35, dy: -20, height: 800)
            rig.orbit(dx: 40, dy: 15, around: rig.orbitCenter)
            let initialDistance = rig.distance
            let surface = rig.orbitCenter + rig.backward * (rig.radius * 0.6)
            let cursor = rig.project(surface, width: 1200, height: 800)
            rig.zoom(factor: 1e10, anchor: surface)
            XCTAssertGreaterThan(rig.distance, 1_000_000)

            // At this scale the surface is subpixel, so subsequent input has
            // to fall back to an empty-space anchor instead of a surface hit.
            for _ in 0..<40 where rig.distance > initialDistance {
                let anchor = rig.planeAnchor(x: cursor.x, y: cursor.y, width: 1200, height: 800)
                rig.zoom(factor: 0.65, anchor: anchor)
                XCTAssertGreaterThan(simd_dot(rig.position - rig.orbitCenter, rig.backward), 0,
                                     "Zooming back must keep the design in front of the camera.")
            }
            XCTAssertLessThanOrEqual(rig.distance, initialDistance)
            let center = rig.project(rig.orbitCenter, width: 1200, height: 800)
            XCTAssertGreaterThan(center.x, 0)
            XCTAssertLessThan(center.x, 1200)
            XCTAssertGreaterThan(center.y, 0)
            XCTAssertLessThan(center.y, 800)
        }
    }

    func testEmptySpaceZoomCanBackOutAfterMovingPastDesignCenter() {
        for orthographic in [false, true] {
            var rig = CameraRig()
            rig.usesOrthographicProjection = orthographic
            rig.fit(bounds: [115, -107, -6, 177, -75, 8], width: 1200, height: 800)
            let surface = rig.orbitCenter - rig.backward * (rig.radius * 0.6)
            rig.zoom(factor: 0.01, anchor: surface)
            XCTAssertLessThan(simd_dot(rig.position - rig.orbitCenter, rig.backward), 0,
                              "The close-up must put the camera beyond the design center.")
            for _ in 0..<10 {
                let anchor = rig.planeAnchor(x: 600, y: 400, width: 1200, height: 800)
                XCTAssertGreaterThan(simd_dot(rig.position - anchor, rig.backward), 0,
                                     "An empty-space anchor must stay in front of the camera.")
                let before = rig.position
                rig.zoom(factor: 2, anchor: anchor)
                XCTAssertGreaterThan(simd_dot(rig.position - before, rig.backward), 0,
                                     "Zooming out must back away even when viewing inside the design.")
            }
            XCTAssertGreaterThan(simd_dot(rig.position - rig.orbitCenter, rig.backward), 0)
        }
    }

    func testOrthographicZoomKeepsTheEyeAheadOfTheDesign() {
        var rig = CameraRig()
        rig.usesOrthographicProjection = true
        let bounds = [115.0, -107, -6, 177, -75, 8]
        rig.fit(bounds: bounds, width: 1200, height: 800)
        XCTAssertEqual(rig.eye, rig.position, "A fitted view is drawn from its own position.")
        let corners = (0..<8).map { corner in
            SIMD3(bounds[corner & 1 == 0 ? 0 : 3], bounds[corner & 2 == 0 ? 1 : 4], bounds[corner & 4 == 0 ? 2 : 5])
        }
        let anchor = SIMD3<Double>(165, -80, 7)
        let cursor = rig.project(anchor, width: 1200, height: 800)
        var depths = [Double]()
        for _ in 0..<60 {
            rig.zoom(factor: 0.8, anchor: anchor)
            for corner in corners {
                XCTAssertGreaterThan(simd_dot(rig.eye - corner, rig.backward), rig.radius * 0.5)
            }
            let projected = rig.project(anchor, width: 1200, height: 800)
            XCTAssertEqual(projected.x, cursor.x, accuracy: 1e-6)
            XCTAssertEqual(projected.y, cursor.y, accuracy: 1e-6)
            depths.append(simd_dot(rig.eye, rig.backward))
        }
        XCTAssertEqual(rig.distance, rig.radius * 0.003, accuracy: 1e-12)
        XCTAssertLessThan(simd_dot(rig.position - anchor, rig.backward), rig.radius * 0.01,
                          "The close-up must bring the perspective eye inside the design.")
        XCTAssertEqual(depths[59], depths[20], accuracy: 1e-9, "Close up, zooming in must only magnify a parallel view.")

        rig.usesOrthographicProjection = false
        XCTAssertEqual(rig.eye, rig.position)
    }

    func testOrthographicEmptySpaceZoomKeepsTheDepthReachedOnTheDesign() {
        var rig = CameraRig()
        rig.usesOrthographicProjection = true
        rig.fit(bounds: [-3, -4, -1, 3, 4, 2], width: 480, height: 360)
        // The top of a block well in front of the design center.
        let surface = SIMD3<Double>(0, -3.05, 2)
        for _ in 0..<20 { rig.zoom(factor: 0.79, anchor: surface) }
        let targetDepth = simd_dot(rig.target - surface, rig.backward)
        // The pointer just past the block's back edge, where nothing is hit.
        let beyond = rig.project(SIMD3(0, -2.995, 2), width: 480, height: 360)
        let anchor = rig.planeAnchor(x: beyond.x, y: beyond.y, width: 480, height: 360)
        rig.zoom(factor: 0.79, anchor: anchor)
        XCTAssertEqual(simd_dot(rig.target - surface, rig.backward), targetDepth, accuracy: 1e-9)
        XCTAssertGreaterThan(simd_dot(rig.position - surface, rig.backward), 0,
                             "Perspective must still see the surface from in front.")
    }

    func testFitAccountsForNarrowViewport() {
        var wide = CameraRig()
        wide.fit(bounds: [-50, -20, 0, 50, 20, 35], width: 1200, height: 800)
        var narrow = CameraRig()
        narrow.fit(bounds: [-50, -20, 0, 50, 20, 35], width: 400, height: 800)
        XCTAssertGreaterThan(narrow.distance, wide.distance)
    }

    func testZoomClampsWithoutMovingAnchor() {
        var rig = CameraRig()
        rig.fit(bounds: [-3, -4, -1, 3, 4, 2], width: 900, height: 700)
        let anchor = SIMD3<Double>(-1.3, 1, 0.8)
        let before = rig.project(anchor, width: 900, height: 700)
        rig.zoom(factor: 1e10, anchor: anchor)
        let after = rig.project(anchor, width: 900, height: 700)
        XCTAssertEqual(rig.distance, rig.radius * 100_000)
        XCTAssertEqual(before.x, after.x, accuracy: 1e-6)
        XCTAssertEqual(before.y, after.y, accuracy: 1e-6)
    }

    func testOrbitRotatesCameraAboutModelCenterAfterZoomAndPan() {
        var rig = CameraRig()
        let center = SIMD3<Double>(100, 35, 20)
        rig.fit(bounds: [50, 10, 0, 150, 60, 40], width: 1200, height: 800)
        rig.pan(dx: 64, dy: -18, height: 800)
        rig.zoom(factor: 0.65, anchor: SIMD3<Double>(105, 25, 30))
        let cameraRadius = simd_length(rig.position - center)
        let targetRadius = simd_length(rig.target - center)
        let before = rig.project(center, width: 1200, height: 800)
        rig.orbit(dx: 42, dy: 17, around: rig.orbitCenter)
        let after = rig.project(center, width: 1200, height: 800)
        XCTAssertEqual(simd_length(rig.position - center), cameraRadius, accuracy: 1e-9)
        XCTAssertEqual(simd_length(rig.target - center), targetRadius, accuracy: 1e-9)
        XCTAssertEqual(before.x, after.x, accuracy: 1e-9)
        XCTAssertEqual(before.y, after.y, accuracy: 1e-9)
        XCTAssertEqual(rig.orbitCenter, center)
    }

    func testOrbitAboutSurfacePivotKeepsItsScreenPositionAndDistance() {
        for orthographic in [false, true] {
            var rig = CameraRig()
            rig.usesOrthographicProjection = orthographic
            rig.fit(bounds: [50, 10, 0, 150, 60, 40], width: 1200, height: 800)
            rig.pan(dx: 64, dy: -18, height: 800)
            rig.zoom(factor: 0.65, anchor: SIMD3<Double>(105, 25, 30))
            let center = rig.orbitCenter
            let pivot = SIMD3<Double>(62, 48, 40)
            let eyeRadius = simd_length(rig.position - pivot)
            let before = rig.project(pivot, width: 1200, height: 800)
            let centerBefore = rig.project(center, width: 1200, height: 800)
            rig.orbit(dx: 42, dy: 17, around: pivot)
            let after = rig.project(pivot, width: 1200, height: 800)
            XCTAssertEqual(before.x, after.x, accuracy: 1e-9)
            XCTAssertEqual(before.y, after.y, accuracy: 1e-9)
            XCTAssertEqual(simd_length(rig.position - pivot), eyeRadius, accuracy: 1e-9)
            XCTAssertGreaterThan(simd_distance(rig.project(center, width: 1200, height: 800), centerBefore), 10)
            XCTAssertEqual(rig.orbitCenter, center)
        }
    }

    func testFitUsesGeometricBoundsMidpointForPivotAndFraming() {
        var rig = CameraRig()
        rig.fit(bounds: [115, -107, -6, 177, -75, 8], width: 1200, height: 800)
        XCTAssertEqual(rig.orbitCenter, SIMD3(146, -91, 1))
        XCTAssertEqual(rig.target, SIMD3(146, -91, 1))
        rig.orbit(dx: 100, dy: -35, around: rig.orbitCenter)
        XCTAssertEqual(rig.target, rig.orbitCenter)
    }

    func testBoundsTooLargeToFrameLeaveTheCameraAsItWas() {
        var rig = CameraRig()
        rig.fit(bounds: [115, -107, -6, 177, -75, 8], width: 1200, height: 800)
        let fitted = rig
        for huge in [1e155, 1e200, .greatestFiniteMagnitude, .infinity, .nan] {
            for bounds in [[0, 0, 0, huge, 1, 1], [0, 0, -huge, 1, 1, 1], [-huge, -huge, -huge, huge, huge, huge],
                           [huge, huge, huge, huge, huge, huge]] {
                rig.fit(bounds: bounds, width: 1200, height: 800)
                rig.adoptBounds(bounds)
                XCTAssertTrue(rig.radius.isFinite && rig.distance.isFinite)
                XCTAssertTrue((0..<3).allSatisfy { rig.target[$0].isFinite && rig.orbitCenter[$0].isFinite })
            }
        }
        rig = fitted
        rig.adoptBounds([0, 0, 0, 1e200, 1, 1])
        XCTAssertEqual(rig, fitted)
    }

    func testOffsetPCBRemainsAtSameScreenPositionDuringOrbit() {
        var rig = CameraRig()
        rig.fit(bounds: [115, -107, -6, 177, -75, 8], width: 1200, height: 800)
        XCTAssertEqual(rig.orbitCenter, SIMD3(146, -91, 1))
        let centerScreen = rig.project(rig.orbitCenter, width: 1200, height: 800)
        rig.orbit(dx: 80, dy: 25, around: rig.orbitCenter)
        XCTAssertEqual(rig.target, rig.orbitCenter)
        let after = rig.project(rig.orbitCenter, width: 1200, height: 800)
        XCTAssertEqual(centerScreen.x, after.x, accuracy: 1e-9)
        XCTAssertEqual(centerScreen.y, after.y, accuracy: 1e-9)
    }

    func testLargeOrbitsKeepModelCenterFixedAndAnglesBounded() {
        var rig = CameraRig()
        let center = SIMD3<Double>(146, -91, 1)
        rig.fit(bounds: [115, -107, -6, 177, -75, 8], width: 1200, height: 800)
        rig.pan(dx: 32, dy: 20, height: 800)
        let before = rig.project(center, width: 1200, height: 800)
        for dy in [10_000.0, 30, -10_000, -30] {
            rig.orbit(dx: 50, dy: dy, around: rig.orbitCenter)
            let after = rig.project(center, width: 1200, height: 800)
            XCTAssertEqual(before.x, after.x, accuracy: 1e-7)
            XCTAssertEqual(before.y, after.y, accuracy: 1e-7)
        }
        for _ in 0..<10_000 {
            rig.orbit(dx: 97, dy: 13, around: rig.orbitCenter)
            XCTAssertLessThanOrEqual(abs(rig.yaw), .pi)
            XCTAssertLessThanOrEqual(abs(rig.elevation), .pi)
        }
        let after = rig.project(center, width: 1200, height: 800)
        XCTAssertEqual(before.x, after.x, accuracy: 1e-7)
        XCTAssertEqual(before.y, after.y, accuracy: 1e-7)
    }

    func testOrbitContinuesOverBothPolesWithoutStopping() {
        var rig = CameraRig()
        rig.fit(bounds: [115, -107, -6, 177, -75, 8], width: 1200, height: 800)
        rig.pan(dx: 32, dy: 20, height: 800)
        let start = rig
        let center = rig.project(rig.orbitCenter, width: 1200, height: 800)
        let steps = 100
        let step = 2 * Double.pi / Double(steps)
        // Two complete vertical turns each way, crossing both poles.
        for direction in [1.0, -1.0] {
            var reachedUpsideDown = false
            for _ in 0..<(2 * steps) {
                let previous = rig
                rig.orbit(dx: 0, dy: direction * step / 0.008, around: rig.orbitCenter)
                reachedUpsideDown = reachedUpsideDown || rig.up.z < 0
                XCTAssertLessThanOrEqual(abs(rig.elevation), .pi)
                XCTAssertEqual(acos(min(simd_dot(previous.backward, rig.backward), 1)), step, accuracy: 1e-9)
                XCTAssertEqual(acos(min(simd_dot(previous.up, rig.up), 1)), step, accuracy: 1e-9)
                XCTAssertEqual(simd_dot(rig.up, rig.backward), 0, accuracy: 1e-12)
                let projected = rig.project(rig.orbitCenter, width: 1200, height: 800)
                XCTAssertEqual(projected.x, center.x, accuracy: 1e-7)
                XCTAssertEqual(projected.y, center.y, accuracy: 1e-7)
            }
            XCTAssertTrue(reachedUpsideDown)
            XCTAssertEqual(simd_distance(rig.backward, start.backward), 0, accuracy: 1e-9)
            XCTAssertEqual(simd_distance(rig.up, start.up), 0, accuracy: 1e-9)
            XCTAssertEqual(simd_distance(rig.target, start.target), 0, accuracy: 1e-7)
        }
    }

    func testOrbitFollowsViewportAxesThroughDirectionChangesAtAnyInclinationAndRoll() {
        for elevation in [0.4, .pi - 0.4, .pi / 2, -.pi / 2] {
            var rig = CameraRig()
            rig.fit(bounds: [-50, -20, 0, 50, 20, 35], width: 1200, height: 800)
            rig.elevation = elevation
            rig.roll = .pi / 3
            let start = rig
            let moves: [SIMD2<Double>] = [SIMD2(60, 0), SIMD2(0, 80), SIMD2(-40, 0)]
            for delta in moves + moves.reversed().map({ -$0 }) {
                let before = rig
                let near = rig.orbitCenter + rig.backward * (rig.radius * 0.5)
                let projected = rig.project(near, width: 1200, height: 800)
                rig.orbit(dx: delta.x, dy: delta.y, around: rig.orbitCenter)
                let movement = rig.project(near, width: 1200, height: 800) - projected
                // Projection is bottom-up, while positive orbit dy is a downward drag.
                let direction = simd_normalize(SIMD2(delta.x, -delta.y))
                XCTAssertEqual(simd_distance(simd_normalize(movement), direction), 0, accuracy: 1e-10)
                if delta.y == 0 {
                    XCTAssertEqual(simd_distance(rig.up, before.up), 0, accuracy: 1e-12)
                } else {
                    XCTAssertEqual(simd_distance(rig.right, before.right), 0, accuracy: 1e-12)
                }
            }
            XCTAssertEqual(simd_distance(rig.right, start.right), 0, accuracy: 1e-12)
            XCTAssertEqual(simd_distance(rig.up, start.up), 0, accuracy: 1e-12)
        }
    }
}
