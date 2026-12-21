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

package enum CanvasPatternRepetition {
    case repeatBoth
    case repeatX
    case repeatY
    case noRepeat
}

package struct CanvasPatternFill {
    package let image: CGImage
    package let repetition: CanvasPatternRepetition
    package let transform: CGAffineTransform

    package init(image: CGImage, repetition: CanvasPatternRepetition, transform: CGAffineTransform) {
        self.image = image
        self.repetition = repetition
        self.transform = transform
    }
}

package struct CanvasGradientPaint {
    package enum Shape {
        case linear(start: CGPoint, end: CGPoint)
        case radial(start: CGPoint, startRadius: CGFloat, end: CGPoint, endRadius: CGFloat)
    }

    private let shape: Shape
    private let gradient: CGGradient?

    /// Stops are in paint order and expressed in unpremultiplied sRGB.
    package init(shape: Shape, stops: [(offset: Double, color: SIMD4<Float>)]) {
        self.shape = shape
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), !stops.isEmpty else {
            gradient = nil
            return
        }
        var components: [CGFloat] = []
        var locations: [CGFloat] = []
        for (offset, color) in stops {
            components.append(contentsOf: [
                CGFloat(color.x), CGFloat(color.y), CGFloat(color.z), CGFloat(color.w),
            ])
            locations.append(CGFloat(offset))
        }
        if stops.count == 1 {
            components += components
            locations = [0, 1]
        }
        gradient = CGGradient(
            colorSpace: space,
            colorComponents: components,
            locations: locations,
            count: locations.count
        )
    }

    fileprivate func draw(in context: CGContext, transform: CGAffineTransform) {
        guard let gradient else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.concatenate(transform)
        let extend: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        switch shape {
        case .linear(let start, let end):
            guard start != end else { return }
            context.drawLinearGradient(gradient, start: start, end: end, options: extend)
        case .radial(let start, let startRadius, let end, let endRadius):
            guard start != end || startRadius != endRadius else { return }
            context.drawRadialGradient(
                gradient,
                startCenter: start,
                startRadius: startRadius,
                endCenter: end,
                endRadius: endRadius,
                options: extend
            )
        }
    }
}

package enum CanvasPaint {
    case color(SIMD4<Float>)
    case pattern(CanvasPatternFill)
    case gradient(CanvasGradientPaint)
}

/// Stroke geometry shared by canvas drawing and path hit testing.
///
/// Canvas paths retain the transform that was current when their commands were
/// added. Reversing the operation before stroking preserves the current
/// transform's effect on line widths, dashes, joins, and caps.
package struct CanvasStroke {
    private let lineWidth: Double
    private let lineCap: CGLineCap
    private let lineJoin: CGLineJoin
    private let miterLimit: Double
    private let lineDash: [Double]
    private let lineDashOffset: Double

    package init(
        lineWidth: Double,
        lineCap: CGLineCap,
        lineJoin: CGLineJoin,
        miterLimit: Double,
        lineDash: [Double] = [],
        lineDashOffset: Double = 0
    ) {
        self.lineWidth = lineWidth
        self.lineCap = lineCap
        self.lineJoin = lineJoin
        self.miterLimit = miterLimit
        self.lineDash = lineDash
        self.lineDashOffset = lineDashOffset
    }

    /// A zero-length segment does not acquire a cap in HTML. Core Graphics
    /// can draw a dot for these, including inside a path with other subpaths.
    fileprivate func removingEmptySegments(from path: CGPath) -> CGPath {
        guard lineCap != .butt else { return path }
        let result = CGMutablePath()
        var hasSegment = false
        path.applyWithBlock { pointer in
            let element = pointer.pointee
            let points = element.points
            switch element.type {
            case .moveToPoint:
                result.move(to: points[0])
                hasSegment = false
                return
            case .addLineToPoint:
                guard points[0] != result.currentPoint else { return }
                result.addLine(to: points[0])
            case .addQuadCurveToPoint:
                guard points[0] != result.currentPoint || points[1] != points[0] else { return }
                result.addQuadCurve(to: points[1], control: points[0])
            case .addCurveToPoint:
                guard points[0] != result.currentPoint || points[1] != points[0] || points[2] != points[0]
                else { return }
                result.addCurve(to: points[2], control1: points[0], control2: points[1])
            case .closeSubpath:
                if hasSegment { result.closeSubpath() }
                hasSegment = false
                return
            @unknown default: return
            }
            hasSegment = true
        }
        return result
    }

    package func outline(of path: CGPath, transform: CGAffineTransform) -> CGPath {
        let path = removingEmptySegments(from: path)
        let determinant = transform.a * transform.d - transform.b * transform.c
        guard determinant != 0, determinant.isFinite else { return stroking(path) }
        // Core Graphics flattens curves at the path's own resolution when
        // measuring dashes. Keep at least bitmap precision under magnification,
        // leaving any shear and unequal axis scaling for the final transform.
        let scale = max(1, hypot(transform.a, transform.b), hypot(transform.c, transform.d))
        var forward = transform.scaledBy(x: 1 / scale, y: 1 / scale)
        var inverse = forward.inverted()
        guard let local = path.copy(using: &inverse) else { return stroking(path) }
        return stroking(local, scale: scale).copy(using: &forward) ?? stroking(path)
    }

    fileprivate func apply(to context: CGContext) {
        context.setLineWidth(CGFloat(lineWidth))
        context.setLineCap(lineCap)
        context.setLineJoin(lineJoin)
        context.setMiterLimit(CGFloat(miterLimit))
        if !lineDash.isEmpty {
            context.setLineDash(
                phase: CGFloat(lineDashOffset),
                lengths: lineDash.map { CGFloat($0) }
            )
        }
    }

    private func stroking(_ path: CGPath, scale: CGFloat = 1) -> CGPath {
        let dashed =
            lineDash.isEmpty
            ? path
            : path.copy(
                dashingWithPhase: CGFloat(lineDashOffset) * scale,
                lengths: lineDash.map { CGFloat($0) * scale }
            )
        return dashed.copy(
            strokingWithWidth: CGFloat(lineWidth) * scale,
            lineCap: lineCap,
            lineJoin: lineJoin,
            miterLimit: CGFloat(miterLimit)
        )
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
        // CGContext.clip() ignores a missing path, while clipping the
        // canvas to the empty set must suppress all subsequent painting.
        guard !clips.contains(where: { $0.path.isEmpty }),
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

    private func drawPattern(
        _ pattern: CanvasPatternFill,
        transform: CGAffineTransform,
        in context: CGContext
    ) {
        let tileW = CGFloat(pattern.image.width)
        let tileH = CGFloat(pattern.image.height)
        guard tileW > 0, tileH > 0 else { return }
        let combined = pattern.transform.concatenating(transform)
        let determinant = combined.a * combined.d - combined.b * combined.c
        guard determinant != 0 && determinant.isFinite else { return }
        context.saveGState()
        context.concatenate(combined)
        let bounds = context.boundingBoxOfClipPath
        guard !bounds.isEmpty, bounds.minX.isFinite, bounds.minY.isFinite,
            bounds.maxX.isFinite, bounds.maxY.isFinite
        else {
            context.restoreGState()
            return
        }
        let minCol: Int
        let maxCol: Int
        switch pattern.repetition {
        case .repeatBoth, .repeatX:
            minCol = Int(floor(bounds.minX / tileW))
            maxCol = Int(ceil(bounds.maxX / tileW)) - 1
        case .repeatY, .noRepeat:
            minCol = 0
            maxCol = 0
        }
        let minRow: Int
        let maxRow: Int
        switch pattern.repetition {
        case .repeatBoth, .repeatY:
            minRow = Int(floor(bounds.minY / tileH))
            maxRow = Int(ceil(bounds.maxY / tileH)) - 1
        case .repeatX, .noRepeat:
            minRow = 0
            maxRow = 0
        }
        if minCol <= maxCol, minRow <= maxRow {
            for row in minRow...maxRow {
                let y = CGFloat(row) * tileH
                for col in minCol...maxCol {
                    let x = CGFloat(col) * tileW
                    let tileRect = CGRect(x: x, y: y, width: tileW, height: tileH)
                    context.saveGState()
                    context.translateBy(x: 0, y: tileRect.minY + tileRect.maxY)
                    context.scaleBy(x: 1, y: -1)
                    context.draw(pattern.image, in: tileRect)
                    context.restoreGState()
                }
            }
        }
        context.restoreGState()
    }

    package func fillPath(
        _ path: CGPath,
        evenOdd: Bool,
        paint: CanvasPaint,
        transform: CGAffineTransform = .identity,
        alpha: Double,
        blendMode: CGBlendMode,
        clips: [CanvasClipPath]
    ) -> Bool {
        withCanvasContext(clips: clips, alpha: alpha, blendMode: blendMode) { context in
            switch paint {
            case .color(let color):
                context.setFillColor(
                    red: CGFloat(color.x),
                    green: CGFloat(color.y),
                    blue: CGFloat(color.z),
                    alpha: CGFloat(color.w)
                )
                context.addPath(path)
                context.fillPath(using: evenOdd ? .evenOdd : .winding)
            case .pattern(let pattern):
                context.addPath(path)
                context.clip(using: evenOdd ? .evenOdd : .winding)
                drawPattern(pattern, transform: transform, in: context)
            case .gradient(let gradient):
                context.addPath(path)
                context.clip(using: evenOdd ? .evenOdd : .winding)
                gradient.draw(in: context, transform: transform)
            }
        }
    }

    package func strokePath(
        _ path: CGPath,
        transform: CGAffineTransform,
        paint: CanvasPaint,
        stroke: CanvasStroke,
        alpha: Double,
        blendMode: CGBlendMode,
        clips: [CanvasClipPath]
    ) -> Bool {
        withCanvasContext(clips: clips, alpha: alpha, blendMode: blendMode) { context in
            stroke.apply(to: context)
            let determinant = transform.a * transform.d - transform.b * transform.c
            let addPath: () -> Void = {
                let path = stroke.removingEmptySegments(from: path)
                if determinant != 0 && determinant.isFinite {
                    var inverse = transform.inverted()
                    if let localPath = path.copy(using: &inverse) {
                        context.concatenate(transform)
                        context.addPath(localPath)
                        return
                    }
                }
                context.addPath(path)
            }
            func clipToStroke() {
                context.addPath(stroke.outline(of: path, transform: transform))
                context.clip()
            }
            switch paint {
            case .color(let color):
                context.setStrokeColor(
                    red: CGFloat(color.x),
                    green: CGFloat(color.y),
                    blue: CGFloat(color.z),
                    alpha: CGFloat(color.w)
                )
                addPath()
                context.strokePath()
            case .pattern(let pattern):
                clipToStroke()
                drawPattern(pattern, transform: transform, in: context)
            case .gradient(let gradient):
                clipToStroke()
                gradient.draw(in: context, transform: transform)
            }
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
        guard let cgImage = makeImage(includingBlank: true) else { return nil }
        return Self.encode(cgImage, mimeType: mimeType, quality: quality)
    }

    package static func encode(
        _ image: CGImage,
        mimeType: String,
        quality: Double?
    ) -> (mimeType: String, data: Data)? {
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
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, uti as CFString, 1, nil) else {
            // Fall back to PNG if the requested encoder (e.g. WebP) is unavailable.
            guard actualMime != "image/png",
                let fallback = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(fallback, image, nil)
            guard CGImageDestinationFinalize(fallback) else { return nil }
            return ("image/png", data as Data)
        }
        var properties: [CFString: Any]?
        if let quality, (0...1).contains(quality), actualMime == "image/jpeg" || actualMime == "image/webp" {
            properties = [kCGImageDestinationLossyCompressionQuality: quality]
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary?)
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
