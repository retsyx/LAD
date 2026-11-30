import AppKit
import SwiftUI

let root = URL(fileURLWithPath: CommandLine.arguments[1])

// The LAD logo: the cube.transparent.fill symbol at light weight in the
// Palette.accent gold. Keep one rendered logo for every Finder icon variant.
let gold = NSColor(srgbRed: 0.96, green: 0.70, blue: 0.36, alpha: 1)
guard let symbol = NSImage(systemSymbolName: "cube.transparent.fill", accessibilityDescription: "LAD")?
    .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 25, weight: .light)) else {
    fatalError("Could not load the LAD logo symbol")
}
let canvas = NSRect(x: 0, y: 0, width: 1024, height: 1024)
let logo = NSImage(size: canvas.size)
logo.lockFocus()
let scale = 880 / max(symbol.size.width, symbol.size.height)
let size = NSSize(width: symbol.size.width * scale, height: symbol.size.height * scale)
symbol.draw(in: NSRect(x: (1024 - size.width) / 2, y: (1024 - size.height) / 2,
                       width: size.width, height: size.height))
gold.setFill()
canvas.fill(using: .sourceIn)
logo.unlockFocus()

func writeIcon(named name: String, draw: () -> Void) throws {
    let iconset = root.appendingPathComponent("\(name).iconset")
    try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
    let image = NSImage(size: canvas.size)
    image.lockFocus()
    draw()
    image.unlockFocus()
    for size in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let px = size * scale
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                                          bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                          isPlanar: false, colorSpaceName: .deviceRGB,
                                          bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            NSGraphicsContext.current?.imageInterpolation = .high
            image.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
            NSGraphicsContext.restoreGraphicsState()
            let suffix = scale == 2 ? "@2x" : ""
            try bitmap.representation(using: .png, properties: [:])!
                .write(to: iconset.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
        }
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    process.arguments = ["-c", "icns", iconset.path, "-o", root.appendingPathComponent("\(name).icns").path]
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { exit(1) }
}

// The application icon fills the macOS app icon grid with a graphite rounded
// square, so the system shows it as drawn rather than in a gray backdrop.
let appIconShape = NSBezierPath(cgPath: RoundedRectangle(cornerRadius: 185.4, style: .continuous)
    .path(in: CGRect(x: 100, y: 100, width: 824, height: 824)).cgPath)
let graphite = NSGradient(starting: NSColor(srgbRed: 0.086, green: 0.090, blue: 0.102, alpha: 1),
                          ending: NSColor(srgbRed: 0.204, green: 0.212, blue: 0.235, alpha: 1))!
try writeIcon(named: "LAD") {
    graphite.draw(in: appIconShape, angle: 90)
    let side = canvas.width * 500 / 880
    logo.draw(in: NSRect(x: (canvas.width - side) / 2, y: (canvas.height - side) / 2, width: side, height: side))
}
// Design files use the bare logo.
try writeIcon(named: "LADDocument") { logo.draw(in: canvas) }

guard let folder = NSImage(named: NSImage.folderName) else { fatalError("Could not load the system folder icon") }
try writeIcon(named: "LADFolder") {
    folder.draw(in: canvas)
    logo.draw(in: NSRect(x: 252, y: 156, width: 520, height: 520))
}
