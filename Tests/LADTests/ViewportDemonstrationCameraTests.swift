import AppKit
import simd
import XCTest
@testable import LAD

/// The user's camera through demonstrations that end, or go on, as the
/// geometry changes. Each view is compared with one shown the same without
/// the demonstration.
final class ViewportDemonstrationCameraTests: XCTestCase {
    private struct Shown {
        var mesh: PreviewMesh?
        var key: String?
        var command: ViewportCommand.Action? = nil
        var demonstration: CADViewportDemonstrationView? = nil
        var transforms: [Int: [Double]] = [:]
        /// Shows the next state before a large design has been prepared.
        var waits = true
    }

    private static let scripted = CADViewportDemonstrationView(camera: ProjectDemonstrationCamera(
        target: [3, 1, 2], yaw: 2.1, elevation: 0.9, roll: 0.15, distance: 31))
    private static let moved = [1: [1.0, 0, 0, 40, 0, 1, 0, -15, 0, 0, 1, 0, 0, 0, 0, 1]]

    private static let version = BoxPreview.make([[0, 0, 0, 30, 20, 10], [0, 0, 12, 30, 20, 15]], path: "/tmp/camera-version.step")
    private static let printing = BoxPreview.make([[0, 0, 0, 30, 20, 10], [35, 0, 0, 65, 20, 3]], path: "/tmp/camera-printing.step")
    private static let next = BoxPreview.make([[0, 0, 0, 80, 25, 10], [0, 0, 12, 80, 25, 15]], path: "/tmp/camera-next.step")
    /// Large enough to be prepared in the background.
    private static let large = BoxPreview.make((0..<60).map { [Double($0) * 3, 0, 0, Double($0) * 3 + 2, 20, 10] },
                                               path: "/tmp/camera-large.step")

    @MainActor
    func testGeometryThatEndsADemonstrationStartsFromTheUsersCamera() async throws {
        for projection in ViewportProjectionMode.allCases {
            for (mesh, key, transforms) in [(Self.printing, "a", [:]), (Self.next, "b", [:]), (Self.next, "b", Self.moved),
                                            (Self.large, "a", [:]), (Self.large, "b", [:])] {
                for command in [nil, .fit, .front] as [ViewportCommand.Action?] {
                    try await assertUsersCamera(projection, [
                        Shown(mesh: Self.version, key: "a", demonstration: Self.scripted),
                        Shown(mesh: mesh, key: key, command: command, transforms: transforms)
                    ])
                }
                // The new geometry takes a moment to load or prepare.
                try await assertUsersCamera(projection, [
                    Shown(mesh: Self.version, key: "a", demonstration: Self.scripted),
                    Shown(mesh: nil, key: key),
                    Shown(mesh: mesh, key: key, transforms: transforms)
                ])
            }
        }
    }

    @MainActor
    func testACommandThatEndsADemonstrationStartsFromTheUsersCamera() async throws {
        for projection in ViewportProjectionMode.allCases {
            for command in [.fit, .front, .top, .isometric] as [ViewportCommand.Action] {
                try await assertUsersCamera(projection, [
                    Shown(mesh: Self.version, key: "a", demonstration: Self.scripted),
                    Shown(mesh: Self.version, key: "a", command: command)
                ])
            }
        }
    }

    @MainActor
    func testADemonstrationOverNewGeometryGivesBackACameraThatShowsIt() async throws {
        for projection in ViewportProjectionMode.allCases {
            for (mesh, key, transforms) in [(Self.printing, "a", [:]), (Self.next, "b", [:]), (Self.next, "b", Self.moved),
                                            (Self.large, "a", [:]), (Self.large, "b", [:])] {
                // The demonstration goes on over the geometry, or starts with it.
                for first in [Self.scripted, nil] {
                    try await assertUsersCamera(projection, [
                        Shown(mesh: Self.version, key: "a", demonstration: first),
                        Shown(mesh: mesh, key: key, demonstration: Self.scripted, transforms: transforms),
                        Shown(mesh: mesh, key: key, transforms: transforms)
                    ])
                    // It ends while the geometry is still being prepared.
                    try await assertUsersCamera(projection, [
                        Shown(mesh: Self.version, key: "a", demonstration: first),
                        Shown(mesh: mesh, key: key, demonstration: Self.scripted, transforms: transforms, waits: false),
                        Shown(mesh: mesh, key: key, transforms: transforms)
                    ])
                }
            }
        }
    }

    /// Geometry replaces a camera the user moved during the demonstration
    /// like any other camera of theirs.
    @MainActor
    func testGeometryThatEndsADemonstrationKeepsACameraTheUserMovedDuringIt() async throws {
        for (mesh, key) in [(Self.printing, "a"), (Self.next, "b"), (Self.large, "a"), (Self.large, "b")] {
            for command in [nil, .fit] as [ViewportCommand.Action?] {
                let view = try makeView()
                try await show(Shown(mesh: Self.version, key: "a", command: .view(user, section: nil)), in: view)
                try await show(Shown(mesh: Self.version, key: "a", demonstration: Self.scripted), in: view)
                try scroll(view)
                let latest = view.cameraRig
                XCTAssertNotEqual(latest.distance, Self.scripted.camera?.distance)
                var left = Self.scripted
                left.leftScriptedCamera = true
                try await show(Shown(mesh: Self.version, key: "a", demonstration: left), in: view)
                try await show(Shown(mesh: mesh, key: key, command: command), in: view)

                let control = try makeView()
                try await show(Shown(mesh: Self.version, key: "a", command: .view(latest, section: nil)), in: control)
                try await show(Shown(mesh: mesh, key: key, command: command), in: control)
                assertSame(view.cameraRig, control.cameraRig, "\(key) \(String(describing: command))")
            }
        }
    }

    /// In a visible window the camera returns with a short motion, which
    /// another change can meet at its start or on its way.
    @MainActor
    func testChangesDuringTheCamerasReturnStartFromTheUsersCamera() async throws {
        TestScreen.hold()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let demonstration = Shown(mesh: Self.version, key: "a", demonstration: Self.scripted), stopped = Shown(mesh: Self.version, key: "a")
        let changes: [(String, ViewportProjectionMode, [Shown])] = [
            ("Fit", .perspective, [Shown(mesh: Self.version, key: "a", command: .fit)]),
            ("Front", .perspective, [Shown(mesh: Self.version, key: "a", command: .front)]),
            ("the printing version", .perspective, [Shown(mesh: Self.printing, key: "a")]),
            ("a new version", .perspective, [Shown(mesh: Self.next, key: "b")]),
            ("the other projection", .isometric, [stopped]),
            ("another demonstration", .perspective, [demonstration, Shown(mesh: Self.printing, key: "a")])
        ]
        for afterStop in [false, true] {
            for (name, projection, states) in changes {
                let view = try makeView(), control = try makeView()
                window.contentView = view
                window.orderFrontRegardless()
                for shown in [view, control] {
                    try await show(Shown(mesh: Self.version, key: "a", command: .view(user, section: nil)), in: shown)
                }
                try await show(demonstration, in: view)
                if afterStop {
                    try await show(stopped, in: view)
                    // Where nothing moves, the camera is back at once.
                    let shown = view.cameraRig, deadline = ContinuousClock.now + .seconds(2)
                    while view.isAnimatingCamera, view.cameraRig == shown, ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                }
                for state in states {
                    try await show(state, in: view, projection: projection)
                    var plain = state
                    plain.demonstration = nil
                    try await show(plain, in: control, projection: projection)
                }
                let deadline = ContinuousClock.now + .seconds(5)
                while view.isAnimatingCamera, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
                assertSame(view.cameraRig, control.cameraRig, "\(name) \(afterStop ? "after" : "at") the end of a demonstration")
                window.contentView = nil
            }
        }

        // Neither does the window stop the return on its way.
        let interruptions: [(String, (CADSceneView) -> Void)] = [
            ("another size", { $0.setFrameSize(NSSize(width: 500, height: 400)); $0.layout() }),
            ("another window", { _ in NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window) }),
            ("no window", { _ in window.contentView = nil })
        ]
        for (name, interrupt) in interruptions {
            let view = try makeView()
            window.setContentSize(NSSize(width: 640, height: 480))
            window.contentView = view
            window.orderFrontRegardless()
            try await show(Shown(mesh: Self.version, key: "a", command: .view(user, section: nil)), in: view)
            let before = view.cameraRig
            try await show(demonstration, in: view)
            view.layout()
            try await show(stopped, in: view)
            interrupt(view)
            XCTAssertFalse(view.isAnimatingCamera, name)
            assertSame(view.cameraRig, before, "Stop, then \(name)")
            window.contentView = nil
        }

        let view = try makeView()
        window.setContentSize(NSSize(width: 640, height: 480))
        window.contentView = view
        try await show(Shown(mesh: Self.version, key: "a", command: .view(user, section: nil)), in: view)
        try await show(demonstration, in: view)
        view.layout()
        try await show(stopped, in: view)
        view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3)))
        XCTAssertEqual(view.cameraRig.yaw, user.yaw, accuracy: 1e-9, "Fit from the keyboard keeps the user's angles.")
        XCTAssertEqual(view.cameraRig.elevation, user.elevation, accuracy: 1e-9)
        window.contentView = nil
    }

    /// A scripted camera shows all it frames whatever shape the viewport has
    /// or takes. One the user moved stays where it is.
    @MainActor
    func testAScriptedCameraFitsTheViewportAsItChangesShape() async throws {
        let bounds = Self.version.bounds, sizes = [(640.0, 480.0), (300, 640), (500, 500), (170, 700), (900, 300)]
        let fitted = try XCTUnwrap(ProjectDemonstrationCamera.fittedIsometric(bounds: bounds))
        let corners = (0..<8).map { SIMD3(bounds[$0 & 1 == 0 ? 0 : 3], bounds[$0 & 2 == 0 ? 1 : 4], bounds[$0 & 4 == 0 ? 2 : 5]) }
        for projection in ViewportProjectionMode.allCases {
            for (width, height) in sizes {
                let view = try makeView()
                resize(view, width, height)
                try await show(Shown(mesh: Self.version, key: "a", command: .view(user, section: nil)), in: view, projection: projection)
                let before = view.cameraRig
                try await show(Shown(mesh: Self.version, key: "a", demonstration: CADViewportDemonstrationView(camera: fitted)), in: view, projection: projection)
                for (width, height) in [(width, height)] + sizes {
                    resize(view, width, height)
                    let context = "\(projection), \(width)×\(height)"
                    // The sphere the camera is fitted to fills the narrower angle of view.
                    let half = 19 * Double.pi / 180, narrower = atan(tan(half) * min(width / height, 1))
                    XCTAssertEqual(view.cameraRig.distance, fitted.distance * sin(half) / sin(narrower), accuracy: 1e-9, context)
                    for corner in corners {
                        let point = view.cameraRig.project(corner, width: width, height: height)
                        XCTAssertTrue((0...width).contains(point.x) && (0...height).contains(point.y), "\(point) \(context)")
                    }
                }
                XCTAssertEqual(view.userCameraRig, before, "The user's camera is still held.")

                try scroll(view)
                let moved = view.cameraRig
                for (width, height) in sizes {
                    resize(view, width, height)
                    XCTAssertEqual(view.cameraRig, moved, "The user moved it.")
                }
            }
        }
    }

    // MARK: Support

    @MainActor
    private func resize(_ view: CADSceneView, _ width: Double, _ height: Double) {
        view.setFrameSize(NSSize(width: width, height: height))
        view.layout()
    }

    private var user: CameraRig {
        var rig = CameraRig()
        rig.target = SIMD3(12, 9, 4)
        rig.yaw = 0.7
        rig.elevation = 0.25
        rig.distance = 85
        return rig
    }

    @MainActor
    private func assertUsersCamera(_ projection: ViewportProjectionMode, _ states: [Shown], line: UInt = #line) async throws {
        let view = try makeView(), control = try makeView()
        for shown in [view, control] {
            try await show(Shown(mesh: Self.version, key: "a", command: .view(user, section: nil)), in: shown, projection: projection)
        }
        for state in states {
            try await show(state, in: view, projection: projection)
            if let camera = state.demonstration?.camera, state.waits {
                assertSame(ProjectDemonstrationCamera(view.cameraRig), camera, "The demonstration's camera shows", line: line)
            }
            var plain = state
            plain.demonstration = nil
            try await show(plain, in: control, projection: projection)
        }
        let story = "\(projection) " + states.map { "\($0.mesh?.stepPath ?? "nothing") \($0.command.map { "\($0)" } ?? "")" }.joined(separator: ", ")
        assertSame(view.cameraRig, control.cameraRig, story, line: line)
        XCTAssertEqual(view.userCameraRig, view.cameraRig, story, line: line)
    }

    private func assertSame(_ shown: CameraRig, _ expected: CameraRig, _ message: String, line: UInt = #line) {
        assertSame(ProjectDemonstrationCamera(shown), ProjectDemonstrationCamera(expected), message, line: line)
        XCTAssertEqual(simd_distance(shown.orbitCenter, expected.orbitCenter), 0, accuracy: 1e-9, message, line: line)
        XCTAssertEqual(shown.radius, expected.radius, accuracy: 1e-9, message, line: line)
        XCTAssertEqual(shown.usesOrthographicProjection, expected.usesOrthographicProjection, message, line: line)
    }

    private func assertSame(_ shown: ProjectDemonstrationCamera, _ expected: ProjectDemonstrationCamera, _ message: String, line: UInt) {
        for (value, other) in zip(shown.target + [shown.yaw, shown.elevation, shown.roll, shown.distance],
                                  expected.target + [expected.yaw, expected.elevation, expected.roll, expected.distance]) {
            XCTAssertEqual(value, other, accuracy: 1e-9, message, line: line)
        }
    }

    @MainActor
    private func makeView() throws -> CADSceneView {
        _ = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        view.preparesRendererResources = false
        return view
    }

    @MainActor
    private func show(_ state: Shown, in view: CADSceneView, projection: ViewportProjectionMode = .perspective) async throws {
        view.update(mesh: state.mesh, mode: .edges, grid: false, command: state.command.map { ViewportCommand($0) }, selectedSolids: [],
                    hiddenSolids: [], projection: projection, demonstrationView: state.demonstration, solidTransforms: state.transforms,
                    cameraKey: state.key)
        guard state.waits else { return }
        let ready = try await view.waitForCaptureResources(until: .now + .seconds(20))
        XCTAssertTrue(ready)
    }

    @MainActor
    private func scroll(_ view: CADSceneView) throws {
        view.scrollWheel(with: try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 40, wheel2: 0,
                                                     wheel3: 0).flatMap(NSEvent.init(cgEvent:))))
    }
}
