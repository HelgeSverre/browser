import CoreGraphics
import Foundation

/// A canvas stores premultiplied sRGB bytes in row order. Each display list gets
/// an immutable image, even when a later script overwrites part of the canvas.
package final class CanvasBitmap {
    private static let format = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    )
    private let width: Int
    private let height: Int
    private var pixels = Data()
    private var snapshot: CGImage?

    package init?(width: Int, height: Int) {
        // Match the maximum texture dimension accepted by the renderers.
        let sides = 1...DecodedImage.maximumTextureDimension
        guard sides.contains(width), sides.contains(height) else { return nil }
        self.width = width
        self.height = height
    }

    /// The dirty rectangle is in source coordinates. Clipping to the destination
    /// must preserve the source stride and the origin of the original image.
    package func replace(
        _ source: [UInt8],
        width sourceWidth: Int,
        height sourceHeight: Int,
        at destination: CGPoint,
        dirty: CGRect
    ) -> Bool {
        guard sourceWidth > 0, sourceHeight > 0, sourceWidth <= source.count / 4 / sourceHeight else {
            return false
        }
        let sourceRect = CGRect(x: 0, y: 0, width: sourceWidth, height: sourceHeight)
        let targetRect = CGRect(
            x: -destination.x,
            y: -destination.y,
            width: CGFloat(width),
            height: CGFloat(height)
        )
        let area = dirty.standardized.intersection(sourceRect).intersection(targetRect)
        guard !area.isEmpty else { return false }
        if pixels.isEmpty { pixels = Data(count: width * height * 4) }
        snapshot = nil
        let count = Int(area.width) * 4
        for row in Int(area.minY)..<Int(area.maxY) {
            let start = (row * sourceWidth + Int(area.minX)) * 4
            let target = ((row + Int(destination.y)) * width + Int(area.minX + destination.x)) * 4
            pixels.replaceSubrange(target..<(target + count), with: source[start..<(start + count)])
            for offset in stride(from: target, to: target + count, by: 4) {
                let alpha = Int(pixels[offset + 3])
                if alpha == 255 { continue }
                for i in offset..<(offset + 3) {
                    pixels[i] = UInt8((Int(pixels[i]) * alpha + 127) / 255)
                }
            }
        }
        return true
    }

    /// Copy only overlapping rows. The caller provides transparent black for
    /// out-of-bounds samples. ImageData exposes straight-alpha components.
    package func read(x: Int, y: Int, width: Int, height: Int, into bytes: inout [UInt8]) {
        let left = max(0, x)
        let right = min(self.width, x + width)
        let top = max(0, y)
        let bottom = min(self.height, y + height)
        guard left < right, top < bottom, !pixels.isEmpty else { return }
        let count = (right - left) * 4
        for row in top..<bottom {
            let source = (row * self.width + left) * 4
            let start = ((row - y) * width + left - x) * 4
            bytes.replaceSubrange(start..<(start + count), with: pixels[source..<(source + count)])
            for offset in stride(from: start, to: start + count, by: 4) {
                let alpha = Int(bytes[offset + 3])
                if alpha == 255 || alpha == 0 { continue }
                for i in offset..<(offset + 3) {
                    bytes[i] = UInt8(clamping: (Int(bytes[i]) * 255 + alpha / 2) / alpha)
                }
            }
        }
    }

    package func draw(_ image: CGImage, in destination: CGRect, clippedTo clip: CGRect) -> Bool {
        guard clip.intersects(CGRect(x: 0, y: 0, width: width, height: height)),
            let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return false }
        if pixels.isEmpty { pixels = Data(count: width * height * 4) }
        snapshot = nil
        return pixels.withUnsafeMutableBytes { bytes in
            guard
                let context = CGContext(
                    data: bytes.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: space,
                    bitmapInfo: Self.format.rawValue
                )
            else { return false }
            // Core Graphics draws an upright image from the lower left.
            func flipped(_ rect: CGRect) -> CGRect {
                CGRect(x: rect.minX, y: CGFloat(height) - rect.maxY, width: rect.width, height: rect.height)
            }
            context.clip(to: flipped(clip))
            context.draw(image, in: flipped(destination))
            return true
        }
    }

    package var image: CGImage? {
        if let snapshot { return snapshot }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let provider = CGDataProvider(data: pixels as CFData)
        else { return nil }
        snapshot = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: Self.format,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
        return snapshot
    }
}
