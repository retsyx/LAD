import AppKit
import Metal
import SceneKit
import simd
import XCTest
@testable import LAD

/// A frame is made of several SceneKit passes. All of them must show one scene
/// from one camera while the main thread keeps changing both.
final class ViewportFrameConsistencyTests: XCTestCase {
    @MainActor
    func testEveryPassOfAFrameDrawsFromTheCameraTheFrameWasMadeWith() async throws {
        for (mode, passes) in [(ViewportDisplayMode.edges, 4), (.translucent, 3)] {
            let stage = try await Stage(mode: mode)
            stage.view.rightMouseDown(with: try mouse(.rightMouseDown, x: 80))
            let frames = try await stage.draw { step in
                stage.view.rightMouseDragged(with: try mouse(.rightMouseDragged, x: 80 + 60 * sin(Double(step) * 0.05)))
            }
            XCTAssertGreaterThan(Set(frames.map { $0.camera.columns.3.x }).count, 5, "The camera must move while frames are drawn.")
            for frame in frames {
                XCTAssertEqual(frame.draws.count, passes)
                let expected = frame.camera.inverse
                for (pass, draw) in frame.draws.enumerated() {
                    XCTAssertLessThan(difference(draw.view, expected), 1e-4, "Pass \(pass) of a frame in \(mode) had another camera.")
                }
            }
        }
    }

    @MainActor
    func testEveryPassOfAFrameShowsAMovingPartInOnePlace() async throws {
        let stage = try await Stage(mode: .edges)
        stage.view.rightMouseDown(with: try mouse(.rightMouseDown, x: 80))
        let frames = try await stage.draw { step in
            stage.view.rightMouseDragged(with: try mouse(.rightMouseDragged, x: 80 + 60 * sin(Double(step) * 0.05)))
            stage.update(x: Double(step) * 0.01)
        }
        XCTAssertGreaterThan(Set(frames.compactMap { $0.draws.first?.model.columns.3.x }).count, 5, "The part must move while frames are drawn.")
        for frame in frames {
            XCTAssertEqual(frame.draws.count, 4)
            guard let first = frame.draws.first else { continue }
            for (pass, draw) in frame.draws.enumerated() {
                XCTAssertLessThan(difference(draw.model, first.model), 1e-6, "Pass \(pass) of a frame had the part elsewhere.")
            }
        }
    }

    @MainActor
    func testEveryPassOfAFrameShowsOrHidesAPart() async throws {
        let stage = try await Stage(mode: .edges)
        let frames = try await stage.draw { _ in
            stage.update(hidden: Bool.random() ? [0] : [])
        }
        let counts = Dictionary(grouping: frames) { $0.draws.count }.mapValues(\.count)
        XCTAssertEqual(Set(counts.keys), [0, 4], "A part must be in all passes of a frame or in none: \(counts)")
    }

    /// The viewport's own thread, in a window that changes size, loses its
    /// viewport and closes in the middle of frames.
    @MainActor
    func testAWindowThatResizesAndClosesNeverWaitsForItsOwnFrame() async throws {
        TestScreen.hold()
        _ = NSApplication.shared
        let stage = try await Stage(mode: .edges)
        let window = FixedSizeWindow(contentRect: NSRect(x: 40, y: 40, width: 320, height: 240), styleMask: [.titled], backing: .buffered,
                                     defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = stage.view
        defer { window.close() }
        let limit = DispatchSource.makeTimerSource(queue: .global())
        limit.setEventHandler { fatalError("The main thread and the viewport's thread wait for each other.") }
        limit.schedule(deadline: .now() + 60)
        limit.activate()
        defer { limit.cancel() }
        window.orderFront(nil)
        var drawn = 0
        stage.view.onFrameRendered = { drawn += 1 }
        stage.view.rightMouseDown(with: try mouse(.rightMouseDown, x: 80))
        let deadline = ContinuousClock.now + .seconds(20)
        var step = 0
        while drawn < 60, ContinuousClock.now < deadline {
            step += 1
            stage.view.rightMouseDragged(with: try mouse(.rightMouseDragged, x: 80 + 60 * sin(Double(step) * 0.05)))
            if step % 3 == 0 { stage.update(x: Double(step) * 0.001) }
            if step % 20 == 0 { window.setContentSize(NSSize(width: 320 + step % 60, height: 240)) }
            if step % 90 == 0 {
                window.contentView = nil
                stage.update(x: Double(step) * 0.002)
                window.contentView = stage.view
                stage.view.rightMouseDown(with: try mouse(.rightMouseDown, x: 80))
            }
            try await Task.sleep(for: .microseconds(500))
        }
        XCTAssertGreaterThanOrEqual(drawn, 60)
        // One more frame is under way when the window closes.
        stage.update(x: 1)
        try await Task.sleep(for: .milliseconds(2))
        window.contentView = nil
        window.close()
        stage.update(x: 0)
        let draws = stage.view.sceneSource.betweenFrames { stage.take() }
        XCTAssertEqual(draws.count % 4, 0)
        for start in stride(from: 0, to: draws.count - 3, by: 4) {
            for draw in draws[start + 1..<start + 4] {
                XCTAssertLessThan(difference(draw.view, draws[start].view), 1e-6)
                XCTAssertLessThan(difference(draw.model, draws[start].model), 1e-6)
            }
        }
    }

    @MainActor
    private func mouse(_ type: NSEvent.EventType, x: Double) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 60), modifierFlags: [], timestamp: 0, windowNumber: 0,
                                         context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
    }

    private func difference(_ a: simd_float4x4, _ b: simd_float4x4) -> Float {
        (0..<4).map { simd_reduce_max(simd_abs(a[$0] - b[$0])) }.max()!
    }

    // MARK: Support

    private struct Draw { var view, model: simd_float4x4 }
    private struct Frame { var camera: simd_float4x4, draws: [Draw] }

    /// Draws nothing itself. Its node belongs to the first part and to every
    /// pass, so SceneKit calls it once in each, and it makes each pass slow
    /// enough for the main thread to get in between.
    private final class Recorder: NSObject, SCNNodeRendererDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var draws: [Draw] = []

        func renderNode(_ node: SCNNode, renderer: SCNRenderer, arguments: [String: Any]) {
            guard let view = (arguments[SCNViewTransform] as? NSValue)?.scnMatrix4Value,
                  let model = (arguments[SCNModelTransform] as? NSValue)?.scnMatrix4Value else { return }
            lock.withLock { draws.append(Draw(view: simd_float4x4(view), model: simd_float4x4(model))) }
            Thread.sleep(forTimeInterval: 0.001)
        }

        func take() -> [Draw] {
            lock.withLock {
                defer { draws = [] }
                return draws
            }
        }
    }

    /// A design view whose frames another thread draws into a texture, as the
    /// viewport's own thread does into its window.
    @MainActor
    private final class Stage {
        let view = CADSceneView(frame: NSRect(x: 0, y: 0, width: 160, height: 120))
        private let mode: ViewportDisplayMode
        private let mesh = BoxPreview.make((0..<4).map { [Double($0), 0, 0, Double($0) + 0.8, 2, 1] }, path: "/tmp/frame-consistency")
        private let recorder = Recorder()
        private let node = SCNNode()
        private let canvas: Canvas

        init(mode: ViewportDisplayMode) async throws {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal is required to draw.") }
            self.mode = mode
            canvas = try Canvas(device: device, scene: view.scene, recorder: recorder)
            view.preparesRendererResources = false
            update()
            guard try await view.waitForCaptureResources(until: .now + .seconds(20)) else { throw XCTSkip("The view was not prepared.") }
            node.categoryBitMask = CADViewportCategory.faces | CADViewportCategory.revealage | CADViewportCategory.decorations
                | CADViewportCategory.partialFaces | CADViewportCategory.partialDecorations
            node.rendererDelegate = recorder
            try XCTUnwrap(view.scene.rootNode.childNode(withName: "solid:0", recursively: true)).addChildNode(node)
            SCNTransaction.flush()
        }

        func take() -> [Draw] { recorder.take() }

        func update(x: Double = 0, hidden: Set<Int> = []) {
            let colors = Dictionary(uniqueKeysWithValues: (0..<mesh.solids).map { ($0, PartColor(red: 0.8, green: 0.3, blue: 0.2, alpha: 0.5)) })
            view.update(mesh: mesh, mode: mode, grid: false, command: nil, selectedSolids: [], hiddenSolids: hidden, solidColors: colors,
                        solidTransforms: x == 0 ? [:] : [0: [1, 0, 0, x, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]])
        }

        /// Changes the view over and over while 40 frames are drawn, each as
        /// the view was when the one before it was done.
        func draw(_ change: (Int) throws -> Void) async throws -> [Frame] {
            let deadline = ContinuousClock.now + .seconds(30)
            var frames: [Frame] = [], step = 0
            while frames.count < 40, ContinuousClock.now < deadline {
                let drawn = canvas.begin(view.makeFrame(width: 160, height: 120), source: view.sceneSource)
                while !drawn.isDone {
                    step += 1
                    try change(step)
                    try await Task.sleep(for: .microseconds(300))
                }
                frames.append(drawn.frame)
            }
            XCTAssertEqual(frames.count, 40)
            return frames
        }
    }

    private final class Drawn: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Frame?
        var isDone: Bool { lock.withLock { stored != nil } }
        var frame: Frame { lock.withLock { stored! } }
        func finish(_ frame: Frame) { lock.withLock { stored = frame } }
    }

    private final class Canvas: @unchecked Sendable {
        private let thread = DispatchQueue(label: "LAD test viewport renderer", qos: .userInteractive)
        private let passes: CADViewportPasses
        private let renderer: SCNRenderer
        private let commands: any MTLCommandQueue
        private let target: any MTLTexture
        private let recorder: Recorder

        init(device: any MTLDevice, scene: SCNScene, recorder: Recorder) throws {
            passes = try CADViewportPasses(device: device)
            renderer = SCNRenderer(device: device, options: nil)
            renderer.scene = scene
            commands = try XCTUnwrap(device.makeCommandQueue())
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: CADViewportPasses.colorFormat, width: 160, height: 120,
                                                                      mipmapped: false)
            descriptor.usage = .renderTarget
            descriptor.storageMode = .private
            target = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
            self.recorder = recorder
        }

        func begin(_ frame: CADViewportFrame, source: CADViewportSceneSource) -> Drawn {
            let drawn = Drawn()
            thread.async { [self] in
                let buffer = commands.makeCommandBuffer()!
                passes.encode(frame, source: source, renderer: renderer, into: target, commandBuffer: buffer)
                buffer.commit()
                buffer.waitUntilCompleted()
                drawn.finish(Frame(camera: frame.camera.transform, draws: recorder.take()))
            }
            return drawn
        }
    }
}
