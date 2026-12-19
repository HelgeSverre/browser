import CoreGraphics
import Foundation
import ImageIO

package struct CanvasClipPath {
    package let path: CGPath
    package let evenOdd: Bool

    package init(path: CGPath, evenOdd: Bool) {
        self.path = path
        self.evenOdd = evenOdd
    }
}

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

    private func withCanvasContext(
        clips: [CanvasClipPath],
        alpha: Double = 1,
        blendMode: CGBlendMode = .normal,
        _ body: (CGContext) -> Void
    ) -> Bool {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return false }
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
            // Top-left Y-down coordinate space matching HTML Canvas 2D.
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            for clip in clips {
                context.addPath(clip.path)
                context.clip(using: clip.evenOdd ? .evenOdd : .winding)
            }
            context.setAlpha(CGFloat(alpha))
            context.setBlendMode(blendMode)
            body(context)
            return true
        }
    }

    package func clearRect(
        _ rect: CGRect,
        transform: CGAffineTransform,
        clips: [CanvasClipPath]
    ) -> Bool {
        guard !rect.isEmpty else { return false }
        if pixels.isEmpty { return false }
        return withCanvasContext(clips: clips, alpha: 1, blendMode: .clear) { context in
            context.concatenate(transform)
            context.fill(rect)
        }
    }

    package func fillPath(
        _ path: CGPath,
        evenOdd: Bool,
        color: SIMD4<Float>,
        alpha: Double,
        blendMode: CGBlendMode,
        clips: [CanvasClipPath]
    ) -> Bool {
        withCanvasContext(clips: clips, alpha: alpha, blendMode: blendMode) { context in
            context.setFillColor(
                red: CGFloat(color.x),
                green: CGFloat(color.y),
                blue: CGFloat(color.z),
                alpha: CGFloat(color.w)
            )
            context.addPath(path)
            context.fillPath(using: evenOdd ? .evenOdd : .winding)
        }
    }

    package func strokePath(
        _ path: CGPath,
        transform: CGAffineTransform,
        color: SIMD4<Float>,
        lineWidth: Double,
        lineCap: CGLineCap,
        lineJoin: CGLineJoin,
        miterLimit: Double,
        alpha: Double,
        blendMode: CGBlendMode,
        clips: [CanvasClipPath]
    ) -> Bool {
        withCanvasContext(clips: clips, alpha: alpha, blendMode: blendMode) { context in
            context.setStrokeColor(
                red: CGFloat(color.x),
                green: CGFloat(color.y),
                blue: CGFloat(color.z),
                alpha: CGFloat(color.w)
            )
            context.setLineWidth(CGFloat(lineWidth))
            context.setLineCap(lineCap)
            context.setLineJoin(lineJoin)
            context.setMiterLimit(CGFloat(miterLimit))
            let determinant = transform.a * transform.d - transform.b * transform.c
            if determinant != 0 && determinant.isFinite {
                var inverse = transform.inverted()
                if let localPath = path.copy(using: &inverse) {
                    context.concatenate(transform)
                    context.addPath(localPath)
                    context.strokePath()
                    return
                }
            }
            context.addPath(path)
            context.strokePath()
        }
    }

    package func draw(
        _ image: CGImage,
        in destination: CGRect,
        clippedTo clip: CGRect,
        transform: CGAffineTransform = .identity,
        clips: [CanvasClipPath] = [],
        alpha: Double = 1,
        blendMode: CGBlendMode = .normal,
        smoothing: Bool = true
    ) -> Bool {
        withCanvasContext(clips: clips, alpha: alpha, blendMode: blendMode) { context in
            context.interpolationQuality = smoothing ? .default : .none
            context.concatenate(transform)
            context.clip(to: clip)
            // Core Graphics draws images upright in local user space; unflip around destination.
            context.translateBy(x: 0, y: destination.minY + destination.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: destination)
        }
    }

    package func encoded(mimeType: String, quality: Double?) -> (mimeType: String, data: Data)? {
        let normalized = mimeType.lowercased()
        let actualMime: String
        let uti: String
        switch normalized {
        case "image/jpeg":
            actualMime = "image/jpeg"
            uti = "public.jpeg"
        case "image/webp":
            actualMime = "image/webp"
            uti = "org.webmproject.webp"
        default:
            actualMime = "image/png"
            uti = "public.png"
        }
        guard let cgImage = makeImage(includingBlank: true) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, uti as CFString, 1, nil) else {
            // Fall back to PNG if the requested encoder (e.g. WebP) is unavailable.
            guard actualMime != "image/png",
                let fallback = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(fallback, cgImage, nil)
            guard CGImageDestinationFinalize(fallback) else { return nil }
            return ("image/png", data as Data)
        }
        var properties: [CFString: Any]?
        if let quality, (0...1).contains(quality), actualMime == "image/jpeg" || actualMime == "image/webp" {
            properties = [kCGImageDestinationLossyCompressionQuality: quality]
        }
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary?)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (actualMime, data as Data)
    }

    package var image: CGImage? {
        if let snapshot { return snapshot }
        guard !pixels.isEmpty else { return nil }
        snapshot = makeImage(includingBlank: false)
        return snapshot
    }

    private func makeImage(includingBlank: Bool) -> CGImage? {
        let data = pixels.isEmpty && includingBlank ? Data(count: width * height * 4) : pixels
        guard !data.isEmpty, let space = CGColorSpace(name: CGColorSpace.sRGB),
            let provider = CGDataProvider(data: data as CFData)
        else { return nil }
        return CGImage(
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
    }
}
