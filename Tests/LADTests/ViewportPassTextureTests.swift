import AppKit
import Metal
import os
import QuartzCore
import SceneKit
import XCTest
@testable import LAD

/// The textures the viewport keeps between passes: none is replaced while the
/// view moves or the pointer passes over parts, and none outlasts its use.
final class ViewportPassTextureTests: XCTestCase {
    private let width = 1_600, height = 1_200

    @MainActor
    func testMovingTheViewAndChangingHighlightsKeepsTheTextures() throws {
        let fixture = try Fixture(width: width, height: height, lifetime: 60)
        let small = try fixture.square(at: -0.5, size: 0.1), large = try fixture.square(at: 0.3, size: 0.6)
        // A small highlight alone uses less than a full frame's textures.
        try fixture.draw([small])
        let first = fixture.identities
        XCTAssertEqual(first.count, 3, "The outline's coverage, its contour and the distances to it.")
        XCTAssertEqual(fixture.bytesPerPixel, 1, accuracy: 0.05)
        // Hovering over other small parts, one after another.
        for offset in [-0.6, 0.2, 0.7, -0.1] {
            try fixture.draw([try fixture.square(at: offset, size: 0.12)])
            XCTAssertEqual(fixture.identities, first)
        }

        // A large highlight with a small one, as a selected part with a hovered face.
        try fixture.draw([large, small])
        let grown = fixture.identities
        XCTAssertEqual(grown.count, 3)
        XCTAssertTrue(grown.isDisjoint(with: first))
        XCTAssertEqual(fixture.bytesPerPixel, 16, accuracy: 0.05)
        for step in 0..<8 {
            fixture.camera.simdPosition.x = Float(step) * 0.1
            try fixture.draw(step % 3 == 2 ? [small] : [large, small])
            XCTAssertEqual(fixture.identities, grown, "A frame replaced a texture while the view moved.")
        }
        // Translucent parts add their own.
        try fixture.draw([large, small], translucent: true)
        let all = fixture.identities
        XCTAssertEqual(all.count, 6)
        XCTAssertTrue(all.isSuperset(of: grown))
        XCTAssertEqual(fixture.bytesPerPixel, 30, accuracy: 0.05)
        for step in 0..<4 {
            fixture.camera.simdPosition.x = Float(step) * 0.1
            try fixture.draw(step == 1 ? [] : [small], translucent: step != 2)
            XCTAssertEqual(fixture.identities, all)
        }
    }

    /// A view that keeps moving, such as in a demonstration, gives back what it no longer uses.
    @MainActor
    func testTexturesFramesNoLongerUseAreReleasedWhileOthersAreDrawn() throws {
        // Drawing a frame can take longer than any short lifetime, so the test keeps the time.
        let time = OSAllocatedUnfairLock(initialState: TimeInterval(0))
        let fixture = try Fixture(width: width, height: height, lifetime: 5, now: { time.withLock { $0 } })
        try fixture.draw([try fixture.square(at: 0, size: 0.6)], translucent: true)
        let all = fixture.identities
        XCTAssertEqual(all.count, 6)
        let translucent = fixture.identities(of: [CADViewportPasses.colorFormat, .r16Float])
        time.withLock { $0 = 4 }
        try fixture.draw([], translucent: true)
        XCTAssertEqual(fixture.passes.releaseUnusedTextures(), 1, "The highlight's textures are due next.")
        XCTAssertEqual(fixture.identities, all)
        time.withLock { $0 = 6 }
        XCTAssertEqual(fixture.passes.releaseUnusedTextures(), 3, "The translucent parts' textures are due next.")
        XCTAssertEqual(fixture.identities.count, 3, "Only the translucent parts' textures are still in use.")
        XCTAssertTrue(fixture.identities.isSuperset(of: translucent))
        // Small highlights then start with small textures again.
        try fixture.draw([try fixture.square(at: 0, size: 0.1)])
        XCTAssertEqual(fixture.bytesPerPixel, 14 + 1, accuracy: 0.05)
    }

    /// Nothing draws in a view that does not change, so no frame can release them.
    @MainActor
    func testAViewThatStopsChangingGivesItsTexturesBack() async throws {
        let fixture = try Fixture(width: width, height: height, lifetime: 1)
        let layer = CAMetalLayer()
        layer.device = fixture.device
        layer.pixelFormat = CADViewportPasses.colorFormat
        var completed = 0
        let loop = try XCTUnwrap(ViewportRenderLoop(layer: layer, renderer: SCNRenderer(device: fixture.device, options: nil),
                                                    passes: fixture.passes) { _ in
            MainActor.assumeIsolated { completed += 1 }
        })
        defer { loop.stop() }
        let frame = try fixture.frame([try fixture.square(at: 0, size: 0.6)], translucent: true)
        // Scene, highlight and presented textures of a translucent, highlighted frame.
        let stored = width * height * 30
        for round in 1...2 {
            loop.submit(.init(frame: frame, source: fixture.source, generation: UInt64(round)))
            let deadline = ContinuousClock.now + .seconds(20)
            var used = 0
            while completed < round, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(2))
                used = max(used, fixture.device.currentAllocatedSize)
            }
            XCTAssertEqual(completed, round, "The view must draw, also after it gave its textures back.")
            while fixture.device.currentAllocatedSize > used - stored * 97 / 100, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertLessThanOrEqual(fixture.device.currentAllocatedSize, used - stored * 97 / 100,
                                     "An idle view must not keep the textures of its last frame.")
        }
    }

    // MARK: Support

    @MainActor
    private final class Fixture {
        let device: any MTLDevice
        let passes: CADViewportPasses
        let source: CADViewportSceneSource
        let camera = SCNNode()
        private let scene = SCNScene()
        private let queue: any MTLCommandQueue
        private let target: any MTLTexture
        private let renderer: SCNRenderer

        init(width: Int, height: Int, lifetime: TimeInterval,
             now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) throws {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal is required to draw.") }
            self.device = device
            passes = try CADViewportPasses(device: device, textureLifetime: lifetime, now: now)
            queue = try XCTUnwrap(device.makeCommandQueue())
            renderer = SCNRenderer(device: device, options: nil)
            camera.camera = SCNCamera()
            camera.camera?.usesOrthographicProjection = true
            camera.camera?.orthographicScale = 1
            camera.position = SCNVector3(0, 0, 5)
            scene.rootNode.addChildNode(camera)
            scene.rootNode.addChildNode(SCNNode(geometry: SCNBox(width: 0.5, height: 0.5, length: 0.5, chamferRadius: 0)))
            source = CADViewportSceneSource.install(in: scene)
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: CADViewportPasses.colorFormat,
                                                                      width: width, height: height, mipmapped: false)
            descriptor.usage = .renderTarget
            descriptor.storageMode = .private
            target = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        }

        var identities: Set<ObjectIdentifier> { identities(of: nil) }
        func identities(of formats: Set<MTLPixelFormat>?) -> Set<ObjectIdentifier> {
            let textures = passes.textures.filter { formats?.contains($0.pixelFormat) ?? true }
            // A new texture can take the address of a released one.
            seen += textures
            return Set(textures.map { ObjectIdentifier($0) })
        }
        private var seen: [any MTLTexture] = []
        /// Stored bytes per pixel of the frame, by the textures' formats and sizes.
        var bytesPerPixel: Double {
            passes.textures.reduce(0) { sum, texture in
                let size = [MTLPixelFormat.rgba16Float: 8, .r16Float: 2][texture.pixelFormat] ?? 4
                return sum + Double(texture.width * texture.height * size)
            } / Double(target.width * target.height)
        }

        /// A hovered square whose center and side are fractions of the frame, as in normalized device coordinates.
        func square(at center: Double, size: Double) throws -> CADViewportFrame.Batch {
            let a = Float(center - size), b = Float(center + size)
            let mask = try ViewportPassTestRenderer.mask(triangles: [[SIMD3(a, a, 1), SIMD3(b, a, 1), SIMD3(b, b, 1)],
                                                                     [SIMD3(a, a, 1), SIMD3(b, b, 1), SIMD3(a, b, 1)]], selected: false)
            return .init(rect: .init(low: SIMD2(repeating: max(-1, center - size)), high: SIMD2(repeating: min(1, center + size))),
                         masks: [mask])
        }

        func frame(_ batches: [CADViewportFrame.Batch], translucent: Bool = false) throws -> CADViewportFrame {
            var frame = CADViewportFrame(camera: .init(camera), width: target.width, height: target.height, referenceHeight: Double(target.height),
                                         translucent: translucent, palette: CADSceneView.highlightPalette, batches: batches)
            frame.highlightBounds = batches.dropFirst().reduce(batches.first?.rect) { $0?.union($1.rect) }
            return frame
        }

        func draw(_ batches: [CADViewportFrame.Batch], translucent: Bool = false) throws {
            let buffer = try XCTUnwrap(queue.makeCommandBuffer())
            passes.encode(try frame(batches, translucent: translucent), source: source, renderer: renderer, into: target,
                          commandBuffer: buffer)
            buffer.commit()
            buffer.waitUntilCompleted()
            XCTAssertEqual(buffer.status, .completed)
        }
    }
}
