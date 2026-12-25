import AppKit
import Metal
import WebKit
import XCTest
@testable import LAD

/// TEMPORARY, for one CI run, then to be removed: on the CI runner every SVG
/// drawing comes out blank. This prints, in lines that start with
/// "SVG DIAGNOSTIC:", how WebKit draws there, step by step, and passes
/// whatever it finds.
final class SVGPictureCIDiagnosticTests: XCTestCase {
    /// A red left half and a blue right half, without a foreignObject, so a
    /// canvas it is drawn on can be read.
    fileprivate static let svg = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24"><rect width="12" height="24" fill="red"/><rect x="12" width="12" height="24" fill="blue"/></svg>"#.utf8)
    private static let places = [("left", 0.25, 0.5), ("right", 0.75, 0.5), ("corner", 0.02, 0.02)]

    @MainActor
    func testPrintsHowWebKitDrawsSVG() async {
        // Each step that WebKit doesn't answer is given up, so all of it ends within about a minute.
        let deadline = ContinuousClock.now + .seconds(40)
        var lines: [String] = []
        defer { print((["begin"] + lines + ["end"]).map { "SVG DIAGNOSTIC: " + $0 }.joined(separator: "\n")) }
        lines.append(contentsOf: Self.environment())
        let density = NSScreen.main?.backingScaleFactor ?? 1
        // As SVGPicture draws a square: 2828 pixels a side.
        let pixels = 2828.0, points = (pixels / density).rounded()
        let steps: [(String, String)] = [
            ("canvas", Self.canvas(pixels: pixels, points: points, options: "{}")),
            ("canvas, willReadFrequently", Self.canvas(pixels: pixels, points: points, options: "{ willReadFrequently: true }")),
            ("small canvas, 200 px", Self.canvas(pixels: 200, points: (200 / density).rounded(), options: "{}")),
            ("img, no canvas", """
                const image = await open();
                image.style = "display: block; width: \(points)px; height: \(points)px";
                document.body.replaceChildren(image);
                return { page: [innerWidth, innerHeight, devicePixelRatio] };
                """)
        ]
        for (name, script) in steps {
            let start = ContinuousClock.now
            let page = DiagnosticPage(deadline: deadline)
            func note(_ line: String) { lines.append("[\(name)] " + line) }
            do {
                try await page.open()
                note("empty page snapshot: " + (try await page.snapshot()))
                note("GPU process: " + page.gpuProcess())
                let size = name.hasPrefix("small") ? (200 / density).rounded() : points
                page.webView?.setFrameSize(NSSize(width: size, height: size))
                note("drawn: \(Self.describe(try await page.run(script)))")
                note("snapshot: " + (try await page.snapshot()))
                note("GPU process: " + page.gpuProcess())
                if name.hasPrefix("canvas") || name.hasPrefix("small") {
                    note("canvas pixels read by the page: \(Self.describe(try await page.run(Self.reading)))")
                }
            } catch {
                note("failed: \(error.localizedDescription)")
                note("GPU process: " + page.gpuProcess())
            }
            note("took \(Self.seconds(since: start))")
            page.close()
        }
        lines.append(await Self.drawnByLAD(within: 20))
    }

    // MARK: Steps

    private static func canvas(pixels: Double, points: Double, options: String) -> String {
        """
        const image = await open(), canvas = document.createElement("canvas");
        canvas.width = \(pixels);
        canvas.height = \(pixels);
        canvas.style = "display: block; width: \(points)px; height: \(points)px";
        const context = canvas.getContext("2d", \(options));
        context.drawImage(image, 0, 0, canvas.width, canvas.height);
        document.body.replaceChildren(canvas);
        return { page: [innerWidth, innerHeight, devicePixelRatio], attributes: JSON.stringify(context.getContextAttributes()) };
        """
    }

    private static let reading = """
        const [canvas] = document.getElementsByTagName("canvas"), context = canvas.getContext("2d");
        const at = (x, y) => Array.from(context.getImageData(Math.floor(x * canvas.width), Math.floor(y * canvas.height), 1, 1).data).join(",");
        return { left: at(0.25, 0.5), right: at(0.75, 0.5), corner: at(0.02, 0.02) };
        """

    /// The whole drawing as LAD makes it. A drawing that doesn't end is left
    /// to block its thread until the test process ends.
    private static func drawnByLAD(within seconds: Double) async -> String {
        let start = ContinuousClock.now
        let result = (try? await withCheckedThrowingContinuation { continuation in
            let once = Once(continuation)
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { once.finish(.success("gave no answer in \(seconds) s")) }
            Thread.detachNewThread {
                do {
                    let image = try SVGPicture.draw(svg)
                    once.finish(.success("\(image.width)x\(image.height) px, " + colors(of: image)))
                } catch { once.finish(.success("failed: \(error.localizedDescription)")) }
            }
        }) ?? ""
        return "[SVGPicture.draw] \(result), took \(Self.seconds(since: start))"
    }

    // MARK: Reporting

    @MainActor
    private static func environment() -> [String] {
        var lines = [
            "macOS \(ProcessInfo.processInfo.operatingSystemVersionString), \(ProcessInfo.processInfo.activeProcessorCount) active processors, "
                + "WebKit \(Bundle(for: WKWebView.self).infoDictionary?["CFBundleVersion"] as? String ?? "?")"
        ]
        let screens = NSScreen.screens.map { screen in
            "\(screen.backingScaleFactor)x \(Int(screen.frame.width))x\(Int(screen.frame.height)) pt, \(screen.colorSpace?.localizedName ?? "no color space")"
        }
        lines.append("screens: " + (screens.isEmpty ? "none" : screens.joined(separator: " | ")) + (NSScreen.main == nil ? ", no main screen" : ""))
        lines.append("Metal: " + (MTLCreateSystemDefaultDevice().map { "\($0.name), low power \($0.isLowPower), headless \($0.isHeadless)" } ?? "no device")
            + "; all: " + MTLCopyAllDevices().map(\.name).joined(separator: ", "))
        let preferences = WKWebViewConfiguration().preferences
        var settings: [String] = []
        for key in ["_acceleratedDrawingEnabled", "_canvasUsesAcceleratedDrawing", "_acceleratedCompositingEnabled"] {
            let value = preferences.responds(to: NSSelectorFromString(key)) ? "\(preferences.value(forKey: key) ?? "nil")" : "unknown"
            settings.append("\(key) \(value)")
        }
        let features = WKPreferences.responds(to: NSSelectorFromString("_features"))
            ? (WKPreferences.perform(NSSelectorFromString("_features"))?.takeUnretainedValue() as? [NSObject]) ?? [] : []
        let isEnabled = NSSelectorFromString("_isEnabledForFeature:")
        for key in ["UseGPUProcessForCanvasRenderingEnabled", "UseGPUProcessForDOMRenderingEnabled", "IOSurfaceLosslessCompressionEnabled",
                    "RemoteSnapshottingEnabled", "CanvasUsesAcceleratedDrawing"] {
            guard let feature = features.first(where: { $0.value(forKey: "key") as? String == key }), preferences.responds(to: isEnabled) else {
                settings.append("\(key) unknown")
                continue
            }
            typealias Query = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
            let query = unsafeBitCast(preferences.method(for: isEnabled), to: Query.self)
            settings.append("\(key) \(query(preferences, isEnabled, feature))")
        }
        lines.append("WebKit settings: " + settings.joined(separator: ", "))
        return lines
    }

    fileprivate static func colors(of image: CGImage) -> String {
        var pixels = [UInt8](repeating: 0, count: 4)
        return places.map { name, x, y in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: &pixels, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return "\(name) ?" }
            context.clear(CGRect(x: 0, y: 0, width: 1, height: 1))
            // The pixel goes to the context's only one; the image's origin is at its top left.
            context.draw(image, in: CGRect(x: -Double(Int(x * Double(image.width))), y: -Double(image.height - 1 - Int(y * Double(image.height))),
                                           width: Double(image.width), height: Double(image.height)))
            return "\(name) " + pixels.map(String.init).joined(separator: ",")
        }.joined(separator: " ")
    }

    private static func describe(_ value: Any?) -> String {
        guard let value else { return "nil" }
        if let dictionary = value as? [String: Any] {
            return "{" + dictionary.keys.sorted().map { "\($0): \(describe(dictionary[$0]))" }.joined(separator: ", ") + "}"
        }
        if let array = value as? [Any] { return "[" + array.map { describe($0) }.joined(separator: ", ") + "]" }
        return "\(value)"
    }

    private static func seconds(since start: ContinuousClock.Instant) -> String {
        String(format: "%.2f s", seconds(ContinuousClock.now - start))
    }

    fileprivate static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}

/// A page like SVGPicture's, which serves the drawing itself.
@MainActor
private final class DiagnosticPage: NSObject, WKURLSchemeHandler, WKNavigationDelegate {
    private(set) var webView: WKWebView?
    private let deadline: ContinuousClock.Instant
    private var opened: ((Result<Void, any Error>) -> Void)?
    private static let page = URL(string: "lad-diagnostic://svg/page")!
    private static let html = """
        <!DOCTYPE html>
        <style>html { overflow: hidden; background: white } body { margin: 0; background: white }</style>
        <body></body>
        """
    /// Opens the drawing as an image, as SVGPicture does.
    private static let opening = """
        const open = async () => {
            const file = await (await fetch("drawing")).blob(), image = new Image();
            image.src = URL.createObjectURL(file);
            await image.decode();
            return image;
        };
        """

    init(deadline: ContinuousClock.Instant) { self.deadline = deadline }

    func open() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.setURLSchemeHandler(self, forURLScheme: Self.page.scheme!)
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 100, height: 100), configuration: configuration)
        webView.appearance = NSAppearance(named: .aqua)
        webView.navigationDelegate = self
        self.webView = webView
        try await within("Loading the page") { reply in
            self.opened = reply
            webView.load(URLRequest(url: Self.page))
        }
    }

    func run(_ script: String) async throws -> Any? {
        guard let webView else { throw LADError.message("No web view") }
        return try await within("The script") { reply in
            webView.callAsyncJavaScript(Self.opening + script, arguments: [:], in: nil, in: .defaultClient) { reply($0.map { $0 as Any? }) }
        }
    }

    /// Its size, scale and colors.
    func snapshot() async throws -> String {
        guard let webView else { throw LADError.message("No web view") }
        let bounds = webView.bounds.size
        return try await within("The snapshot") { reply in
            webView.takeSnapshot(with: nil) { image, error in
                guard let image else { return reply(.failure(error ?? LADError.message("No snapshot and no error"))) }
                guard let picture = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                    return reply(.success("\(Int(image.size.width))x\(Int(image.size.height)) pt without a CGImage"))
                }
                let space = picture.colorSpace?.name.map { $0 as String } ?? "no color space"
                reply(.success("\(Int(image.size.width))x\(Int(image.size.height)) pt of a \(Int(bounds.width))x\(Int(bounds.height)) pt view, "
                    + "\(picture.width)x\(picture.height) px, \(picture.bitsPerPixel) bits, \(space): "
                    + SVGPictureCIDiagnosticTests.colors(of: picture)))
            }
        }
    }

    func gpuProcess() -> String {
        guard let webView, webView.responds(to: NSSelectorFromString("_gpuProcessIdentifier")),
              let identifier = (webView.value(forKey: "_gpuProcessIdentifier") as? NSNumber)?.int32Value else { return "unknown" }
        guard identifier > 0 else { return "none (\(identifier))" }
        return "\(identifier) " + (kill(identifier, 0) == 0 || errno == EPERM ? "running" : "not running")
    }

    func close() { webView = nil }

    /// Waits at most 5 seconds for a step WebKit answers, and not past the deadline.
    private func within<Value>(_ step: String, _ start: (@escaping (Result<Value, any Error>) -> Void) -> Void) async throws -> Value {
        let left = deadline - ContinuousClock.now
        guard left > .zero else { throw LADError.message("\(step) was not tried: the diagnostic ran out of time") }
        let wait = SVGPictureCIDiagnosticTests.seconds(min(left, .seconds(5)))
        return try await withCheckedThrowingContinuation { continuation in
            let once = Once(continuation)
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                once.finish(.failure(LADError.message("\(step) gave no answer in \(String(format: "%.1f", wait)) s")))
            }
            start { result in DispatchQueue.main.async { once.finish(result) } }
        }
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let (body, type) = ["/page": (Data(Self.html.utf8), "text/html"),
                                                              "/drawing": (SVGPictureCIDiagnosticTests.svg, "image/svg+xml")][url.path],
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": type]) else {
            return task.didFailWithError(URLError(.unsupportedURL))
        }
        task.didReceive(response)
        task.didReceive(body)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finishOpening(.success(())) }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { finishOpening(.failure(error)) }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        finishOpening(.failure(error))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finishOpening(.failure(LADError.message("The web content process ended")))
    }

    private func finishOpening(_ result: Result<Void, any Error>) {
        let opened = opened
        self.opened = nil
        opened?(result)
    }
}

/// Resumes with whichever answer comes first.
private final class Once<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, any Error>?

    init(_ continuation: CheckedContinuation<Value, any Error>) { self.continuation = continuation }

    func finish(_ result: Result<Value, any Error>) {
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}
