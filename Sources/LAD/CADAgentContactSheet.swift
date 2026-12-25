import AppKit
import CoreText
import ImageIO

/// One image of a staged demonstration's steps: each step's arrived frame,
/// in order, labelled with its step index and caption.
enum CADAgentContactSheet {
    /// Frame size for `count` steps, keeping the sheet within the renderer's
    /// largest image side.
    static func tileSize(count: Int) -> (width: Int, height: Int) {
        let width = count <= 1 ? 768 : count <= 4 ? 512 : count <= 16 ? 384 : 256
        return (width, width * 3 / 4)
    }

    static func columns(count: Int) -> Int { max(1, Int(Double(max(count, 1)).squareRoot().rounded(.up))) }

    /// Height of the label strip under each frame, in pixels.
    static let labelHeight = 24

    /// Composes PNG frames into a grid with a label strip under each.
    static func compose(_ frames: [(png: Data, label: String)], tileWidth: Int, tileHeight: Int) throws -> Data {
        guard !frames.isEmpty else { throw LADError.message("A contact sheet needs at least one frame.") }
        let columns = columns(count: frames.count)
        let rows = (frames.count + columns - 1) / columns
        let cellHeight = tileHeight + labelHeight
        let width = columns * tileWidth, height = rows * cellHeight
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        else { throw LADError.message("LAD could not compose the demonstration's frames.") }
        context.setFillColor(CGColor(srgbRed: 0.10, green: 0.11, blue: 0.12, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.92, alpha: 1)
        ]
        let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
        for (index, frame) in frames.enumerated() {
            try Task.checkCancellation()
            guard let source = CGImageSourceCreateWithData(frame.png as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw LADError.message("LAD could not read a demonstration frame.")
            }
            let column = index % columns, row = index / columns
            // Rows run top to bottom in a context whose origin is bottom-left.
            let top = height - row * cellHeight
            let origin = CGPoint(x: column * tileWidth, y: top - tileHeight)
            context.draw(image, in: CGRect(origin: origin, size: CGSize(width: tileWidth, height: tileHeight)))
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: frame.label, attributes: attributes))
            let fitted = CTLineCreateTruncatedLine(line, Double(tileWidth - 16), .end, ellipsis) ?? line
            context.textPosition = CGPoint(x: origin.x + 8, y: origin.y - CGFloat(labelHeight) + 8)
            CTLineDraw(fitted, context)
            // A hairline separates neighbouring frames.
            context.setStrokeColor(CGColor(gray: 0.3, alpha: 1))
            context.setLineWidth(1)
            context.stroke(CGRect(x: origin.x + 0.5, y: origin.y - CGFloat(labelHeight) + 0.5,
                                  width: CGFloat(tileWidth) - 1, height: CGFloat(cellHeight) - 1))
        }
        guard let sheet = context.makeImage() else { throw LADError.message("LAD could not compose the demonstration's frames.") }
        return try CADAgentRenderer.encodePNG(sheet)
    }
}
