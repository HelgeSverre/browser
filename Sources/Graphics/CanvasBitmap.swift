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
        /// Sweeps clockwise from `angle`, in radians from the positive x-axis.
        case conic(center: CGPoint, angle: CGFloat)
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
        case .conic(let center, let angle):
            CGContextDrawConicGradient(context, gradient, center, angle)
        }
    }
}

package enum CanvasPaint {
    case color(SIMD4<Float>)
    case pattern(CanvasPatternFill)
    case gradient(CanvasGradientPaint)
}

/// The filter list and shadow of a drawing operation. Lengths are in canvas pixels,
/// because neither follows the current transform.
package struct CanvasEffects {
    package var filters: [FilterOperation]
    package var shadow: CastShadow?

    package init(filters: [FilterOperation] = [], shadow: CastShadow? = nil) {
        self.filters = filters
        self.shadow = shadow
    }

    fileprivate var isEmpty: Bool { filters.isEmpty && shadow == nil }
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
    /// CGContext does not own its caller-provided memory. Snapshots retain this
    /// object through their data provider, while a later mutation switches the
    /// canvas to a private copy.
    private final class PixelStorage {
        let count: Int
        let bytes: UnsafeMutableRawPointer
        var context: CGContext?

        init(count: Int) {
            self.count = count
            bytes = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 16)
            bytes.initializeMemory(as: UInt8.self, repeating: 0, count: count)
        }

        init(copying other: PixelStorage) {
            count = other.count
            bytes = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 16)
            bytes.copyMemory(from: other.bytes, byteCount: count)
        }

        deinit {
            context = nil
            bytes.deallocate()
        }
    }

    private static let format = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    )
    private let width: Int
    private let height: Int
    // A canvas can be drawn many times before its next presentation. Keeping a
    // bitmap context avoids rebuilding Core Graphics state for every primitive.
    // The storage is explicitly copied when a displayed image needs to retain
    // the prior pixels, matching canvas snapshot semantics.
    private var pixels: PixelStorage?
    private var snapshot: CGImage?

    // After a full clear every row is identical. Keep just one until a
    // nonuniform draw, pixel write or snapshot needs the full bitmap.
    private var hasRepeatedRow: Bool { height > 1 && pixels?.count == width * 4 }

    private var hasPixels: Bool { pixels != nil }

    /// Keep a previously returned image immutable while a later draw changes
    /// the canvas. A context points at one storage allocation, so it follows
    /// the copied pixels rather than an image's retained allocation.
    private func prepareForMutation() {
        guard snapshot != nil else { return }
        if let pixels { self.pixels = PixelStorage(copying: pixels) }
        snapshot = nil
    }

    private func replacePixels(length: Int) {
        pixels = PixelStorage(count: length)
    }

    private func expandRows() {
        guard hasRepeatedRow else { return }
        prepareForMutation()
        let stride = width * 4
        guard let pixels else { return }
        let expanded = PixelStorage(count: stride * height)
        let base = expanded.bytes
        base.copyMemory(from: pixels.bytes, byteCount: stride)
        for row in 1..<height {
            base.advanced(by: row * stride).copyMemory(from: pixels.bytes, byteCount: stride)
        }
        self.pixels = expanded
    }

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
        prepareForMutation()
        if !hasPixels { replacePixels(length: width * height * 4) }
        expandRows()
        guard let pixels else { return false }
        let count = Int(area.width) * 4
        let rows = Int(area.minY)..<Int(area.maxY)
        guard
            rows.allSatisfy({ row in
                let start = (row * sourceWidth + Int(area.minX)) * 4
                let target = ((row + Int(destination.y)) * width + Int(area.minX + destination.x)) * 4
                return start >= 0 && start <= source.count - count && target >= 0
                    && target <= pixels.count - count
            })
        else { return false }
        for row in rows {
            let start = (row * sourceWidth + Int(area.minX)) * 4
            let target = ((row + Int(destination.y)) * width + Int(area.minX + destination.x)) * 4
            source.withUnsafeBufferPointer { sourceBytes in
                guard let base = sourceBytes.baseAddress else { return }
                pixels.bytes.advanced(by: target).copyMemory(
                    from: base.advanced(by: start),
                    byteCount: count
                )
            }
            let bytes = pixels.bytes.assumingMemoryBound(to: UInt8.self)
            for offset in stride(from: target, to: target + count, by: 4) {
                let alpha = Int(bytes[offset + 3])
                if alpha == 255 { continue }
                for i in offset..<(offset + 3) {
                    bytes[i] = UInt8((Int(bytes[i]) * alpha + 127) / 255)
                }
            }
        }
        return true
    }

    /// Copy only overlapping rows. The caller provides transparent black for
    /// out-of-bounds samples. ImageData exposes straight-alpha components.
    package func read(x: Int, y: Int, width: Int, height: Int, into bytes: inout [UInt8]) {
        guard width > 0, height > 0, width <= bytes.count / 4 / height else { return }
        let left = max(0, x)
        let right = min(self.width, x + width)
        let top = max(0, y)
        let bottom = min(self.height, y + height)
        guard left < right, top < bottom, let pixels else { return }
        let count = (right - left) * 4
        let rowBytes = hasRepeatedRow ? 0 : self.width * 4
        let sourceBytes = pixels.bytes.assumingMemoryBound(to: UInt8.self)
        let rows = top..<bottom
        guard
            rows.allSatisfy({ row in
                let source = row * rowBytes + left * 4
                let start = ((row - y) * width + left - x) * 4
                return source >= 0 && source <= pixels.count - count && start >= 0
                    && start <= bytes.count - count
            })
        else { return }
        for row in rows {
            let source = row * rowBytes + left * 4
            let start = ((row - y) * width + left - x) * 4
            bytes.withUnsafeMutableBufferPointer { destination in
                destination.baseAddress?.advanced(by: start).update(
                    from: sourceBytes.advanced(by: source),
                    count: count
                )
            }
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
        repeatsRow: Bool = false,
        _ body: (CGContext) -> Void
    ) -> Bool {
        // CGContext.clip() ignores a missing path, while clipping the
        // canvas to the empty set must suppress all subsequent painting.
        guard !clips.contains(where: { $0.path.isEmpty }) else { return false }
        prepareForMutation()
        if !repeatsRow { expandRows() }
        let height = repeatsRow && (!hasPixels || hasRepeatedRow) ? 1 : self.height
        if !hasPixels { replacePixels(length: width * height * 4) }
        guard let pixels else { return false }
        let context: CGContext
        if let existing = pixels.context {
            context = existing
        } else {
            guard
                let space = CGColorSpace(name: CGColorSpace.sRGB),
                let created = CGContext(
                    data: pixels.bytes,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: space,
                    bitmapInfo: Self.format.rawValue
                )
            else { return false }
            // Top-left Y-down coordinate space matching HTML Canvas 2D.
            created.translateBy(x: 0, y: CGFloat(height))
            created.scaleBy(x: 1, y: -1)
            pixels.context = created
            context = created
        }
        context.saveGState()
        context.beginPath()
        defer {
            context.restoreGState()
            context.beginPath()
        }
        for clip in clips {
            context.addPath(clip.path)
            context.clip(using: clip.evenOdd ? .evenOdd : .winding)
        }
        context.setAlpha(CGFloat(alpha))
        context.setBlendMode(blendMode)
        body(context)
        return true
    }

    /// Operators for which a transparent source still changes the backdrop.
    private static let unboundedModes: Set<CGBlendMode> = [
        .copy, .sourceIn, .sourceOut, .destinationIn, .destinationAtop,
    ]

    /// Draws directly, or through the canvas shadow and filter steps when there are effects.
    /// `ink` is the area that `body` can draw to, in canvas pixels.
    private func paint(
        clips: [CanvasClipPath],
        alpha: Double,
        blendMode: CGBlendMode,
        effects: CanvasEffects,
        repeatsRow: Bool = false,
        ink: @autoclosure () -> CGRect,
        _ body: @escaping (CGContext) -> Void
    ) -> Bool {
        guard !effects.isEmpty else {
            return withCanvasContext(
                clips: clips,
                alpha: alpha,
                blendMode: blendMode,
                repeatsRow: repeatsRow,
                body
            )
        }
        let ink = ink()
        guard ink.isNull || [ink.minX, ink.minY, ink.maxX, ink.maxY].allSatisfy(\.isFinite) else {
            return false
        }
        var area = CGRect(x: 0, y: 0, width: width, height: height)
        for clip in clips { area = area.intersection(clip.path.boundingBoxOfPath) }
        area = area.isNull ? .zero : area.integral
        guard !area.isEmpty else { return false }
        let renderer = FilterRenderer(filters: effects.filters, ink: ink, drawing: body)
        var layers = [renderer.surface(in: area)]
        if let shadow = effects.shadow { layers.insert(renderer.shadow(shadow, in: area), at: 0) }
        return withCanvasContext(clips: clips, alpha: alpha, blendMode: blendMode) { context in
            context.interpolationQuality = .none
            for layer in layers {
                let layer = Self.unboundedModes.contains(blendMode) ? layer.cropped(to: area) : layer
                guard let image = layer.makeImage() else { continue }
                context.saveGState()
                context.translateBy(x: 0, y: layer.bounds.minY + layer.bounds.maxY)
                context.scaleBy(x: 1, y: -1)
                context.draw(image, in: layer.bounds)
                context.restoreGState()
            }
        }
    }

    package func clearRect(
        _ rect: CGRect,
        transform: CGAffineTransform,
        clips: [CanvasClipPath]
    ) -> Bool {
        guard !rect.isEmpty else { return false }
        if !hasPixels { return false }
        if clips.isEmpty, transform.b == 0, transform.c == 0 {
            let area = rect.applying(transform)
            if area.minX.isFinite, area.minY.isFinite, area.maxX.isFinite, area.maxY.isFinite,
                area.contains(CGRect(x: 0, y: 0, width: width, height: height))
            {
                snapshot = nil
                replacePixels(length: width * 4)
                return true
            }
        }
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
        var tile = CGSize(width: pattern.image.width, height: pattern.image.height)
        guard tile.width > 0, tile.height > 0 else { return }
        let combined = pattern.transform.concatenating(transform)
        let determinant = combined.a * combined.d - combined.b * combined.c
        guard determinant != 0 && determinant.isFinite else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.concatenate(combined)
        let bounds = context.boundingBoxOfClipPath
        guard !bounds.isEmpty, bounds.minX.isFinite, bounds.minY.isFinite,
            bounds.maxX.isFinite, bounds.maxY.isFinite
        else { return }

        let repeatsX = pattern.repetition == .repeatBoth || pattern.repetition == .repeatX
        let repeatsY = pattern.repetition == .repeatBoth || pattern.repetition == .repeatY
        // Tiles smaller than a pixel only contribute their average, so one draw covers all
        // the tiles in a pixel. Filters draw large areas at a reduced scale.
        var image = pattern.image
        let matrix = context.ctm
        let drawn = CGSize(
            width: tile.width * hypot(matrix.a, matrix.b),
            height: tile.height * hypot(matrix.c, matrix.d)
        )
        let averagesX = repeatsX && drawn.width < 1
        let averagesY = repeatsY && drawn.height < 1
        if averagesX || averagesY {
            let average = Self.scaled(
                image,
                width: averagesX ? 1 : image.width,
                height: averagesY ? 1 : image.height
            )
            guard let average else { return }
            image = average
            if averagesX { tile.width *= (1 / drawn.width).rounded(.up) }
            if averagesY { tile.height *= (1 / drawn.height).rounded(.up) }
        }

        /// The origins of the tiles between two edges.
        func origins(_ start: CGFloat, _ end: CGFloat, _ length: CGFloat, repeats: Bool) -> StrideTo<CGFloat>
        {
            guard repeats else { return stride(from: 0, to: length, by: length) }
            return stride(from: floor(start / length) * length, to: end, by: length)
        }
        for y in origins(bounds.minY, bounds.maxY, tile.height, repeats: repeatsY) {
            for x in origins(bounds.minX, bounds.maxX, tile.width, repeats: repeatsX) {
                context.saveGState()
                context.translateBy(x: 0, y: 2 * y + tile.height)
                context.scaleBy(x: 1, y: -1)
                context.draw(image, in: CGRect(origin: CGPoint(x: x, y: y), size: tile))
                context.restoreGState()
            }
        }
    }

    /// Averages the pixels that each pixel of the smaller image covers.
    private static func scaled(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: format.rawValue
            )
        else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    package func fillPath(
        _ path: CGPath,
        evenOdd: Bool,
        paint: CanvasPaint,
        transform: CGAffineTransform = .identity,
        alpha: Double,
        blendMode: CGBlendMode,
        clips: [CanvasClipPath],
        effects: CanvasEffects = CanvasEffects()
    ) -> Bool {
        // Paths already contain the drawing transform. Let Core Graphics
        // cover the fractional horizontal edges and blend each source in order.
        var rect = CGRect.zero
        let repeatsRow: Bool
        if case .color = paint, clips.isEmpty, effects.isEmpty, blendMode == .normal,
            !hasPixels || hasRepeatedRow, path.isRect(&rect)
        {
            repeatsRow = rect.minY <= 0 && rect.maxY >= CGFloat(height)
        } else {
            repeatsRow = false
        }
        return self.paint(
            clips: clips,
            alpha: alpha,
            blendMode: blendMode,
            effects: effects,
            repeatsRow: repeatsRow,
            ink: path.boundingBoxOfPath
        ) { [self] context in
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
        clips: [CanvasClipPath],
        effects: CanvasEffects = CanvasEffects()
    ) -> Bool {
        self.paint(
            clips: clips,
            alpha: alpha,
            blendMode: blendMode,
            effects: effects,
            ink: stroke.outline(of: path, transform: transform).boundingBoxOfPath
        ) { [self] context in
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
        interpolation: CGInterpolationQuality = .default,
        effects: CanvasEffects = CanvasEffects()
    ) -> Bool {
        paint(
            clips: clips,
            alpha: alpha,
            blendMode: blendMode,
            effects: effects,
            ink: clip.applying(transform)
        ) { context in
            context.interpolationQuality = interpolation
            context.concatenate(transform)
            context.clip(to: clip)
            // Core Graphics draws images upright in local user space; unflip around destination.
            context.translateBy(x: 0, y: destination.minY + destination.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: destination)
        }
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
        guard hasPixels else { return nil }
        expandRows()
        snapshot = makeImage()
        return snapshot
    }

    private func makeImage() -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let pixels
        else { return nil }
        let retainedPixels = Unmanaged.passRetained(pixels)
        guard
            let provider = CGDataProvider(
                dataInfo: retainedPixels.toOpaque(),
                data: pixels.bytes,
                size: pixels.count,
                releaseData: { info, _, _ in
                    guard let info else { return }
                    Unmanaged<PixelStorage>.fromOpaque(info).release()
                }
            )
        else {
            retainedPixels.release()
            return nil
        }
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
