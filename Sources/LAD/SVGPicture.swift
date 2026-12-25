import Accelerate
import AppKit
import os
import WebKit

/// Draws an SVG file with WebKit, as a web page shows an image: it runs none
/// of its scripts and loads nothing it links to. It draws in a process of its
/// own, which can't read the user's files and ends when LAD lets go of it,
/// even amid a drawing that would take forever.
@MainActor
final class SVGPicture: NSObject, WKURLSchemeHandler, WKNavigationDelegate {
    /// Keeps the fine lines and small text of a whole drawing sheet readable.
    nonisolated private static let pixels = 8_000_000.0
    /// Agents accept no longer sides.
    nonisolated private static let maximumSide = 8_000.0

    private typealias Reply<Value> = (Result<Value, any Error>) -> Void

    /// Whether data in no format macOS decodes seems to be an SVG drawing.
    nonisolated static func isSVG(_ data: Data) -> Bool {
        let start = data.prefix(65_536)
        return [String.Encoding.utf8, .utf16LittleEndian, .utf16BigEndian].contains { encoding in
            ["<svg", ":svg"].contains { start.range(of: $0.data(using: encoding)!) != nil }
        }
    }

    /// The whole drawing in its proportions, on white, or on black if it only
    /// stands out there. Call from a background thread, which waits for the
    /// main thread and WebKit. Drawing 40 MB of short lines takes about 4 seconds.
    nonisolated static func draw(_ svg: Data, timeLimit: TimeInterval = 10) throws -> CGImage {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let picture = DispatchQueue.main.sync { SVGPicture(svg) }
        defer { DispatchQueue.main.async { picture.webView = nil } }
        // WebKit can take a while to start on a busy Mac, and to stop drawing
        // an SVG that took too long.
        let ready = DispatchTime.now() + 60
        while try !answer(before: ready, orThrow: notReady, { picture.open(reply: $0) }) {}
        let deadline = DispatchTime.now() + timeLimit
        let size = try answer(before: deadline) { picture.measure(reply: $0) }
        try answer(before: deadline) { picture.paint(size, reply: $0) }
        let onWhite = try answer(before: deadline) { picture.snapshot(on: "white", reply: $0) }
        let contrastOnWhite = 1.05 / (try luminances(of: onWhite).lowerBound + 0.05)
        // What it takes to make out lines and symbols.
        if contrastOnWhite >= 3 { return onWhite }
        let onBlack = try answer(before: deadline) { picture.snapshot(on: "black", reply: $0) }
        let contrastOnBlack = (try luminances(of: onBlack).upperBound + 0.05) / 0.05
        guard max(contrastOnWhite, contrastOnBlack) > 1.02 else {
            throw LADError.message("The SVG shows nothing. Files it links to are not loaded.")
        }
        return contrastOnBlack > contrastOnWhite ? onBlack : onWhite
    }

    /// Waits for a step taken on the main thread.
    nonisolated private static func answer<Value>(before deadline: DispatchTime, orThrow failure: LADError = tooComplex,
                                                  _ step: @escaping @MainActor (@escaping Reply<Value>) -> Void) throws -> Value {
        let answered = DispatchSemaphore(value: 0)
        let answer = OSAllocatedUnfairLock<Result<Value, any Error>?>(uncheckedState: nil)
        DispatchQueue.main.async {
            step { result in
                answer.withLockUnchecked { $0 = result }
                answered.signal()
            }
        }
        guard answered.wait(timeout: deadline) == .success, let result = answer.withLockUnchecked({ $0 }) else { throw failure }
        return try result.get()
    }

    nonisolated private static func isDrawn(_ image: CGImage) -> Bool {
        var pixel: [UInt8] = [0, 0, 0, 0]
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        image.cropping(to: CGRect(x: 0, y: 0, width: 1, height: 1)).map { context?.draw($0, in: CGRect(x: 0, y: 0, width: 1, height: 1)) }
        return pixel[3] == 255
    }

    /// The darkest and the lightest one in the image.
    nonisolated private static func luminances(of image: CGImage) throws -> ClosedRange<Double> {
        guard let space = CGColorSpace(name: CGColorSpace.linearGray),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            throw LADError.message("The image could not be prepared for the prompt.")
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        var pixels = vImage_Buffer(data: context.data, height: vImagePixelCount(image.height), width: vImagePixelCount(image.width),
                                   rowBytes: context.bytesPerRow)
        var counts = [vImagePixelCount](repeating: 0, count: 256)
        vImageHistogramCalculation_Planar8(&pixels, &counts, vImage_Flags(kvImageNoFlags))
        let present = counts.indices.filter { counts[$0] > 0 }
        return Double(present.first ?? 0) / 255 ... Double(present.last ?? 255) / 255
    }

    nonisolated private static let tooComplex = LADError.message("The SVG is too complex to draw. Attach it as a PNG image instead.")
    nonisolated private static let notReady = LADError.message("The SVG could not be drawn. Try again.")
    nonisolated private static let notDrawn = LADError.message("The SVG could not be drawn. It is damaged or not an SVG drawing.")

    private var webView: WKWebView?
    private let svg: Data
    private var opened: Reply<Bool>?

    private init(_ svg: Data) { self.svg = svg }

    // MARK: Steps

    /// Shows an empty page, and replies with whether WebKit draws it.
    private func open(reply: @escaping Reply<Bool>) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.setURLSchemeHandler(self, forURLScheme: Self.page.scheme!)
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 100, height: 100), configuration: configuration)
        // An SVG can have other colors for dark windows.
        webView.appearance = NSAppearance(named: .aqua)
        webView.navigationDelegate = self
        self.webView = webView
        opened = reply
        webView.load(URLRequest(url: Self.page))
    }

    /// Replies with the drawing's width and height on some scale.
    private func measure(reply: @escaping Reply<CGSize>) {
        run(Self.measuring, ["maximumBytes": SourceImport.maximumImageFileBytes]) { result in
            reply(result.flatMap { found in
                if found as? String == "complex" { return .failure(Self.tooComplex) }
                guard let sides = found as? [Double], sides.count == 2, sides.allSatisfy({ $0.isFinite && $0 > 0 }) else {
                    return .failure(Self.notDrawn)
                }
                return .success(CGSize(width: sides[0], height: sides[1]))
            })
        }
    }

    /// Draws only once, on a canvas, as the web view draws its content in many tiles.
    private func paint(_ size: CGSize, reply: @escaping Reply<Void>) {
        // A snapshot has as many pixels to a point as the screen.
        let density = NSScreen.main?.backingScaleFactor ?? 1
        let scale = min(Self.maximumSide / max(size.width, size.height), (Self.pixels / size.width / size.height).squareRoot()) / density
        let points = CGSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
        webView?.setFrameSize(points)
        run("""
            const [image] = document.images, canvas = document.createElement("canvas");
            canvas.width = width * density;
            canvas.height = height * density;
            canvas.style = `display: block; width: ${width}px; height: ${height}px`;
            image.style = "";
            // In exact proportions it fills the canvas to its edges. Drawn in
            // memory: a virtual Mac's GPU leaves a canvas WebKit draws there blank.
            const context = canvas.getContext("2d", { willReadFrequently: true });
            context.scale(canvas.width / size[0], canvas.height / size[1]);
            context.drawImage(image, 0, 0, ...size);
            document.body.replaceChildren(canvas);
            """, ["size": [size.width, size.height], "width": points.width, "height": points.height, "density": density]) { reply($0.map { _ in }) }
    }

    private func snapshot(on background: String, reply: @escaping Reply<CGImage>) {
        run("document.body.style.background = background", ["background": background]) { [weak self] result in
            if case .failure(let error) = result { return reply(.failure(error)) }
            self?.webView?.takeSnapshot(with: nil) { image, _ in
                // WebKit can also give one with nothing in it, not even the background.
                guard let image = image?.cgImage(forProposedRect: nil, context: nil, hints: nil), Self.isDrawn(image) else {
                    return reply(.failure(Self.notReady))
                }
                reply(.success(image))
            }
        }
    }

    /// Runs a script of LAD's own, which the page and the SVG can't see.
    private func run(_ script: String, _ arguments: [String: Any] = [:], reply: @escaping Reply<Any?>) {
        webView?.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .defaultClient) { result in
            switch result {
            case .success(let value): reply(.success(value))
            case .failure(let error as WKError) where error.code == .javaScriptExceptionOccurred: reply(.failure(Self.notDrawn))
            // Its process ran out of memory, or ended for another reason.
            case .failure: reply(.failure(Self.tooComplex))
            }
        }
    }

    // MARK: Page

    private static let page = URL(string: "lad-svg://svg/page")!
    private static let html = """
        <!DOCTYPE html>
        <meta http-equiv="Content-Security-Policy"
              content="default-src 'none'; connect-src lad-svg: blob:; img-src blob:; style-src 'unsafe-inline'">
        <style>html { overflow: hidden } body { margin: 0; width: 10000px } img { visibility: hidden }</style>
        <body></body>
        """

    private static let measuring = """
        const type = "image/svg+xml";
        let file = await (await fetch("drawing")).blob();
        const [first, second] = new Uint8Array(await file.slice(0, 2).arrayBuffer());
        if (first == 0x1f && second == 0x8b) {
            const { readable, writable } = new DecompressionStream("gzip"), reader = readable.getReader(), parts = [];
            const writer = writable.getWriter();
            writer.write(await file.arrayBuffer());
            writer.close();
            for (let size = 0, part; !(part = await reader.read()).done;) {
                parts.push(part.value);
                if ((size += part.value.length) > maximumBytes) return "complex";
            }
            file = new Blob(parts, { type });
        }

        const request = new XMLHttpRequest();
        request.open("GET", URL.createObjectURL(file));
        request.responseType = "document";
        await new Promise(done => { request.onloadend = done; request.send(); });
        const root = request.response?.documentElement;
        if (!(root instanceof SVGSVGElement)) return null;

        // Elements that repeat others which repeat others soon add up to more than fits into memory.
        const counts = new Map();
        const count = element => {
            if (counts.has(element)) return counts.get(element);
            counts.set(element, 0);
            let sum = 1;
            for (const child of element.children) sum += count(child);
            const repeated = element instanceof SVGUseElement && request.response.getElementById(element.href.baseVal.slice(1));
            if (repeated) sum += count(repeated);
            counts.set(element, sum);
            return sum;
        };
        try { if (count(root) > 1000000) return "complex"; } catch { return "complex"; }

        const open = async file => {
            const image = new Image();
            image.src = URL.createObjectURL(file);
            try { await image.decode(); } catch { return null; }
            document.body.replaceChildren(image);
            return image;
        };
        const size = image => { const { width, height } = image.getBoundingClientRect(); return [width, height]; };
        const enlarged = image => {
            const [width, height] = size(image);
            image.style = width < height ? "height: 1000000px" : "width: 1000000px";
            const sides = size(image);
            // Without proportions the other side stays.
            return width < height ? sides[0] == width && height != 1000000 ? null : sides
                                  : sides[1] == height && width != 1000000 ? null : sides;
        };
        let image = await open(file), sides = image && enlarged(image);
        if (sides) return sides;

        // It has no size or one below a pixel. Without a view box either, all there is to see counts.
        if (!(root.viewBox.baseVal?.width > 0 && root.viewBox.baseVal.height > 0)) {
            const copy = document.importNode(root, true);
            for (const element of copy.querySelectorAll("*")) if (element.namespaceURI != root.namespaceURI) element.remove();
            copy.setAttribute("width", 1);
            copy.setAttribute("height", 1);
            document.body.append(copy);
            const { x, y, width, height } = copy.getBBox(), margin = Math.max(width, height) / 20 || 1;
            root.setAttribute("viewBox", [x - margin, y - margin, width + 2 * margin, height + 2 * margin].join(" "));
        }
        const { width, height } = root.viewBox.baseVal, scale = 100 / Math.min(width, height);
        root.setAttribute("width", width * scale);
        root.setAttribute("height", height * scale);
        image = await open(new Blob([new XMLSerializer().serializeToString(root)], { type }));
        return image && enlarged(image);
        """

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let (body, type) = ["/page": (Data(Self.html.utf8), "text/html"),
                                                              "/drawing": (svg, "image/svg+xml")][url.path],
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": type]) else {
            return task.didFailWithError(URLError(.unsupportedURL))
        }
        task.didReceive(response)
        task.didReceive(body)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.request.url == Self.page && opened != nil ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let opened else { return }
        self.opened = nil
        snapshot(on: "white") { opened(.success((try? $0.get()) != nil)) }
    }
}
