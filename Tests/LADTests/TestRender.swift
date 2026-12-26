import AppKit
import XCTest

/// Images tests draw, for a person to review. They are written only with
/// `LAD_RENDER_DIR` set, to that folder.
enum TestRender {
    static func write(_ image: NSBitmapImageRep, named name: String) throws {
        guard folder != nil else { return }
        try write(try XCTUnwrap(image.representation(using: .png, properties: [:])), named: name)
    }

    static func write(_ png: Data, named name: String) throws {
        guard let folder else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try png.write(to: folder.appendingPathComponent("\(name).png"))
    }

    private static let folder = ProcessInfo.processInfo.environment["LAD_RENDER_DIR"].map {
        URL(fileURLWithPath: $0, isDirectory: true)
    }
}
