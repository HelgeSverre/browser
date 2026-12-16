import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Draws the app icon, a block letter B, and writes Tools/AppIcon.icns.
// Run after changing the design: swift Tools/Icon.swift

func gray(_ white: CGFloat, _ alpha: CGFloat = 1) -> CGColor { CGColor(gray: white, alpha: alpha) }
let letter = ["11110", "10001", "10001", "11110", "10001", "10001", "11110"]
let yellow = CGColor(srgbRed: 1, green: 0.8, blue: 0, alpha: 1)

func draw(_ pixels: Int) -> CGImage {
    let context = CGContext(
        data: nil,
        width: pixels,
        height: pixels,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    // All geometry uses the 1024-point macOS icon grid: an 824-point body with 100-point margins.
    let scale = CGFloat(pixels) / 1024
    context.scaleBy(x: scale, y: scale)
    let shape = CGPath(
        roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
        cornerWidth: 185,
        cornerHeight: 185,
        transform: nil
    )
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 20 * scale, color: gray(0, 0.3))
    context.addPath(shape)
    context.setFillColor(gray(0.04))
    context.fillPath()
    context.restoreGState()
    context.addPath(shape)
    context.clip()
    context.drawLinearGradient(
        CGGradient(colorsSpace: nil, colors: [gray(1, 0.12), gray(1, 0)] as CFArray, locations: [0, 1])!,
        start: CGPoint(x: 512, y: 924),
        end: CGPoint(x: 512, y: 512),
        options: []
    )

    context.setFillColor(yellow)
    for (row, bits) in letter.enumerated() {
        for (column, bit) in bits.enumerated() where bit == "1" {
            context.fill(CGRect(x: 356 + column * 64, y: 676 - row * 64, width: 56, height: 56))
        }
    }
    return context.makeImage()!
}

func write(_ image: CGImage, to url: URL) {
    let destination = CGImageDestinationCreateWithURL(
        url as CFURL,
        UTType.png.identifier as CFString,
        1,
        nil
    )!
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { fatalError("Cannot write \(url.path)") }
}

let files = FileManager.default
let tools = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let iconset = files.temporaryDirectory.appending(path: "\(UUID()).iconset")
try files.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? files.removeItem(at: iconset) }
for points in [16, 32, 128, 256, 512] {
    write(draw(points), to: iconset.appending(path: "icon_\(points)x\(points).png"))
    write(draw(points * 2), to: iconset.appending(path: "icon_\(points)x\(points)@2x.png"))
}
let convert = Process()
convert.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
convert.arguments = [
    "--convert", "icns", "--output", tools.appending(path: "AppIcon.icns").path, iconset.path,
]
try convert.run()
convert.waitUntilExit()
exit(convert.terminationStatus)
