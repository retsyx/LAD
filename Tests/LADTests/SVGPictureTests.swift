import AppKit
import Darwin
import UniformTypeIdentifiers
import XCTest
@testable import LAD

/// Agents can't read SVG files, so one attached as an image becomes a picture
/// of its drawing.
final class SVGPictureTests: XCTestCase {
    private static let black = [0, 0, 0], white = [255, 255, 255], red = [255, 0, 0], green = [0, 128, 0], blue = [0, 0, 255]

    func testAnSVGIsDrawnWholeAndLargeWhateverSizeItStates() async throws {
        // A red and a blue half beside or above each other, in a rectangle of the given sides.
        func halves(_ root: String, _ width: Double, _ height: Double) -> String {
            let (w, h, x, y) = width >= height ? (width / 2, height, width / 2, 0) : (width, height / 2, 0, height / 2)
            return "<svg xmlns=\"http://www.w3.org/2000/svg\" \(root)><rect width=\"\(w)\" height=\"\(h)\" fill=\"red\"/>"
                + "<rect x=\"\(x)\" y=\"\(y)\" width=\"\(w)\" height=\"\(h)\" fill=\"blue\"/></svg>"
        }
        let icon = halves(#"width="24" height="24""#, 24, 24)
        let cases: [(String, Data, Double)] = [
            ("an icon", Data(icon.utf8), 1),
            ("only a view box", Data(halves(#"viewBox="0 0 300 100""#, 300, 100).utf8), 3),
            ("a view box and a relative size", Data(halves(#"width="100%" height="100%" viewBox="0 0 100 300""#, 100, 300).utf8), 1 / 3.0),
            ("millimeters", Data(halves(#"width="120mm" height="80mm" viewBox="0 0 120 80""#, 120, 80).utf8), 1.5),
            ("a view box of one unit", Data(halves(#"viewBox="0 0 1 0.5""#, 1, 0.5).utf8), 2),
            ("less than a pixel", Data(halves(#"width="0.5" height="0.25" viewBox="0 0 2 1""#, 2, 1).utf8), 2),
            ("a huge size", Data(halves(#"width="1e10" height="1e9" viewBox="0 0 100 10""#, 100, 10).utf8), 10),
            ("a long strip", Data(halves(#"width="1000000" height="1000""#, 1_000_000, 1_000).utf8), 1_000),
            ("a high strip", Data(halves(#"width="1000" height="1000000""#, 1_000, 1_000_000).utf8), 0.001),
            ("UTF-16", try XCTUnwrap(icon.data(using: .utf16)), 1),
            ("a namespace prefix", Data(icon.replacingOccurrences(of: "<svg xmlns=", with: "<s:svg xmlns:s=")
                .replacingOccurrences(of: "<rect", with: "<s:rect").replacingOccurrences(of: "</svg", with: "</s:svg").utf8), 1)
        ]
        for (name, svg, proportions) in cases {
            let picture = try await picture(of: svg)
            let width = Double(picture.width), height = Double(picture.height)
            // Both sides are rounded to whole points of two pixels.
            XCTAssertEqual(width, height * proportions, accuracy: 1.01 * (1 + proportions), name)
            XCTAssertTrue(width * height > 7_900_000 || max(width, height) >= 7_998, "\(name): \(width) x \(height)")
            XCTAssertLessThanOrEqual(width * height, 8_100_000, name)
            XCTAssertLessThanOrEqual(max(width, height), 8_000, name)
            let (first, second) = proportions >= 1 ? ((0.25, 0.5), (0.75, 0.5)) : ((0.5, 0.25), (0.5, 0.75))
            XCTAssertEqual(picture.color(first), Self.red, name)
            XCTAssertEqual(picture.color(second), Self.blue, name)
            for corner in [(0, 0), (0.9999, 0.9999)] {
                XCTAssertGreaterThan(picture.color(corner).max()! - picture.color(corner).min()!, 250, "\(name) must reach \(corner).")
            }
        }
    }

    /// Browsers would cut these off at 300 by 150 pixels.
    func testAnSVGWithoutAnySizeShowsAllItDraws() async throws {
        let drawing = #"<rect x="-100" y="50" width="900" height="600" fill="green"/><path d="M-100 350H800" stroke="black" stroke-width="20"/>"#
        for size in ["", #"width="400""#, #"width="0" height="0""#] {
            let picture = try await picture(of: Data("<svg xmlns=\"http://www.w3.org/2000/svg\" \(size)>\(drawing)</svg>".utf8))
            // The drawing with 45 units around it.
            XCTAssertEqual(Double(picture.width) / Double(picture.height), 990.0 / 690, accuracy: 0.002, size)
            func color(_ x: Double, _ y: Double) -> [Int] { picture.color(((x + 145) / 990, (y - 5) / 690)) }
            for (x, y) in [(-95.0, 55.0), (795, 55), (-95, 645), (795, 645)] { XCTAssertEqual(color(x, y), Self.green, "\(size) \(x) \(y)") }
            for (x, y) in [(-105.0, 45.0), (805, 45), (-105, 655), (805, 655)] { XCTAssertEqual(color(x, y), Self.white, "\(size) \(x) \(y)") }
            XCTAssertEqual(color(300, 350), Self.black, size)
        }
    }

    func testDrawingsStandOutFromTheirBackground() async throws {
        func lines(_ color: String, width: Double = 10) -> Data {
            Data("""
                <svg xmlns="http://www.w3.org/2000/svg" width="200" height="100"><style>path { stroke: \(color); stroke-width: \(width) }
                @media (prefers-color-scheme: dark) { path { stroke: red } }</style><path d="M20 50H180"/></svg>
                """.utf8)
        }
        for color in ["black", "currentColor", "#777", "red"] {
            let picture = try await picture(of: lines(color))
            XCTAssertEqual(picture.color((0.05, 0.05)), Self.white, color)
            XCTAssertNotEqual(picture.color((0.5, 0.5)), Self.white, color)
        }
        for (color, shown) in [("white", Self.white), ("yellow", [255, 255, 0]), ("cyan", [0, 255, 255])] {
            let picture = try await picture(of: lines(color))
            XCTAssertEqual(picture.color((0.05, 0.05)), Self.black, color)
            XCTAssertEqual(picture.color((0.5, 0.5)), shown, color)
        }
        // About a fifth of a pixel wide, so it is light gray at best.
        let picture = try await picture(of: lines("black", width: 0.01))
        XCTAssertEqual(picture.color((0.05, 0.05)), Self.white)
        // A pale picture that covers everything keeps its edges.
        let full = Data(##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 300 100"><rect width="300" height="100" fill="#ffa500"/></svg>"##.utf8)
        let covered = try await self.picture(of: full)
        for x in [0, 0.5, 0.99999] {
            for y in [0, 0.5, 0.99999] {
                for (part, expected) in zip(covered.color((x, y)), [255, 165, 0]) { XCTAssertEqual(part, expected, accuracy: 3, "\(x) \(y)") }
            }
        }
    }

    /// What drawing programs write, which macOS' own SVG images leave out.
    func testDrawsStyledTextArrowsAndEmbeddedPages() async throws {
        let picture = try await picture(of: Data("""
            <svg xmlns="http://www.w3.org/2000/svg" width="400" height="200">
            <defs><marker id="arrow" viewBox="0 0 10 10" refX="10" refY="5" markerWidth="10" markerHeight="10" orient="auto-start-reverse">
            <path d="M0 0 L10 5 L0 10 z" fill="green"/></marker>
            <style>.dimension { stroke: black; stroke-width: 4; marker-start: url(#arrow); marker-end: url(#arrow) } .size { font: 100px Helvetica }</style></defs>
            <path class="dimension" d="M20 180H380"/><text class="size" x="10" y="100">H</text>
            <foreignObject x="200" y="20" width="200" height="100"><div xmlns="http://www.w3.org/1999/xhtml" style="background: blue; height: 100px"></div></foreignObject>
            </svg>
            """.utf8))
        func color(_ x: Double, _ y: Double) -> [Int] { picture.color((x / 400, y / 200)) }
        XCTAssertEqual(color(48, 190), Self.green, "The arrow at the start is 40 units long and as wide.")
        XCTAssertEqual(color(352, 190), Self.green)
        XCTAssertEqual(color(200, 180), Self.black)
        XCTAssertEqual(color(300, 70), Self.blue)
        // The stems of a 100 unit high Helvetica H, and nothing between them above its bar.
        let row = stride(from: 10.0, to: 90, by: 0.5).map { color($0, 40)[0] < 128 }
        XCTAssertEqual(zip(row, row.dropFirst()).filter { $0 != $1 }.count, 4)
        XCTAssertEqual(color(46, 40), Self.white)
        XCTAssertEqual(color(46, 63), Self.black)
    }

    func testACompressedSVGIsDrawn() async throws {
        // gzip -9 of <svg xmlns="http://www.w3.org/2000/svg" width="2" height="1"><rect width="2" height="1" fill="red"/></svg>
        let compressed = try XCTUnwrap(Data(base64Encoded: Self.compressed))
        let attachment = try await attachment(compressed, name: "Drawing.svgz")
        XCTAssertEqual(attachment.name, "Drawing.png")
        XCTAssertEqual(try Picture(attachment).color((0.5, 0.5)), Self.red)
    }

    // MARK: Hostile files

    /// The files and the server count what reads them, as nothing may.
    func testDrawingLoadsNothingAndRunsNoScript() async throws {
        let server = try Listener()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-svg-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = await MainActor.run { try? ImageAttachmentTestImage.png(.red) }
        try XCTUnwrap(image).write(to: directory.appendingPathComponent("red.png"))
        let web = "http://127.0.0.1:\(server.port)/", local = directory.absoluteString
        for size in [#"width="100" height="60""#, ""] {
            let svg = """
                <?xml-stylesheet type="text/css" href="\(web)a.css"?>
                <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" \(size) onload="document.documentElement.innerHTML = ''">
                <style>@import url("\(web)b.css"); @font-face { font-family: F; src: url("\(web)f.woff") } text { font-family: F }
                .styled { fill: url("\(web)c.svg#p"); mask: url("\(web)d.svg#m"); filter: url("\(web)e.svg#f") }</style>
                <rect width="100" height="60" fill="green"/><text y="50" fill="green">text</text><rect class="styled" width="1" height="1"/>
                <image href="\(web)g.png" width="100" height="50"/><image xlink:href="\(web)h.svg" width="100" height="50"/>
                <image href="\(local)red.png" width="100" height="50"/><image href="red.png" width="100" height="50"/>
                <use href="\(web)i.svg#r"/>
                <script>document.documentElement.innerHTML = '<rect width="100" height="60" fill="red"/>'; new Image().src = '\(web)j.png'</script>
                <script href="\(web)k.js"/>
                <foreignObject width="1" height="1"><div xmlns="http://www.w3.org/1999/xhtml"><link rel="stylesheet" href="\(web)l.css"/>
                <link rel="preconnect" href="\(web)"/><link rel="preload" as="image" href="\(web)m.png"/>
                <meta http-equiv="refresh" content="0;url=\(web)n"/><img src="\(web)o.png"/><img src="\(local)red.png"/>
                <iframe src="\(web)p"/><object data="\(web)q"/><video src="\(web)r.mp4" poster="\(web)s.png"/></div></foreignObject>
                </svg>
                """
            let picture = try await picture(of: Data(svg.utf8))
            for x in [0.3, 0.5, 0.9] { for y in [0.3, 0.5, 0.9] { XCTAssertEqual(picture.color((x, y)), Self.green, "\(size) \(x) \(y)") } }
        }
        // The kernel keeps connections nobody has accepted yet, and takes a moment to
        // queue one. The test's own, made after anything the drawing sent, shows when
        // the server has counted all of it.
        try await Task.sleep(for: .milliseconds(300))
        let own = server.connect()
        var reached: [UInt16] = []
        let deadline = ContinuousClock.now + .seconds(5)
        while !reached.contains(own), ContinuousClock.now < deadline {
            reached += server.connections()
            if !reached.contains(own) { try await Task.sleep(for: .milliseconds(10)) }
        }
        XCTAssertTrue(reached.contains(own), "The server must count what reaches it.")
        XCTAssertEqual(reached.filter { $0 != own }, [], "The drawing must reach nothing.")
    }

    func testCraftedSVGsFailSoonWithTheReason() async throws {
        let open = #"<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">"#, square = #"<rect id="a0" width="50" height="50"/>"#
        let repeated = (1...30).map { level in "<g id=\"a\(level)\">" + String(repeating: "<use href=\"#a\(level - 1)\"/>", count: 10) + "</g>" }.joined()
        let entities = (1...12).map { level in "<!ENTITY e\(level) \"" + String(repeating: "&e\(level - 1);", count: 10) + "\">" }.joined()
        let depth = 100_000
        let damaged = "The SVG could not be drawn. It is damaged or not an SVG drawing.", nothing = "The SVG shows nothing. Files it links to are not loaded."
        let cases: [(String, String, String)] = [
            ("repeats", open + "<defs>" + square + repeated + "</defs><use href=\"#a30\"/></svg>",
             "The SVG is too complex to draw. Attach it as a PNG image instead."),
            ("entities", "<!DOCTYPE svg [<!ENTITY e0 \"lol\">\(entities)]>" + open + "<text>&e12;</text></svg>", damaged),
            ("depth", open + String(repeating: "<g>", count: depth) + square + String(repeating: "</g>", count: depth) + "</svg>", damaged),
            ("a circle of repeats", open + "<g id=\"a\"><use href=\"#b\"/></g><g id=\"b\"><use href=\"#a\"/></g></svg>", nothing),
            ("an end too early", open + square, damaged),
            ("no SVG", "<html><body>Not found</body></html>", damaged),
            ("nothing", open + "</svg>", nothing),
            ("only a linked picture", open + #"<image href="https://example.invalid/a.png" width="100" height="100"/></svg>"#, nothing)
        ]
        // WebKit starts slowly the first time.
        _ = try await picture(of: Data((open + square + "</svg>").utf8))
        for (name, svg, reason) in cases {
            let start = ContinuousClock.now
            do {
                _ = try await attempt(Data(svg.utf8))
                XCTFail("Drew \(name).")
            } catch { XCTAssertEqual(error.localizedDescription, reason, name) }
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(8), "\(name) must not take until the time limit.")
        }
    }

    /// Each mask is used ten times by the next one, so drawing takes 10¹¹ masks.
    @MainActor
    func testAnEndlessDrawingLeavesLADResponsiveAndIsGivenUp() async throws {
        let masks = (1..<12).map { level in
            "<mask id=\"m\(level)\">" + (0..<10).map { "<rect x=\"\($0)\" width=\"100\" height=\"100\" fill=\"white\" mask=\"url(#m\(level - 1))\"/>" }.joined() + "</mask>"
        }.joined()
        let svg = Data(("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"100\" height=\"100\"><mask id=\"m0\"><rect width=\"50\" height=\"50\" fill=\"white\"/></mask>"
            + masks + "<rect width=\"100\" height=\"100\" mask=\"url(#m11)\"/></svg>").utf8)
        _ = try await picture(of: Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="1" height="1"><rect width="1" height="1"/></svg>"#.utf8))

        let drawing = Task.detached { try SVGPicture.draw(svg, timeLimit: 3) }
        let start = ContinuousClock.now
        let watch = Task {
            var longest = Duration.zero, last = start
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
                longest = max(longest, ContinuousClock.now - last)
                last = ContinuousClock.now
            }
            return longest
        }
        do {
            _ = try await drawing.value
            XCTFail("This drawing can't end.")
        } catch { XCTAssertEqual(error.localizedDescription, "The SVG is too complex to draw. Attach it as a PNG image instead.") }
        watch.cancel()
        let longest = await watch.value
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .seconds(3))
        XCTAssertLessThan(longest, .seconds(1.5), "The main thread must not wait for the drawing.")

        let next = try await picture(of: Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="1" height="1"><rect width="1" height="1" fill="red"/></svg>"#.utf8))
        XCTAssertEqual(next.color((0.5, 0.5)), Self.red, "The next one is drawn as usual.")
    }

    // MARK: Helpers

    private static let compressed = "H4sIAAAAAAACA23MSw6AIAwA0as0PYBF3BngMoKUBD+Bxnp8de96Xsb1K8O91b17ZJFzJlLVQafhaJmsMYZegaAlCnu0CJxKZvE4YnAtLfKbYC21emwpIgX3LcID5SM+KmoAAAA="

    private func attachment(_ data: Data, name: String = "Drawing.svg",
                            file: StaticString = #filePath, line: UInt = #line) async throws -> SourceAttachment {
        try await reportingError(file: file, line: line) { try await attempt(data, name: name) }
    }

    /// For a file that may be refused, as the test expects.
    private func attempt(_ data: Data, name: String = "Drawing.svg") async throws -> SourceAttachment {
        try await Task.detached { try SourceImport.imageAttachment(data: data, name: name) }.value
    }

    private func picture(of svg: Data, file: StaticString = #filePath, line: UInt = #line) async throws -> Picture {
        try Picture(await attachment(svg, file: file, line: line))
    }
}

/// Records why the body failed, then throws on. XCTest can report an error
/// thrown out of a test after WebKit drew as an unrelated SwiftUI one
/// ("InvalidTransition"), which hides why a drawing failed.
func reportingError<Value>(isolation: isolated (any Actor)? = #isolation, file: StaticString = #filePath, line: UInt = #line,
                           _ body: () async throws -> Value) async throws -> Value {
    do {
        return try await body()
    } catch {
        XCTFail(error.localizedDescription, file: file, line: line)
        throw error
    }
}

/// The pixels of an attached image.
struct Picture {
    let width: Int
    let height: Int
    private let pixels: [UInt8]

    init(_ attachment: SourceAttachment) throws {
        XCTAssertEqual(attachment.fileExtension, "png")
        let image = try XCTUnwrap(try XCTUnwrap(NSBitmapImageRep(data: attachment.data)).cgImage)
        (width, height) = (image.width, image.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            try XCTUnwrap(CGContext(data: bytes.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                    bytesPerRow: image.width * 4, space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                .draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        self.pixels = pixels
    }

    /// At a place given in parts of the width and height, from the top left.
    func color(_ place: (Double, Double)) -> [Int] {
        let start = (Int(place.1 * Double(height)) * width + Int(place.0 * Double(width))) * 4
        XCTAssertEqual(pixels[start + 3], 255, "The picture must be opaque.")
        return pixels[start..<start + 3].map(Int.init)
    }
}

/// A port of this Mac that tells which connections reached it.
private final class Listener {
    let port: UInt16
    private let descriptor: Int32

    init() throws {
        descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let descriptor = descriptor
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && listen(descriptor, 64) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        port = UInt16(bigEndian: address.sin_port)
        guard bound, fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else { throw POSIXError(.EADDRNOTAVAIL) }
    }

    deinit { close(descriptor) }

    /// The ports of those that reached it since it was last asked.
    func connections() -> [UInt16] {
        var ports: [UInt16] = []
        while true {
            var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let connection = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(descriptor, $0, &length) }
            }
            guard connection >= 0 else { return ports }
            close(connection)
            ports.append(UInt16(bigEndian: address.sin_port))
        }
    }

    /// Connects to it, and returns the port the connection came from.
    func connect() -> UInt16 {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = port.bigEndian
        let client = socket(AF_INET, SOCK_STREAM, 0)
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var own = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &own) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(client, $0, &length) } }
        close(client)
        return UInt16(bigEndian: own.sin_port)
    }
}
