import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import LAD

// The exact bytes of images that LAD keeps in files.
extension ProjectActivityEvent {
    var imageData: Data? { try? image?.data() }
}

extension ProjectActivityImageReference {
    var data: Data? { try? image.data() }
}

enum ImageAttachmentTestImage {
    /// A HEIC photo as a turned phone saves it: 64 x 32 pixels, red on the left
    /// and blue on the right, to be shown turned a quarter clockwise, so red is
    /// above blue. Saved here because not every Mac can encode HEIC.
    static let rotatedHEIC = Data(base64Encoded:
        "AAAAJGZ0eXBoZWljAAAAAG1pZjFNaVBybWlhZk1pSEJoZWljAAABhm1ldGEAAAAAAAAAIWhkbHIAAAAAAAAAAHBpY3QAAAAAAAAAAAAAAAAAAAAAJGRp" +
        "bmYAAAAcZHJlZgAAAAAAAAABAAAADHVybCAAAAABAAAADnBpdG0AAAAAAAEAAAAjaWluZgAAAAAAAQAAABVpbmZlAgAAAAABAABodmMxAAAAAOZpcHJw" +
        "AAAAxWlwY28AAAATY29scm5jbHgAAgACAAaAAAAADGNsbGkAywBAAAAAFGlzcGUAAAAAAAAAQAAAACAAAAAJaXJvdAMAAAAQcGl4aQAAAAADCAgIAAAA" +
        "cWh2Y0MBA3AAAACwAAAAAAAe8AD8/fj4AAALA6AAAQAXQAEMAf//A3AAAAMAsAAAAwAAAwAecCShAAEAI0IBAQNwAAADALAAAAMAAAMAHqAUIEHBjCOI" +
        "e5FlU3AgIGAIogABAAlEAcBjyyERTZAAAAAZaXBtYQAAAAAAAAABAAEGgQIDBYaEAAAAHmlsb2MAAAAARAAAAQABAAAAAQAAAboAAABWAAAAAW1kYXQA" +
        "AAAAAAAAZgAAAFIoAa+jUfeF9P/8Fln/6vrv/hqRiz/9aBkX7unV/wms5//+GFZf8AEW14H+8d/QLloAP/xK/6H6UnXGtjtVI9oWcO7d0WWebl2ovcwA" +
        "nyjjvEj/")!

    @MainActor
    static func png(_ color: NSColor, width: Int = 32, height: Int = 24) throws -> Data {
        let rgb = try XCTUnwrap(color.usingColorSpace(.sRGB))
        func byte(_ component: CGFloat) -> UInt8 { UInt8((min(1, max(0, component)) * 255).rounded()) }
        let rgba = [byte(rgb.redComponent), byte(rgb.greenComponent), byte(rgb.blueComponent), byte(rgb.alphaComponent)]
        let bytes = Data(Array(repeating: rgba, count: width * height).flatMap { $0 })
        let provider = try XCTUnwrap(CGDataProvider(data: bytes as CFData))
        let image = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
