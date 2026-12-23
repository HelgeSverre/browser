import CoreGraphics
import Foundation
import simd

/// Premultiplied sRGB samples of the pixels in an integral rectangle. Everything
/// outside the rectangle is transparent.
struct FilterSurface {
    private(set) var bounds: CGRect
    let width: Int
    let height: Int
    fileprivate(set) var pixels: [SIMD4<Float>]

    private static let format = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    )

    init(bounds: CGRect) {
        self.bounds = bounds.isEmpty ? .zero : bounds
        width = Int(self.bounds.width)
        height = Int(self.bounds.height)
        pixels = Array(repeating: .zero, count: width * height)
    }

    /// Runs drawing commands that use top-left coordinates, scaled to this surface's pixels.
    fileprivate init(bounds: CGRect, scale: Double, drawing: (CGContext) -> Void) {
        self.init(bounds: bounds)
        guard !pixels.isEmpty, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return }
        var bytes = [SIMD4<UInt8>](repeating: .zero, count: pixels.count)
        bytes.withUnsafeMutableBytes { buffer in
            guard
                let context = CGContext(
                    data: buffer.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: space,
                    bitmapInfo: Self.format.rawValue
                )
            else { return }
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            context.translateBy(x: -self.bounds.minX, y: -self.bounds.minY)
            context.scaleBy(x: scale, y: scale)
            drawing(context)
        }
        for index in pixels.indices { pixels[index] = SIMD4<Float>(bytes[index]) / 255 }
    }

    func cropped(to target: CGRect) -> FilterSurface {
        if target == bounds { return self }
        var result = FilterSurface(bounds: target)
        let overlap = bounds.intersection(result.bounds)
        guard !overlap.isEmpty else { return result }
        let from = (x: Int(overlap.minX - bounds.minX), y: Int(overlap.minY - bounds.minY))
        let to = (x: Int(overlap.minX - result.bounds.minX), y: Int(overlap.minY - result.bounds.minY))
        // Edges far from the origin are rounded, so the overlap can exceed either surface.
        let count = min(Int(overlap.width), width - from.x, result.width - to.x)
        let rows = min(Int(overlap.height), height - from.y, result.height - to.y)
        guard count > 0, rows > 0 else { return result }
        for row in 0..<rows {
            let source = (from.y + row) * width + from.x
            let start = (to.y + row) * result.width + to.x
            result.pixels.replaceSubrange(start..<(start + count), with: pixels[source..<(source + count)])
        }
        return result
    }

    fileprivate mutating func apply(_ matrix: simd_float4x4) {
        for index in pixels.indices where pixels[index].w > 0 {
            let result = matrix * pixels[index]
            let alpha = min(Float(1), max(Float(0), result.w))
            pixels[index] = simd_clamp(result, .zero, SIMD4(repeating: alpha))
        }
    }

    fileprivate mutating func blur(sigma: Double) {
        guard sigma > 0, !pixels.isEmpty else { return }
        var scratch = pixels
        gaussianBlur(source: &pixels, scratch: &scratch, width: width, height: height, sigma: sigma)
    }

    /// Replaces each pixel by an unpremultiplied color weighted by the pixel's alpha.
    fileprivate mutating func tint(_ color: Color) {
        let color = simd_clamp(color, .zero, SIMD4(repeating: 1))
        let ink = SIMD4(color.x * color.w, color.y * color.w, color.z * color.w, color.w)
        for index in pixels.indices { pixels[index] = ink * pixels[index].w }
    }

    /// Source-over with a backdrop of the same bounds.
    fileprivate mutating func composite(over backdrop: FilterSurface) {
        for index in pixels.indices { pixels[index] += backdrop.pixels[index] * (1 - pixels[index].w) }
    }

    /// Bilinear samples of this surface, which holds `scale` pixels for each pixel of
    /// `target`, after moving it by `offset` target pixels.
    fileprivate func resampled(to target: CGRect, scale: Double, offset: CGSize) -> FilterSurface {
        if scale == 1, offset.width == offset.width.rounded(), offset.height == offset.height.rounded() {
            var moved = self
            moved.bounds = bounds.offsetBy(dx: offset.width, dy: offset.height)
            return moved.cropped(to: target)
        }
        var result = FilterSurface(bounds: target)
        guard !pixels.isEmpty, !result.pixels.isEmpty else { return result }
        func positions(_ count: Int, _ start: Double, _ offset: Double, _ origin: Double) -> [(Int, Float)?] {
            (0..<count).map { index in
                let position = (start + Double(index) + 0.5 - offset) * scale - 0.5 - origin
                guard position > -1, position < Double(max(width, height)) else { return nil }
                let lower = position.rounded(.down)
                return (Int(lower), Float(position - lower))
            }
        }
        func sample(_ x: Int, _ y: Int) -> SIMD4<Float> {
            x >= 0 && y >= 0 && x < width && y < height ? pixels[y * width + x] : .zero
        }
        let columns = positions(result.width, result.bounds.minX, offset.width, bounds.minX)
        let rows = positions(result.height, result.bounds.minY, offset.height, bounds.minY)
        for (row, vertical) in rows.enumerated() {
            guard let (y, dy) = vertical else { continue }
            for (column, horizontal) in columns.enumerated() {
                guard let (x, dx) = horizontal else { continue }
                var value = sample(x, y) * ((1 - dx) * (1 - dy))
                if dx > 0 { value += sample(x + 1, y) * (dx * (1 - dy)) }
                if dy > 0 { value += sample(x, y + 1) * ((1 - dx) * dy) }
                if dx > 0, dy > 0 { value += sample(x + 1, y + 1) * (dx * dy) }
                result.pixels[row * result.width + column] = value
            }
        }
        return result
    }

    func makeImage() -> CGImage? {
        let bytes = pixels.map { pixel in
            SIMD4<UInt8>(
                simd_clamp(pixel * 255, .zero, SIMD4(repeating: 255)).rounded(.toNearestOrAwayFromZero)
            )
        }
        guard !bytes.isEmpty, let space = CGColorSpace(name: CGColorSpace.sRGB),
            let provider = CGDataProvider(data: bytes.withUnsafeBytes { Data($0) } as CFData)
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
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}

/// The area that a filter stage can draw to. It keeps its edges, because the size of a
/// rectangle with one distant edge rounds the position of the near one.
private struct FilterExtent {
    /// Edges stay finite when they move by at most this distance.
    private static let maximumDistance = 0x1p100

    private var lower: SIMD2<Double>
    private var upper: SIMD2<Double>

    init(_ rect: CGRect) {
        lower = rect.isNull ? SIMD2(repeating: .infinity) : SIMD2(rect.minX, rect.minY)
        upper = rect.isNull ? SIMD2(repeating: -.infinity) : SIMD2(rect.maxX, rect.maxY)
    }

    static func clamped(_ offset: CGSize) -> CGSize {
        func clamp(_ value: Double) -> Double { max(-maximumDistance, min(maximumDistance, value)) }
        return CGSize(width: clamp(offset.width), height: clamp(offset.height))
    }

    func after(_ filter: FilterOperation) -> FilterExtent {
        switch filter {
        case .colorMatrix: return self
        case .blur(let sigma): return spread(sigma)
        case .dropShadow, .shadows:
            var result = FilterExtent(.null)
            if case .dropShadow = filter { result = self }
            for shadow in filter.castShadows {
                let offset = Self.clamped(shadow.offset)
                let distance = SIMD2(Double(offset.width), Double(offset.height))
                let cast = spread(shadow.blur)
                result.lower = simd_min(result.lower, cast.lower + distance)
                result.upper = simd_max(result.upper, cast.upper + distance)
            }
            return result
        }
    }

    private func spread(_ sigma: Double) -> FilterExtent {
        let distance = 3 * max(0, min(sigma, Self.maximumDistance)) + 1
        var result = self
        result.lower -= distance
        result.upper += distance
        return result
    }

    /// The pixels of `area` that this extent touches at a scale, including antialiased edges.
    func pixels(in area: CGRect, scale: Double) -> CGRect {
        let start = simd_max((lower * scale - 1).rounded(.down), SIMD2(area.minX, area.minY))
        let end = simd_min((upper * scale + 1).rounded(.up), SIMD2(area.maxX, area.maxY))
        guard start.x < end.x, start.y < end.y else { return .zero }
        return CGRect(x: start.x, y: start.y, width: end.x - start.x, height: end.y - start.y)
    }
}

/// Draws a shape or image through a filter list on an unbounded surface.
///
/// Each stage is evaluated only for the pixels that the next one reads, so a shape
/// outside the visible area still contributes its blur and its shadows.
struct FilterRenderer {
    /// A blur removes detail finer than its deviation. Wider blurs run at a reduced
    /// scale, which bounds the size of the intermediate surfaces and the kernel.
    private static let maximumSigma = 16.0

    private let filters: [FilterOperation]
    /// The drawn area before the first filter and after each one, in canvas pixels.
    private let extents: [FilterExtent]
    private let drawing: (CGContext) -> Void

    init(filters: [FilterOperation], ink: CGRect, drawing: @escaping (CGContext) -> Void) {
        self.filters = filters
        self.drawing = drawing
        var extents = [FilterExtent(ink)]
        for filter in filters { extents.append(extents[extents.count - 1].after(filter)) }
        self.extents = extents
    }

    /// The filtered drawing, for the part of `area` that it can reach.
    func surface(in area: CGRect) -> FilterSurface {
        surface(after: filters.count, in: area, scale: 1)
    }

    /// The shadow that the filtered drawing casts.
    func shadow(_ shadow: CastShadow, in area: CGRect) -> FilterSurface {
        let area = extents[filters.count].after(.shadows([shadow])).pixels(in: area, scale: 1)
        return cast(shadow, by: filters.count, in: area, scale: 1)
    }

    private func surface(after count: Int, in area: CGRect, scale: Double) -> FilterSurface {
        let area = extents[count].pixels(in: area, scale: scale)
        guard !area.isEmpty else { return FilterSurface(bounds: .zero) }
        guard count > 0 else { return FilterSurface(bounds: area, scale: scale, drawing: drawing) }
        let input = count - 1
        switch filters[input] {
        case .colorMatrix(let matrix):
            var result = surface(after: input, in: area, scale: scale)
            result.apply(matrix)
            return result
        case .blur(let sigma):
            return blurred(input, sigma: sigma, offset: .zero, in: area, scale: scale)
        case .dropShadow(let offset, let blur, let color):
            // Evaluate the input once when its shadow is close to it.
            let offset = FilterExtent.clamped(offset)
            let caster = Self.casterArea(sigma: blur, offset: offset, in: area, scale: scale)
            let both = area.union(caster.area)
            var shared: FilterSurface?
            if caster.scale == 1,
                both.width * both.height
                    <= area.width * area.height + caster.area.width * caster.area.height
            {
                shared = surface(after: input, in: both, scale: scale)
            }
            var result = (shared ?? surface(after: input, in: area, scale: scale)).cropped(to: area)
            let shadow = CastShadow(offset: offset, blur: blur, color: color)
            result.composite(over: cast(shadow, by: input, in: area, scale: scale, from: shared))
            return result
        case .shadows(let shadows):
            var result = FilterSurface(bounds: area)
            for shadow in shadows {
                result.composite(over: cast(shadow, by: input, in: area, scale: scale))
            }
            return result
        }
    }

    private func cast(
        _ shadow: CastShadow,
        by count: Int,
        in area: CGRect,
        scale: Double,
        from input: FilterSurface? = nil
    ) -> FilterSurface {
        var result = blurred(
            count,
            sigma: shadow.blur,
            offset: shadow.offset,
            in: area,
            scale: scale,
            from: input
        )
        result.tint(shadow.color)
        return result
    }

    /// The input pixels that a blurred and moved copy of the input needs to cover `area`.
    private static func casterArea(
        sigma: Double,
        offset: CGSize,
        in area: CGRect,
        scale: Double
    ) -> (area: CGRect, scale: Double, sigma: Double) {
        let sigma = max(0, sigma) * scale
        let reduction = sigma > maximumSigma ? maximumSigma / sigma : 1
        let reduced = min(sigma, maximumSigma)
        let margin = reduced > 0 ? ceil(3 * reduced) : 0
        // One more pixel on each side covers interpolation between samples.
        let source = area.offsetBy(dx: -offset.width * scale, dy: -offset.height * scale)
            .applying(CGAffineTransform(scaleX: reduction, y: reduction))
            .insetBy(dx: -margin - 1, dy: -margin - 1)
            .integral
        return (source, reduction, reduced)
    }

    private func blurred(
        _ count: Int,
        sigma: Double,
        offset: CGSize,
        in area: CGRect,
        scale: Double,
        from input: FilterSurface? = nil
    ) -> FilterSurface {
        guard !area.isEmpty else { return FilterSurface(bounds: .zero) }
        let offset = FilterExtent.clamped(offset)
        let caster = Self.casterArea(sigma: sigma, offset: offset, in: area, scale: scale)
        var source = input ?? surface(after: count, in: caster.area, scale: scale * caster.scale)
        guard !source.pixels.isEmpty else { return FilterSurface(bounds: area) }
        if caster.sigma > 0 {
            source = source.cropped(to: caster.area)
            source.blur(sigma: caster.sigma)
        }
        return source.resampled(
            to: area,
            scale: caster.scale,
            offset: CGSize(width: offset.width * scale, height: offset.height * scale)
        )
    }
}
