import CoreGraphics
import Foundation

/// A canvas stores straight-alpha sRGB bytes in row order. Each display list gets
/// an immutable image, even when a later script overwrites part of the canvas.
package final class CanvasBitmap {
    private let width: Int
    private let height: Int
    private var pixels = Data()
    private var snapshot: CGImage?

    package var byteCount: Int { pixels.count }

    package init?(width: Int, height: Int, availableBytes: Int = .max) {
        // Match the maximum texture dimension accepted by the renderers.
        let sides = 1...DecodedImage.maximumTextureDimension
        guard sides.contains(width), sides.contains(height),
            width * height <= availableBytes / 4
        else { return nil }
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
        }
        return true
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
            bitmapInfo: CGBitmapInfo(
                rawValue: CGImageAlphaInfo.last.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
        return snapshot
    }
}
