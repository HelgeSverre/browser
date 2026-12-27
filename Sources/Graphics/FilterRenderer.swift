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

    static func clamped(_ value: Double) -> Double { max(-maximumDistance, min(maximumDistance, value)) }

    func after(_ stage: FilterStage) -> FilterExtent {
        var result = stage.keepsInput ? self : FilterExtent(.null)
        for cast in stage.casts {
            let spread = 3 * cast.sigma + 1
            result.lower = simd_min(result.lower, lower + cast.offset - spread)
            result.upper = simd_max(result.upper, upper + cast.offset + spread)
        }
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

/// One step of a filter list: what it does to its input, and the blurred and moved copies
/// of the input that it draws beneath the result.
private struct FilterStage {
    struct Cast {
        let offset: SIMD2<Double>
        let sigma: Double
        /// Replaces the colors of the copy, if set.
        let color: Color?

        init(offset: CGSize = .zero, sigma: Double, color: Color? = nil) {
            self.offset = SIMD2(FilterExtent.clamped(offset.width), FilterExtent.clamped(offset.height))
            self.sigma = max(0, FilterExtent.clamped(sigma))
            self.color = color
        }
    }

    var keepsInput = false
    var matrix: simd_float4x4?
    var casts: [Cast] = []
    var svgFilter: SVGFilterGraph?

    /// Consecutive blurs form one blur, because the variances of Gaussians add up.
    static func list(_ filters: [FilterOperation]) -> [FilterStage] {
        var stages: [FilterStage] = []
        var sigma = 0.0
        func finishBlur() {
            if sigma > 0 { stages.append(FilterStage(casts: [Cast(sigma: sigma)])) }
            sigma = 0
        }
        for filter in filters {
            if case .blur(let next) = filter {
                sigma = hypot(sigma, max(0, FilterExtent.clamped(next)))
                continue
            }
            finishBlur()
            var stage = FilterStage()
            if case .colorMatrix(let matrix) = filter { stage.matrix = matrix }
            if case .svgFilter(let graph) = filter { stage.svgFilter = graph }
            if case .shadows = filter {} else { stage.keepsInput = true }
            stage.casts = filter.castShadows.map {
                Cast(offset: $0.offset, sigma: $0.blur, color: $0.color)
            }
            stages.append(stage)
        }
        finishBlur()
        return stages
    }
}

/// A rectangle of a stage's output that later stages read.
private struct FilterPatch {
    /// A blur removes detail finer than its deviation. Wider blurs run at a reduced
    /// scale, which bounds the kernel.
    private static let maximumSigma = 16.0

    /// Whole pixels of a grid with `scale` pixels for each canvas pixel. Scales are powers
    /// of two, so that patches share grids.
    private(set) var bounds: CGRect
    private(set) var scale = 1.0
    /// The variance, in canvas pixels, of all the blurs that later stages apply to this patch.
    private var variance = 0.0

    init(bounds: CGRect) { self.bounds = bounds }

    /// The pixels of the patch, plus a border that stands for the work each patch adds.
    var cost: Double { (bounds.width + 64) * (bounds.height + 64) }

    /// The input that a copy of the input needs to cover this patch. Its scale follows from
    /// all the blurs after it, so a long list of small blurs is reduced like a wide one.
    func caster(_ cast: FilterStage.Cast) -> FilterPatch {
        let variance = variance + cast.sigma * cast.sigma
        let excess = variance.squareRoot() / Self.maximumSigma
        let scale = excess > 1 ? min(self.scale, exp2(-ceil(log2(excess)))) : self.scale
        var result = self
        result.bounds = casterBounds(cast, scale: scale)
        result.scale = scale
        result.variance = variance
        return result
    }

    /// The pixels that such a copy reads at a scale no larger than that of this patch.
    func casterBounds(_ cast: FilterStage.Cast, scale: Double) -> CGRect {
        let offset = cast.offset * self.scale
        // One more pixel on each side covers interpolation between samples.
        let isAligned = scale == self.scale && offset == offset.rounded(.toNearestOrEven)
        let margin = (cast.sigma > 0 ? ceil(3 * cast.sigma * scale) : 0) + (isAligned ? 0 : 1)
        let ratio = scale / self.scale
        return bounds.offsetBy(dx: -offset.x, dy: -offset.y)
            .applying(CGAffineTransform(scaleX: ratio, y: ratio))
            .insetBy(dx: -margin, dy: -margin)
            .integral
    }

    func clipped(to extent: FilterExtent) -> FilterPatch? {
        var result = self
        result.bounds = extent.pixels(in: bounds, scale: scale)
        return result.bounds.isEmpty ? nil : result
    }

    /// The smallest patch that serves the readers of both patches.
    func union(_ other: FilterPatch) -> FilterPatch {
        var result = reduced(to: other.scale)
        result.bounds = result.bounds.union(other.reduced(to: scale).bounds)
        result.variance = min(variance, other.variance)
        return result
    }

    func reduced(toCost limit: Double) -> FilterPatch {
        var result = self
        while result.cost > limit { result = result.reduced(to: result.scale / 2) }
        return result
    }

    private func reduced(to scale: Double) -> FilterPatch {
        guard scale < self.scale else { return self }
        var result = self
        let ratio = scale / self.scale
        result.bounds =
            bounds.applying(CGAffineTransform(scaleX: ratio, y: ratio))
            .insetBy(dx: -1, dy: -1)
            .integral
        result.scale = scale
        return result
    }
}

/// The parts of one stage's output that the next stage reads. Each pixel is evaluated once,
/// however many readers it has.
private struct FilterPlan {
    private(set) var patches: [FilterPatch] = []
    /// The patch that holds each request, or nil for a request that lies outside the drawing.
    private(set) var owners: [Int?] = []

    mutating func request(_ request: FilterPatch?) {
        guard let request else { return owners.append(nil) }
        for index in patches.indices where patches[index].scale == request.scale {
            let union = patches[index].union(request)
            if union.cost <= patches[index].cost + request.cost {
                patches[index] = union
                return owners.append(index)
            }
        }
        owners.append(patches.count)
        patches.append(request)
    }

    /// Distant shadows of shadows can double the number of patches at every stage. Beyond the
    /// limit, the first patches keep their scale and one coarser patch replaces the others.
    mutating func fit(_ limit: Double) {
        guard patches.reduce(0, { $0 + $1.cost }) > limit else { return }
        let first = patches[0].reduced(toCost: limit / 2)
        var kept = [first]
        var cost = first.cost
        for patch in patches.dropFirst() {
            cost += patch.cost
            guard cost <= limit / 2 else { break }
            kept.append(patch)
        }
        let others = patches.dropFirst(kept.count)
        if let next = others.first {
            let all = others.dropFirst().reduce(next) { $0.union($1) }
            owners = owners.map { $0.map { min($0, kept.count) } }
            kept.append(all.reduced(toCost: limit / 2))
        }
        patches = kept
    }
}

/// Draws a shape or image through a filter list on an unbounded surface.
///
/// Each stage is evaluated only for the pixels that the next one reads, so a shape
/// outside the visible area still contributes its blur and its shadows. A pass from the
/// last stage to the first finds those pixels, then the stages run in order.
struct FilterRenderer {
    private let filters: [FilterOperation]
    private let ink: CGRect
    private let drawing: (CGContext) -> Void

    init(filters: [FilterOperation], ink: CGRect, drawing: @escaping (CGContext) -> Void) {
        self.filters = filters
        self.ink = ink
        self.drawing = drawing
    }

    /// The filtered drawing, for the part of `area` that it can reach.
    func surface(in area: CGRect) -> FilterSurface {
        surface(through: FilterStage.list(filters), in: area)
    }

    /// The shadow that the filtered drawing casts.
    func shadow(_ shadow: CastShadow, in area: CGRect) -> FilterSurface {
        surface(through: FilterStage.list(filters + [.shadows([shadow])]), in: area)
    }

    private func surface(through stages: [FilterStage], in area: CGRect) -> FilterSurface {
        var extents = [FilterExtent(ink)]
        for stage in stages { extents.append(extents[extents.count - 1].after(stage)) }
        guard let result = FilterPatch(bounds: area).clipped(to: extents[stages.count]) else {
            return FilterSurface(bounds: .zero)
        }
        // A few areas as large as the result always fit, and so do many small ones.
        let limit = max(4 * result.cost, 0x1p21)
        var plans: [FilterPlan] = []
        var patches = [result]
        for (stage, extent) in zip(stages, extents).reversed() {
            var plan = FilterPlan()
            for patch in patches {
                if stage.keepsInput { plan.request(patch.clipped(to: extent)) }
                for cast in stage.casts { plan.request(patch.caster(cast).clipped(to: extent)) }
            }
            plan.fit(limit)
            plans.append(plan)
            patches = plan.patches
        }
        var surfaces = patches.map {
            FilterSurface(bounds: $0.bounds, scale: $0.scale, drawing: drawing)
        }
        for (index, stage) in stages.enumerated() {
            let plan = plans[stages.count - 1 - index]
            let isLast = index == stages.count - 1
            let outputs = isLast ? [result] : plans[stages.count - 2 - index].patches
            surfaces = Self.run(stage, for: outputs, from: plan, surfaces)
        }
        return surfaces[0]
    }

    private static func run(
        _ stage: FilterStage,
        for outputs: [FilterPatch],
        from plan: FilterPlan,
        _ inputs: [FilterSurface]
    ) -> [FilterSurface] {
        var owners = plan.owners.makeIterator()
        return outputs.map { output in
            var result: FilterSurface?
            if stage.keepsInput {
                var kept = FilterSurface(bounds: output.bounds)
                if let owner = owners.next() ?? nil {
                    let ratio = plan.patches[owner].scale / output.scale
                    kept = inputs[owner].resampled(to: output.bounds, scale: ratio, offset: .zero)
                }
                if let matrix = stage.matrix { kept.apply(matrix) }
                if let graph = stage.svgFilter {
                    graph.evaluate(
                        buffer: &kept.pixels,
                        width: kept.width,
                        height: kept.height,
                        surfaceBounds: kept.bounds,
                        referenceBox: kept.bounds,
                        userOrigin: kept.bounds.origin,
                        scale: output.scale
                    )
                }
                result = kept
            }
            for cast in stage.casts {
                guard let owner = owners.next() ?? nil else { continue }
                let copy = Self.copy(inputs[owner], scale: plan.patches[owner].scale, cast, to: output)
                if result == nil { result = copy } else { result?.composite(over: copy) }
            }
            return result ?? FilterSurface(bounds: output.bounds)
        }
    }

    private static func copy(
        _ input: FilterSurface,
        scale: Double,
        _ cast: FilterStage.Cast,
        to output: FilterPatch
    ) -> FilterSurface {
        var source = input
        if cast.sigma > 0 {
            source = source.cropped(to: output.casterBounds(cast, scale: scale))
            source.blur(sigma: cast.sigma * scale)
        }
        var result = source.resampled(
            to: output.bounds,
            scale: scale / output.scale,
            offset: CGSize(width: cast.offset.x * output.scale, height: cast.offset.y * output.scale)
        )
        if let color = cast.color { result.tint(color) }
        return result
    }
}

// MARK: - SVG <filter> graph evaluation

extension SVGFilterGraph {
    /// Evaluates the filter graph in-place on a premultiplied 8-bit RGBA buffer (`R, G, B, A`).
    package func evaluate(
        rgbaBytes base: UnsafeMutablePointer<UInt8>,
        bytesPerRow: Int,
        width: Int,
        height: Int,
        surfaceBounds: CGRect,
        referenceBox: CGRect,
        userOrigin: CGPoint,
        scale: Double,
        images: ((ImageRequest) -> [SIMD4<Float>]?)? = nil,
        paint: ((PaintSource) -> [SIMD4<Float>]?)? = nil
    ) {
        guard width > 0, height > 0 else { return }
        let count = width * height
        var buffer = [SIMD4<Float>](repeating: .zero, count: count)
        let inv255: Float = 1.0 / 255.0
        for y in 0..<height {
            let rowPtr = base.advanced(by: y * bytesPerRow)
            let row = y * width
            for x in 0..<width {
                let offset = x * 4
                buffer[row + x] =
                    SIMD4<Float>(
                        Float(rowPtr[offset]),
                        Float(rowPtr[offset + 1]),
                        Float(rowPtr[offset + 2]),
                        Float(rowPtr[offset + 3])
                    ) * inv255
            }
        }
        evaluate(
            buffer: &buffer,
            width: width,
            height: height,
            surfaceBounds: surfaceBounds,
            referenceBox: referenceBox,
            userOrigin: userOrigin,
            scale: scale,
            images: images,
            paint: paint
        )
        for y in 0..<height {
            let rowPtr = base.advanced(by: y * bytesPerRow)
            let row = y * width
            for x in 0..<width {
                let offset = x * 4
                let scaled = simd_clamp(buffer[row + x] * 255, .zero, SIMD4(repeating: 255))
                    .rounded(.toNearestOrAwayFromZero)
                rowPtr[offset] = UInt8(scaled.x)
                rowPtr[offset + 1] = UInt8(scaled.y)
                rowPtr[offset + 2] = UInt8(scaled.z)
                rowPtr[offset + 3] = UInt8(scaled.w)
            }
        }
    }

    /// Evaluates the embedded `FillPaint` / `StrokePaint` payload into a premultiplied sRGB buffer.
    package func embeddedPaintLayer(for source: PaintSource, count: Int) -> [SIMD4<Float>]? {
        guard count > 0 else { return nil }
        let color = source == .fill ? fillPaint : strokePaint
        guard let color else { return nil }
        return [SIMD4<Float>](repeating: color, count: count)
    }

    /// Evaluates a pre-resolved `<feImage>` bitmap into a premultiplied sRGB surface buffer,
    /// honoring `preserveAspectRatio` (`meet` / `slice` / `none` and `xMin|xMid|xMax`/`YMin|YMid|YMax`).
    package func embeddedImageLayer(
        for request: ImageRequest,
        width: Int,
        height: Int
    ) -> [SIMD4<Float>]? {
        guard width > 0, height > 0, width <= Int.max / 4 / height,
            let resolved = resolvedImages[request.source],
            request.subregion.width > 0, request.subregion.height > 0,
            resolved.naturalSize.width > 0, resolved.naturalSize.height > 0,
            resolved.naturalSize.width.isFinite, resolved.naturalSize.height.isFinite
        else { return nil }

        let area = request.subregion
        let fitted = Self.fittedImageRect(
            naturalSize: resolved.naturalSize,
            in: area,
            preserveAspectRatio: request.preserveAspectRatio
        )
        guard fitted.minX.isFinite, fitted.minY.isFinite,
            fitted.width.isFinite, fitted.height.isFinite,
            fitted.width > 0, fitted.height > 0
        else { return nil }

        var bytes = [SIMD4<UInt8>](repeating: .zero, count: width * height)
        let drew = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard
                let space = CGColorSpace(name: CGColorSpace.sRGB),
                let context = CGContext(
                    data: raw.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                        | CGBitmapInfo.byteOrder32Big.rawValue
                )
            else { return false }
            // Surface pixels run top-down; flip into CGContext, clip to subregion, then unflip for CGImage.
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            context.clip(to: area)
            context.interpolationQuality = .high
            context.scaleBy(x: 1, y: -1)
            context.draw(
                resolved.bitmap,
                in: CGRect(x: fitted.minX, y: -fitted.maxY, width: fitted.width, height: fitted.height)
            )
            context.flush()
            return true
        }
        guard drew else { return nil }
        let inv255: Float = 1.0 / 255.0
        return bytes.map { SIMD4<Float>($0) * inv255 }
    }

    private enum AspectAlignX { case min, mid, max }
    private enum AspectAlignY { case min, mid, max }
    private enum AspectMeetOrSlice { case meet, slice }

    private static func fittedImageRect(
        naturalSize: CGSize,
        in area: CGRect,
        preserveAspectRatio: String?
    ) -> CGRect {
        let sx = area.width / naturalSize.width
        let sy = area.height / naturalSize.height
        let tokens =
            preserveAspectRatio?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init) ?? []
        let effective = tokens.first == "defer" ? Array(tokens.dropFirst()) : tokens
        let alignToken = effective.first ?? "xmidymid"
        if alignToken == "none" {
            return area
        }
        let alignX: AspectAlignX
        let alignY: AspectAlignY
        switch alignToken {
        case "xminymin": (alignX, alignY) = (.min, .min)
        case "xmidymin": (alignX, alignY) = (.mid, .min)
        case "xmaxymin": (alignX, alignY) = (.max, .min)
        case "xminymid": (alignX, alignY) = (.min, .mid)
        case "xmidymid": (alignX, alignY) = (.mid, .mid)
        case "xmaxymid": (alignX, alignY) = (.max, .mid)
        case "xminymax": (alignX, alignY) = (.min, .max)
        case "xmidymax": (alignX, alignY) = (.mid, .max)
        case "xmaxymax": (alignX, alignY) = (.max, .max)
        default: (alignX, alignY) = (.mid, .mid)
        }
        let mode: AspectMeetOrSlice = effective.count >= 2 && effective[1] == "slice" ? .slice : .meet
        let scale = mode == .slice ? max(sx, sy) : min(sx, sy)
        let drawnW = naturalSize.width * scale
        let drawnH = naturalSize.height * scale
        let excessX = area.width - drawnW
        let excessY = area.height - drawnH
        let offsetX: Double =
            switch alignX {
            case .min: 0
            case .mid: excessX / 2
            case .max: excessX
            }
        let offsetY: Double =
            switch alignY {
            case .min: 0
            case .mid: excessY / 2
            case .max: excessY
            }
        return CGRect(
            x: area.minX + offsetX,
            y: area.minY + offsetY,
            width: drawnW,
            height: drawnH
        )
    }

    /// Evaluates the filter graph in-place on premultiplied sRGB `SIMD4<Float>` pixels.
    package func evaluate(
        buffer: inout [SIMD4<Float>],
        width: Int,
        height: Int,
        surfaceBounds: CGRect,
        referenceBox: CGRect,
        userOrigin: CGPoint,
        scale: Double,
        images: ((ImageRequest) -> [SIMD4<Float>]?)? = nil,
        paint: ((PaintSource) -> [SIMD4<Float>]?)? = nil
    ) {
        let count = width * height
        guard count > 0, buffer.count == count else { return }
        guard !steps.isEmpty, scale.isFinite, scale > 0 else {
            for i in 0..<count { buffer[i] = .zero }
            return
        }
        let regionPx = resolvedRegion(for: referenceBox, userOrigin: userOrigin, scale: scale)
        guard regionPx.minX.isFinite, regionPx.minY.isFinite,
            regionPx.width.isFinite, regionPx.height.isFinite,
            regionPx.width > 0, regionPx.height > 0
        else {
            for i in 0..<count { buffer[i] = .zero }
            return
        }
        if regionUnits == .objectBoundingBox, referenceBox.width <= 0 || referenceBox.height <= 0 {
            for i in 0..<count { buffer[i] = .zero }
            return
        }

        let localRegion = regionPx.offsetBy(dx: -surfaceBounds.minX, dy: -surfaceBounds.minY)
        let unitX = primitiveUnits == .objectBoundingBox ? max(0, referenceBox.width) : scale
        let unitY = primitiveUnits == .objectBoundingBox ? max(0, referenceBox.height) : scale

        /// The subregion in surface pixels. Omitted sides default to the filter region.
        func subregionRect(_ subregion: Subregion?) -> CGRect {
            guard let subregion else { return localRegion }
            let isBBox = primitiveUnits == .objectBoundingBox
            let x =
                subregion.x.map {
                    (isBBox ? referenceBox.minX + $0 * referenceBox.width : userOrigin.x + $0 * scale)
                        - surfaceBounds.minX
                } ?? localRegion.minX
            let y =
                subregion.y.map {
                    (isBBox ? referenceBox.minY + $0 * referenceBox.height : userOrigin.y + $0 * scale)
                        - surfaceBounds.minY
                } ?? localRegion.minY
            let w =
                subregion.width.map { isBBox ? $0 * referenceBox.width : $0 * scale }
                ?? localRegion.width
            let h =
                subregion.height.map { isBBox ? $0 * referenceBox.height : $0 * scale }
                ?? localRegion.height
            return CGRect(x: x, y: y, width: w, height: h)
        }

        func clipBounds(for subregion: Subregion?) -> (x0: Int, y0: Int, x1: Int, y1: Int) {
            var rect = localRegion
            if subregion != nil {
                rect = rect.intersection(subregionRect(subregion))
            }
            guard !rect.isNull, !rect.isEmpty, rect.minX.isFinite, rect.minY.isFinite,
                rect.maxX.isFinite, rect.maxY.isFinite
            else { return (0, 0, 0, 0) }
            let x0 = max(0, min(width, Int(floor(rect.minX))))
            let y0 = max(0, min(height, Int(floor(rect.minY))))
            let x1 = max(x0, min(width, Int(ceil(rect.maxX))))
            let y1 = max(y0, min(height, Int(ceil(rect.maxY))))
            return (x0, y0, x1, y1)
        }

        struct FilterBuffer {
            var pixels: [SIMD4<Float>]
            var colorSpace: ColorSpace
        }

        let sourceGraphic = FilterBuffer(pixels: buffer, colorSpace: .sRGB)
        var cachedSourceGraphicLinear: [SIMD4<Float>]?
        var cachedSourceAlpha: [SIMD4<Float>]?
        func sourceAlpha() -> [SIMD4<Float>] {
            if let cachedSourceAlpha { return cachedSourceAlpha }
            let alpha = sourceGraphic.pixels.map { SIMD4<Float>(0, 0, 0, $0.w) }
            cachedSourceAlpha = alpha
            return alpha
        }
        func sourceGraphicPixels(in targetSpace: ColorSpace) -> [SIMD4<Float>] {
            guard targetSpace == .linearRGB else { return sourceGraphic.pixels }
            if let cachedSourceGraphicLinear { return cachedSourceGraphicLinear }
            let converted = convertPremultipliedPixels(
                sourceGraphic.pixels,
                from: .sRGB,
                to: .linearRGB
            )
            cachedSourceGraphicLinear = converted
            return converted
        }

        struct PaintCache {
            var sRGB: [SIMD4<Float>]?
            var linearRGB: [SIMD4<Float>]?
        }
        var fillPaintCache = PaintCache()
        var strokePaintCache = PaintCache()

        func paintPixels(_ source: PaintSource, in targetSpace: ColorSpace) -> [SIMD4<Float>] {
            func load(_ cache: inout PaintCache) -> [SIMD4<Float>] {
                let srgb: [SIMD4<Float>]
                if let existing = cache.sRGB {
                    srgb = existing
                } else {
                    let resolved: [SIMD4<Float>]
                    if let layer = paint?(source), layer.count == count {
                        resolved = layer
                    } else if let embedded = embeddedPaintLayer(for: source, count: count) {
                        resolved = embedded
                    } else {
                        resolved = [SIMD4<Float>](repeating: .zero, count: count)
                    }
                    cache.sRGB = resolved
                    srgb = resolved
                }
                guard targetSpace == .linearRGB else { return srgb }
                if let existing = cache.linearRGB { return existing }
                let converted = convertPremultipliedPixels(srgb, from: .sRGB, to: .linearRGB)
                cache.linearRGB = converted
                return converted
            }
            switch source {
            case .fill: return load(&fillPaintCache)
            case .stroke: return load(&strokePaintCache)
            }
        }

        var named: [String: FilterBuffer] = [:]
        var namedBounds: [String: (x0: Int, y0: Int, x1: Int, y1: Int)] = [:]
        var previous: FilterBuffer?
        var previousBounds: (x0: Int, y0: Int, x1: Int, y1: Int)?

        func resolveRaw(_ input: Input) -> FilterBuffer {
            switch input {
            case .previous:
                return previous ?? sourceGraphic
            case .sourceGraphic:
                return sourceGraphic
            case .sourceAlpha:
                return FilterBuffer(pixels: sourceAlpha(), colorSpace: .sRGB)
            case .fillPaint:
                return FilterBuffer(pixels: paintPixels(.fill, in: .sRGB), colorSpace: .sRGB)
            case .strokePaint:
                return FilterBuffer(pixels: paintPixels(.stroke, in: .sRGB), colorSpace: .sRGB)
            case .named(let key):
                return named[key] ?? previous ?? sourceGraphic
            }
        }

        func resolve(_ input: Input, as targetSpace: ColorSpace) -> [SIMD4<Float>] {
            switch input {
            case .sourceAlpha:
                // SourceAlpha has zero RGB channels, which is identical in sRGB and linearRGB.
                return sourceAlpha()
            case .sourceGraphic:
                return sourceGraphicPixels(in: targetSpace)
            case .fillPaint:
                return paintPixels(.fill, in: targetSpace)
            case .strokePaint:
                return paintPixels(.stroke, in: targetSpace)
            case .previous:
                guard let previous else { return sourceGraphicPixels(in: targetSpace) }
                return convertPremultipliedPixels(
                    previous.pixels,
                    from: previous.colorSpace,
                    to: targetSpace
                )
            case .named(let key):
                guard let resolved = named[key] ?? previous else {
                    return sourceGraphicPixels(in: targetSpace)
                }
                return convertPremultipliedPixels(
                    resolved.pixels,
                    from: resolved.colorSpace,
                    to: targetSpace
                )
            }
        }

        func resolveBounds(_ input: Input) -> (x0: Int, y0: Int, x1: Int, y1: Int) {
            switch input {
            case .previous:
                return previousBounds ?? clipBounds(for: nil)
            case .sourceGraphic, .sourceAlpha, .fillPaint, .strokePaint:
                return clipBounds(for: nil)
            case .named(let key):
                return namedBounds[key] ?? previousBounds ?? clipBounds(for: nil)
            }
        }

        for step in steps {
            let space = step.colorSpace
            var outputSpace = space
            var output = [SIMD4<Float>](repeating: .zero, count: count)
            let resultName: String?
            var currentBounds = clipBounds(for: nil)

            switch step.primitive {
            case .gaussianBlur(let input, let sx, let sy, let edgeMode, let subregion, let result):
                resultName = result
                let clip = clipBounds(for: subregion)
                currentBounds = clip
                guard clip.x0 < clip.x1 && clip.y0 < clip.y1 else { break }
                var working = resolve(input, as: space)
                let sigmaX = clampedSVGBlurSigma(sx * unitX, dimension: width)
                let sigmaY = clampedSVGBlurSigma(sy * unitY, dimension: height)
                if sigmaX > 0 || sigmaY > 0 {
                    if edgeMode == .none {
                        svgSeparableBlurRGBA(
                            &working,
                            width: width,
                            height: height,
                            sigmaX: sigmaX,
                            sigmaY: sigmaY
                        )
                        copyRegion(from: working, into: &output, width: width, clip: clip)
                    } else {
                        let inputBounds = resolveBounds(input)
                        if inputBounds.x0 < inputBounds.x1 && inputBounds.y0 < inputBounds.y1 {
                            svgSeparableBlurRGBAWithEdgeMode(
                                source: working,
                                output: &output,
                                width: width,
                                height: height,
                                clip: clip,
                                inputBounds: inputBounds,
                                sigmaX: sigmaX,
                                sigmaY: sigmaY,
                                edgeMode: edgeMode
                            )
                        }
                    }
                } else {
                    copyRegion(from: working, into: &output, width: width, clip: clip)
                }

            case .colorMatrix(let input, let m, let subregion, let result):
                resultName = result
                let clip = clipBounds(for: subregion)
                currentBounds = clip
                guard clip.x0 < clip.x1 && clip.y0 < clip.y1 else { break }
                let src = resolve(input, as: space)
                guard m.count == 20 else {
                    copyRegion(from: src, into: &output, width: width, clip: clip)
                    break
                }
                for y in clip.y0..<clip.y1 {
                    let row = y * width
                    for x in clip.x0..<clip.x1 {
                        let idx = row + x
                        let p = src[idx]
                        let a = p.w
                        let u: SIMD4<Float> = a > 0 ? SIMD4(p.x / a, p.y / a, p.z / a, a) : .zero
                        let r = m[0] * u.x + m[1] * u.y + m[2] * u.z + m[3] * u.w + m[4]
                        let g = m[5] * u.x + m[6] * u.y + m[7] * u.z + m[8] * u.w + m[9]
                        let b = m[10] * u.x + m[11] * u.y + m[12] * u.z + m[13] * u.w + m[14]
                        let oa = m[15] * u.x + m[16] * u.y + m[17] * u.z + m[18] * u.w + m[19]
                        let ca = min(Float(1), max(Float(0), oa))
                        let cr = min(Float(1), max(Float(0), r))
                        let cg = min(Float(1), max(Float(0), g))
                        let cb = min(Float(1), max(Float(0), b))
                        output[idx] = SIMD4(cr * ca, cg * ca, cb * ca, ca)
                    }
                }

            case .offset(let input, let dx, let dy, let subregion, let result):
                resultName = result
                let clip = clipBounds(for: subregion)
                currentBounds = clip
                guard clip.x0 < clip.x1 && clip.y0 < clip.y1 else { break }
                let src = resolve(input, as: space)
                let shiftX = dx * unitX
                let shiftY = dy * unitY
                guard shiftX.isFinite, shiftY.isFinite else { break }
                for y in clip.y0..<clip.y1 {
                    let row = y * width
                    let sy = Double(y) - shiftY
                    guard sy >= -1, sy < Double(height) else { continue }
                    for x in clip.x0..<clip.x1 {
                        let sx = Double(x) - shiftX
                        guard sx >= -1, sx < Double(width) else { continue }
                        output[row + x] = sampleBilinearRGBA(src, width: width, height: height, x: sx, y: sy)
                    }
                }

            case .dropShadow(
                let input,
                let dx,
                let dy,
                let sx,
                let sy,
                let floodColor,
                let subregion,
                let result
            ):
                resultName = result
                let clip = clipBounds(for: subregion)
                currentBounds = clip
                guard clip.x0 < clip.x1 && clip.y0 < clip.y1 else { break }
                let src = resolve(input, as: space)
                let clampedFlood = simd_clamp(floodColor, .zero, SIMD4(repeating: 1))
                let c = space == .linearRGB ? sRGBToLinearColor(clampedFlood) : clampedFlood
                let premulFlood = SIMD4<Float>(c.x * c.w, c.y * c.w, c.z * c.w, c.w)
                var alpha = src.map(\.w)
                let sigmaX = clampedSVGBlurSigma(sx * unitX, dimension: width)
                let sigmaY = clampedSVGBlurSigma(sy * unitY, dimension: height)
                if sigmaX > 0 || sigmaY > 0 {
                    svgSeparableBlurAlpha(
                        &alpha,
                        width: width,
                        height: height,
                        sigmaX: sigmaX,
                        sigmaY: sigmaY
                    )
                }
                let shiftX = dx * unitX
                let shiftY = dy * unitY
                for y in clip.y0..<clip.y1 {
                    let row = y * width
                    let sampleY = Double(y) - shiftY
                    for x in clip.x0..<clip.x1 {
                        let idx = row + x
                        let fg = src[idx]
                        var shadowAlpha: Float = 0
                        if premulFlood.w > 0, shiftX.isFinite, shiftY.isFinite {
                            let sampleX = Double(x) - shiftX
                            if sampleX >= -1, sampleX < Double(width), sampleY >= -1, sampleY < Double(height)
                            {
                                shadowAlpha = sampleBilinearAlpha(
                                    alpha,
                                    width: width,
                                    height: height,
                                    x: sampleX,
                                    y: sampleY
                                )
                            }
                        }
                        let shadow = premulFlood * shadowAlpha
                        output[idx] = fg + shadow * (1 - fg.w)
                    }
                }

            case .flood(let floodColor, let subregion, let result):
                resultName = result
                // Filter Effects 1 §9.15 & §12: `color-interpolation-filters` has no effect on `feFlood`.
                outputSpace = .sRGB
                let clip = clipBounds(for: subregion)
                currentBounds = clip
                guard clip.x0 < clip.x1 && clip.y0 < clip.y1 else { break }
                let c = simd_clamp(floodColor, .zero, SIMD4(repeating: 1))
                let premul = SIMD4<Float>(c.x * c.w, c.y * c.w, c.z * c.w, c.w)
                for y in clip.y0..<clip.y1 {
                    let row = y * width
                    for x in clip.x0..<clip.x1 {
                        output[row + x] = premul
                    }
                }

            case .blend(let input1, let input2, let mode, let subregion, let result):
                resultName = result
                let clip = clipBounds(for: subregion)
                currentBounds = clip
                guard clip.x0 < clip.x1 && clip.y0 < clip.y1 else { break }
                let in1 = resolve(input1, as: space)
                let in2 = resolve(input2, as: space)
                for y in clip.y0..<clip.y1 {
                    let row = y * width
                    for x in clip.x0..<clip.x1 {
                        let idx = row + x
                        output[idx] = svgBlendPixel(source: in1[idx], destination: in2[idx], mode: mode)
                    }
                }

            case .composite(let input1, let input2, let op, let subregion, let result):
                resultName = result
                let clip = clipBounds(for: subregion)
                currentBounds = clip
                guard clip.x0 < clip.x1 && clip.y0 < clip.y1 else { break }
                let in1 = resolve(input1, as: space)
                let in2 = resolve(input2, as: space)
                for y in clip.y0..<clip.y1 {
                    let row = y * width
                    for x in clip.x0..<clip.x1 {
                        let idx = row + x
                        output[idx] = svgCompositePixel(i1: in1[idx], i2: in2[idx], op: op)
                    }
                }

            case .merge(let inputs, let subregion, let result):
                resultName = result
                let clip = clipBounds(for: subregion)
                currentBounds = clip
                guard clip.x0 < clip.x1 && clip.y0 < clip.y1 else { break }
                for nodeInput in inputs {
                    let layer = resolve(nodeInput, as: space)
                    for y in clip.y0..<clip.y1 {
                        let row = y * width
                        for x in clip.x0..<clip.x1 {
                            let idx = row + x
                            let fg = layer[idx]
                            let bg = output[idx]
                            output[idx] = fg + bg * (1 - fg.w)
                        }
                    }
                }

            case .morphology(let input, let op, let radiusX, let radiusY, let subregion, let result):
                resultName = result
                let clip = clipBounds(for: subregion)
                currentBounds = clip
                guard clip.x0 < clip.x1 && clip.y0 < clip.y1 else { break }
                let src = resolve(input, as: space)
                let rawRx = radiusX * unitX
                let rawRy = radiusY * unitY
                guard rawRx.isFinite, rawRy.isFinite, rawRx > 0 || rawRy > 0 else {
                    copyRegion(from: src, into: &output, width: width, clip: clip)
                    break
                }
                // Cap per-axis kernel radius to prevent untrusted inputs from exhausting CPU/memory.
                let rx = max(0, min(256, Int(rawRx.rounded(.toNearestOrAwayFromZero))))
                let ry = max(0, min(256, Int(rawRy.rounded(.toNearestOrAwayFromZero))))
                guard rx > 0 || ry > 0 else {
                    copyRegion(from: src, into: &output, width: width, clip: clip)
                    break
                }
                var horizontal = [SIMD4<Float>](repeating: .zero, count: count)
                let yStart = max(0, clip.y0 - ry)
                let yEnd = min(height, clip.y1 + ry)
                let isErode = op == .erode
                for y in yStart..<yEnd {
                    let row = y * width
                    for x in clip.x0..<clip.x1 {
                        var acc: SIMD4<Float>
                        if isErode {
                            acc = (x - rx < 0 || x + rx >= width) ? .zero : src[row + x]
                        } else {
                            acc = .zero
                        }
                        if !(isErode && acc == .zero) {
                            let kx0 = max(0, x - rx)
                            let kx1 = min(width - 1, x + rx)
                            for kx in kx0...kx1 {
                                let p = src[row + kx]
                                acc = isErode ? simd_min(acc, p) : simd_max(acc, p)
                            }
                        }
                        horizontal[row + x] = acc
                    }
                }
                for y in clip.y0..<clip.y1 {
                    let row = y * width
                    let oobY = y - ry < 0 || y + ry >= height
                    let ky0 = max(0, y - ry)
                    let ky1 = min(height - 1, y + ry)
                    for x in clip.x0..<clip.x1 {
                        var acc: SIMD4<Float>
                        if isErode {
                            acc = oobY ? .zero : horizontal[row + x]
                        } else {
                            acc = .zero
                        }
                        if !(isErode && acc == .zero) {
                            for ky in ky0...ky1 {
                                let p = horizontal[ky * width + x]
                                acc = isErode ? simd_min(acc, p) : simd_max(acc, p)
                            }
                        }
                        output[row + x] = acc
                    }
                }

            case .tile(let input, let subregion, let result):
                resultName = result
                let clip = clipBounds(for: subregion)
                currentBounds = clip
                guard clip.x0 < clip.x1 && clip.y0 < clip.y1 else { break }
                let src = resolveRaw(input)
                outputSpace = src.colorSpace
                let tileBounds = resolveBounds(input)
                let tileW = tileBounds.x1 - tileBounds.x0
                let tileH = tileBounds.y1 - tileBounds.y0
                guard tileW > 0, tileH > 0 else { break }
                for y in clip.y0..<clip.y1 {
                    let row = y * width
                    let ty = tileBounds.y0 + (((y - tileBounds.y0) % tileH) + tileH) % tileH
                    let srcRow = ty * width
                    for x in clip.x0..<clip.x1 {
                        let tx = tileBounds.x0 + (((x - tileBounds.x0) % tileW) + tileW) % tileW
                        output[row + x] = src.pixels[srcRow + tx]
                    }
                }

            case .image(let source, let preserveAspectRatio, let subregion, let result):
                resultName = result
                outputSpace = .sRGB
                let clip = clipBounds(for: subregion)
                currentBounds = clip
                guard clip.x0 < clip.x1 && clip.y0 < clip.y1 else { break }
                let rect = subregionRect(subregion)
                guard rect.minX.isFinite, rect.minY.isFinite, rect.width.isFinite, rect.height.isFinite
                else { break }
                let request = ImageRequest(
                    source: source,
                    preserveAspectRatio: preserveAspectRatio,
                    subregion: rect,
                    hasX: subregion?.x != nil,
                    hasY: subregion?.y != nil
                )
                let resolvedLayer: [SIMD4<Float>]?
                if let layer = images?(request), layer.count == count {
                    resolvedLayer = layer
                } else {
                    resolvedLayer = embeddedImageLayer(for: request, width: width, height: height)
                }
                guard let resolvedLayer, resolvedLayer.count == count else { break }
                copyRegion(from: resolvedLayer, into: &output, width: width, clip: clip)

            case .convolveMatrix(
                let input,
                let orderX,
                let orderY,
                let kernel,
                let explicitDivisor,
                let bias,
                let rawTargetX,
                let rawTargetY,
                let edgeMode,
                let kernelUnitLengthX,
                let kernelUnitLengthY,
                let preserveAlpha,
                let subregion,
                let result
            ):
                resultName = result
                let clip = clipBounds(for: subregion)
                currentBounds = clip
                guard clip.x0 < clip.x1 && clip.y0 < clip.y1 else { break }
                let src = resolve(input, as: space)
                // Cap per-axis kernel order to prevent untrusted inputs from exhausting CPU/memory.
                guard orderX >= 1, orderY >= 1, orderX <= 256, orderY <= 256,
                    kernel.count == orderX * orderY,
                    kernel.allSatisfy(\.isFinite),
                    bias.isFinite
                else {
                    copyRegion(from: src, into: &output, width: width, clip: clip)
                    break
                }
                let tx = rawTargetX ?? (orderX / 2)
                let ty = rawTargetY ?? (orderY / 2)
                guard (0..<orderX).contains(tx), (0..<orderY).contains(ty) else {
                    copyRegion(from: src, into: &output, width: width, clip: clip)
                    break
                }
                let divisor: Float
                if let explicitDivisor {
                    guard explicitDivisor.isFinite, explicitDivisor != 0 else {
                        copyRegion(from: src, into: &output, width: width, clip: clip)
                        break
                    }
                    divisor = explicitDivisor
                } else {
                    let sum = kernel.reduce(Float(0), +)
                    divisor = (sum == 0 || !sum.isFinite) ? 1 : sum
                }
                let inputBounds = resolveBounds(input)
                if edgeMode != .none, inputBounds.x0 >= inputBounds.x1 || inputBounds.y0 >= inputBounds.y1 {
                    break
                }
                let stepX = resolvedKernelStep(kernelUnitLengthX, unit: unitX)
                let stepY = resolvedKernelStep(kernelUnitLengthY, unit: unitY)
                let useUnitStep = stepX == 1.0 && stepY == 1.0
                let bx0 = inputBounds.x0
                let by0 = inputBounds.y0
                let bx1 = inputBounds.x1
                let by1 = inputBounds.y1
                let bw = bx1 - bx0
                let bh = by1 - by0
                for y in clip.y0..<clip.y1 {
                    let row = y * width
                    for x in clip.x0..<clip.x1 {
                        var sum = SIMD4<Float>.zero
                        if useUnitStep {
                            for ky in 0..<orderY {
                                // W3C Filter Effects 1 §15.13 rotates the convolution kernel by 180°.
                                let kernelRow = (orderY - 1 - ky) * orderX
                                var sy = y + ky - ty
                                switch edgeMode {
                                case .duplicate:
                                    sy = max(by0, min(by1 - 1, sy))
                                case .wrap:
                                    sy = by0 + (((sy - by0) % bh) + bh) % bh
                                case .none:
                                    if sy < 0 || sy >= height { continue }
                                }
                                let srcRow = sy * width
                                for kx in 0..<orderX {
                                    let w = kernel[kernelRow + (orderX - 1 - kx)]
                                    guard w != 0 else { continue }
                                    var sx = x + kx - tx
                                    switch edgeMode {
                                    case .duplicate:
                                        sx = max(bx0, min(bx1 - 1, sx))
                                    case .wrap:
                                        sx = bx0 + (((sx - bx0) % bw) + bw) % bw
                                    case .none:
                                        if sx < 0 || sx >= width { continue }
                                    }
                                    let p = src[srcRow + sx]
                                    if preserveAlpha {
                                        if p.w > 0 {
                                            sum.x += (p.x / p.w) * w
                                            sum.y += (p.y / p.w) * w
                                            sum.z += (p.z / p.w) * w
                                        }
                                    } else {
                                        sum += p * w
                                    }
                                }
                            }
                        } else {
                            for ky in 0..<orderY {
                                let kernelRow = (orderY - 1 - ky) * orderX
                                let sy = Double(y) + Double(ky - ty) * stepY
                                for kx in 0..<orderX {
                                    let w = kernel[kernelRow + (orderX - 1 - kx)]
                                    guard w != 0 else { continue }
                                    let sx = Double(x) + Double(kx - tx) * stepX
                                    let p = sampleBilinearRGBAWithEdgeMode(
                                        src,
                                        width: width,
                                        height: height,
                                        bounds: inputBounds,
                                        x: sx,
                                        y: sy,
                                        edgeMode: edgeMode
                                    )
                                    if preserveAlpha {
                                        if p.w > 0 {
                                            sum.x += (p.x / p.w) * w
                                            sum.y += (p.y / p.w) * w
                                            sum.z += (p.z / p.w) * w
                                        }
                                    } else {
                                        sum += p * w
                                    }
                                }
                            }
                        }
                        if preserveAlpha {
                            let origA = src[row + x].w
                            let r = min(Float(1), max(Float(0), sum.x / divisor + bias))
                            let g = min(Float(1), max(Float(0), sum.y / divisor + bias))
                            let b = min(Float(1), max(Float(0), sum.z / divisor + bias))
                            output[row + x] = SIMD4(r * origA, g * origA, b * origA, origA)
                        } else {
                            let a = min(Float(1), max(Float(0), sum.w / divisor + bias))
                            let r = min(a, max(Float(0), sum.x / divisor + bias))
                            let g = min(a, max(Float(0), sum.y / divisor + bias))
                            let b = min(a, max(Float(0), sum.z / divisor + bias))
                            output[row + x] = SIMD4(r, g, b, a)
                        }
                    }
                }

            case .componentTransfer(
                let input,
                let redFn,
                let greenFn,
                let blueFn,
                let alphaFn,
                let subregion,
                let result
            ):
                resultName = result
                let clip = clipBounds(for: subregion)
                currentBounds = clip
                guard clip.x0 < clip.x1 && clip.y0 < clip.y1 else { break }
                let src = resolve(input, as: space)
                for y in clip.y0..<clip.y1 {
                    let row = y * width
                    for x in clip.x0..<clip.x1 {
                        let idx = row + x
                        let p = src[idx]
                        let a = min(Float(1), max(Float(0), p.w))
                        let r = a > 0 ? min(Float(1), max(Float(0), p.x / a)) : 0
                        let g = a > 0 ? min(Float(1), max(Float(0), p.y / a)) : 0
                        let b = a > 0 ? min(Float(1), max(Float(0), p.z / a)) : 0
                        let na = applyTransferFunction(a, alphaFn)
                        let nr = applyTransferFunction(r, redFn)
                        let ng = applyTransferFunction(g, greenFn)
                        let nb = applyTransferFunction(b, blueFn)
                        output[idx] = SIMD4(nr * na, ng * na, nb * na, na)
                    }
                }

            case .turbulence(
                let turbType,
                let rawFreqX,
                let rawFreqY,
                let numOctaves,
                let seed,
                let stitchTiles,
                let subregion,
                let result
            ):
                resultName = result
                let clip = clipBounds(for: subregion)
                currentBounds = clip
                guard clip.x0 < clip.x1 && clip.y0 < clip.y1 else { break }
                let isFractalNoise = turbType == .fractalNoise
                let validFreqX = rawFreqX.isFinite && rawFreqX > 0 && unitX.isFinite && unitX > 0
                let validFreqY = rawFreqY.isFinite && rawFreqY > 0 && unitY.isFinite && unitY > 0
                let negativeFreq = rawFreqX < 0 || rawFreqY < 0
                if negativeFreq || numOctaves <= 0 {
                    // Invalid/zero octave count: turbulence is transparent; fractalNoise is neutral gray 0.5.
                    let fill =
                        (isFractalNoise && !negativeFreq)
                        ? SIMD4<Float>(0.25, 0.25, 0.25, 0.5)
                        : .zero
                    for y in clip.y0..<clip.y1 {
                        let row = y * width
                        for x in clip.x0..<clip.x1 {
                            output[row + x] = fill
                        }
                    }
                    break
                }
                let originX = primitiveUnits == .objectBoundingBox ? referenceBox.minX : userOrigin.x
                let originY = primitiveUnits == .objectBoundingBox ? referenceBox.minY : userOrigin.y
                var baseFreqX = validFreqX ? rawFreqX / unitX : 0
                var baseFreqY = validFreqY ? rawFreqY / unitY : 0

                // Resolve the tile rectangle in primitive coordinate space for stitchTiles.
                var tileRect = localRegion
                if let subregion {
                    let isBBox = primitiveUnits == .objectBoundingBox
                    let tx =
                        subregion.x.map {
                            (isBBox ? referenceBox.minX + $0 * referenceBox.width : userOrigin.x + $0 * scale)
                                - surfaceBounds.minX
                        } ?? localRegion.minX
                    let ty =
                        subregion.y.map {
                            (isBBox
                                ? referenceBox.minY + $0 * referenceBox.height : userOrigin.y + $0 * scale)
                                - surfaceBounds.minY
                        } ?? localRegion.minY
                    let tw =
                        subregion.width.map { isBBox ? $0 * referenceBox.width : $0 * scale }
                        ?? localRegion.width
                    let th =
                        subregion.height.map { isBBox ? $0 * referenceBox.height : $0 * scale }
                        ?? localRegion.height
                    tileRect = CGRect(x: tx, y: ty, width: tw, height: th)
                }

                var stitchInfo: TurbulenceGenerator.StitchInfo?
                if stitchTiles, tileRect.width.isFinite, tileRect.height.isFinite,
                    tileRect.width > 0, tileRect.height > 0
                {
                    let tileW = tileRect.width
                    let tileH = tileRect.height
                    let tileX = tileRect.minX + surfaceBounds.minX - originX
                    let tileY = tileRect.minY + surfaceBounds.minY - originY
                    if baseFreqX > 0 {
                        let lo = floor(tileW * baseFreqX) / tileW
                        let hi = ceil(tileW * baseFreqX) / tileW
                        baseFreqX = (lo > 0 && baseFreqX / lo < hi / baseFreqX) ? lo : hi
                    }
                    if baseFreqY > 0 {
                        let lo = floor(tileH * baseFreqY) / tileH
                        let hi = ceil(tileH * baseFreqY) / tileH
                        baseFreqY = (lo > 0 && baseFreqY / lo < hi / baseFreqY) ? lo : hi
                    }
                    let widthVal = (tileW * baseFreqX + 0.5).rounded(.towardZero)
                    let heightVal = (tileH * baseFreqY + 0.5).rounded(.towardZero)
                    let wrapXVal = (tileX * baseFreqX + Double(TurbulenceGenerator.perlinN) + widthVal)
                        .rounded(.towardZero)
                    let wrapYVal = (tileY * baseFreqY + Double(TurbulenceGenerator.perlinN) + heightVal)
                        .rounded(.towardZero)
                    // Guard against integer overflow when tile * baseFrequency is extreme.
                    let maxStitch = Double(1 << 24)
                    if widthVal.isFinite, heightVal.isFinite, wrapXVal.isFinite, wrapYVal.isFinite,
                        widthVal >= 0, heightVal >= 0, widthVal < maxStitch, heightVal < maxStitch,
                        abs(wrapXVal) < maxStitch, abs(wrapYVal) < maxStitch
                    {
                        stitchInfo = TurbulenceGenerator.StitchInfo(
                            width: Int64(widthVal),
                            height: Int64(heightVal),
                            wrapX: Int64(wrapXVal),
                            wrapY: Int64(wrapYVal)
                        )
                    }
                }

                let generator = TurbulenceGenerator(seed: seed)
                // Cap octave accumulation once amplitude contribution drops below 1e-6 (sub-20-bit).
                let maxOctaves = min(numOctaves, 20)
                for y in clip.y0..<clip.y1 {
                    let row = y * width
                    let py = surfaceBounds.minY + Double(y) - originY
                    for x in clip.x0..<clip.x1 {
                        let px = surfaceBounds.minX + Double(x) - originX
                        var sum = SIMD4<Double>.zero
                        var ratio = 1.0
                        var fx = baseFreqX
                        var fy = baseFreqY
                        var stitch = stitchInfo
                        for _ in 0..<maxOctaves {
                            guard fx.isFinite, fy.isFinite else { break }
                            let vx = px * fx
                            let vy = py * fy
                            guard vx.isFinite, vy.isFinite else { break }
                            let n = generator.noise2(x: vx, y: vy, stitch: stitch)
                            if isFractalNoise {
                                sum += n / ratio
                            } else {
                                sum += simd_abs(n) / ratio
                            }
                            fx *= 2
                            fy *= 2
                            ratio *= 2
                            if var s = stitch {
                                if s.width < (1 << 30), s.height < (1 << 30),
                                    abs(s.wrapX) < (1 << 30), abs(s.wrapY) < (1 << 30)
                                {
                                    s.width *= 2
                                    s.wrapX = 2 * s.wrapX - TurbulenceGenerator.perlinN
                                    s.height *= 2
                                    s.wrapY = 2 * s.wrapY - TurbulenceGenerator.perlinN
                                    stitch = s
                                } else {
                                    stitch = nil
                                }
                            }
                        }
                        let rgba: SIMD4<Double> =
                            isFractalNoise ? (sum + SIMD4(repeating: 1)) * 0.5 : sum
                        let clamped = simd_clamp(rgba, .zero, .one)
                        let r = Float(clamped.x)
                        let g = Float(clamped.y)
                        let b = Float(clamped.z)
                        let a = Float(clamped.w)
                        output[row + x] = SIMD4(r * a, g * a, b * a, a)
                    }
                }

            case .displacementMap(
                let input1,
                let input2,
                let scaleFactor,
                let xChannel,
                let yChannel,
                let subregion,
                let result
            ):
                resultName = result
                let clip = clipBounds(for: subregion)
                currentBounds = clip
                guard clip.x0 < clip.x1 && clip.y0 < clip.y1 else { break }
                // Filter Effects 1 §9.13: `color-interpolation-filters` applies only to `in2`;
                // `in` remains in its current color space.
                let src1 = resolveRaw(input1)
                outputSpace = src1.colorSpace
                let src2 = resolve(input2, as: space)
                let sx = scaleFactor * unitX
                let sy = scaleFactor * unitY
                guard sx.isFinite, sy.isFinite, sx != 0 || sy != 0 else {
                    copyRegion(from: src1.pixels, into: &output, width: width, clip: clip)
                    break
                }
                for y in clip.y0..<clip.y1 {
                    let row = y * width
                    for x in clip.x0..<clip.x1 {
                        let mapPixel = src2[row + x]
                        let xc = colorChannelValue(mapPixel, xChannel)
                        let yc = colorChannelValue(mapPixel, yChannel)
                        let sampleX = Double(x) + sx * Double(xc - 0.5)
                        let sampleY = Double(y) + sy * Double(yc - 0.5)
                        guard sampleX.isFinite, sampleY.isFinite,
                            sampleX >= -1, sampleX < Double(width),
                            sampleY >= -1, sampleY < Double(height)
                        else { continue }
                        output[row + x] = sampleBilinearRGBA(
                            src1.pixels,
                            width: width,
                            height: height,
                            x: sampleX,
                            y: sampleY
                        )
                    }
                }

            case .diffuseLighting(
                let input,
                let surfaceScale,
                let diffuseConstant,
                let lightingColor,
                let light,
                let kernelUnitLengthX,
                let kernelUnitLengthY,
                let subregion,
                let result
            ):
                resultName = result
                let clip = clipBounds(for: subregion)
                currentBounds = clip
                guard clip.x0 < clip.x1 && clip.y0 < clip.y1 else { break }
                guard let light else { break }
                let src = resolveRaw(input).pixels
                let originX = primitiveUnits == .objectBoundingBox ? referenceBox.minX : userOrigin.x
                let originY = primitiveUnits == .objectBoundingBox ? referenceBox.minY : userOrigin.y
                let unitZ =
                    primitiveUnits == .objectBoundingBox
                    ? sqrt((unitX * unitX + unitY * unitY) * 0.5)
                    : scale
                let effectiveLighting =
                    space == .linearRGB ? sRGBToLinearColor(lightingColor) : lightingColor
                let kernelStep = SIMD2(
                    resolvedKernelStep(kernelUnitLengthX, unit: unitX),
                    resolvedKernelStep(kernelUnitLengthY, unit: unitY)
                )
                evaluateSVGLighting(
                    src: src,
                    output: &output,
                    width: width,
                    height: height,
                    clip: clip,
                    surfaceBounds: surfaceBounds,
                    origin: CGPoint(x: originX, y: originY),
                    unit: SIMD3(unitX, unitY, unitZ),
                    heightScale: surfaceScale * scale,
                    kernelStep: kernelStep,
                    lightingColor: effectiveLighting,
                    light: light,
                    mode: .diffuse(constant: diffuseConstant)
                )

            case .specularLighting(
                let input,
                let surfaceScale,
                let specularConstant,
                let specularExponent,
                let lightingColor,
                let light,
                let kernelUnitLengthX,
                let kernelUnitLengthY,
                let subregion,
                let result
            ):
                resultName = result
                let clip = clipBounds(for: subregion)
                currentBounds = clip
                guard clip.x0 < clip.x1 && clip.y0 < clip.y1 else { break }
                guard let light else { break }
                let src = resolveRaw(input).pixels
                let originX = primitiveUnits == .objectBoundingBox ? referenceBox.minX : userOrigin.x
                let originY = primitiveUnits == .objectBoundingBox ? referenceBox.minY : userOrigin.y
                let unitZ =
                    primitiveUnits == .objectBoundingBox
                    ? sqrt((unitX * unitX + unitY * unitY) * 0.5)
                    : scale
                let effectiveLighting =
                    space == .linearRGB ? sRGBToLinearColor(lightingColor) : lightingColor
                let kernelStep = SIMD2(
                    resolvedKernelStep(kernelUnitLengthX, unit: unitX),
                    resolvedKernelStep(kernelUnitLengthY, unit: unitY)
                )
                evaluateSVGLighting(
                    src: src,
                    output: &output,
                    width: width,
                    height: height,
                    clip: clip,
                    surfaceBounds: surfaceBounds,
                    origin: CGPoint(x: originX, y: originY),
                    unit: SIMD3(unitX, unitY, unitZ),
                    heightScale: surfaceScale * scale,
                    kernelStep: kernelStep,
                    lightingColor: effectiveLighting,
                    light: light,
                    mode: .specular(constant: specularConstant, exponent: specularExponent)
                )
            }

            let stepBuffer = FilterBuffer(pixels: output, colorSpace: outputSpace)
            previous = stepBuffer
            previousBounds = currentBounds
            if let resultName, !resultName.isEmpty {
                named[resultName] = stepBuffer
                namedBounds[resultName] = currentBounds
            }
        }

        if let final = previous {
            buffer = convertPremultipliedPixels(final.pixels, from: final.colorSpace, to: .sRGB)
        } else {
            buffer = [SIMD4<Float>](repeating: .zero, count: count)
        }
    }
}

/// Filter Effects 1 §12 sRGB EOTF (IEC 61966-2-1).
@inline(__always)
private func sRGBToLinearChannel(_ value: Float) -> Float {
    guard value.isFinite, value > 0 else { return 0 }
    if value >= 1 { return 1 }
    return value <= 0.04045 ? value / 12.92 : powf((value + 0.055) / 1.055, 2.4)
}

/// Inverse sRGB EOTF (IEC 61966-2-1).
@inline(__always)
private func linearToSRGBChannel(_ value: Float) -> Float {
    guard value.isFinite, value > 0 else { return 0 }
    if value >= 1 { return 1 }
    return value <= 0.0031308 ? value * 12.92 : 1.055 * powf(value, 1.0 / 2.4) - 0.055
}

/// Converts an unpremultiplied sRGB CSS color into unpremultiplied linearRGB, preserving alpha.
@inline(__always)
private func sRGBToLinearColor(_ color: Color) -> Color {
    Color(
        sRGBToLinearChannel(color.x),
        sRGBToLinearChannel(color.y),
        sRGBToLinearChannel(color.z),
        color.w.isFinite ? min(Float(1), max(Float(0), color.w)) : 0
    )
}

/// Converts a premultiplied RGBA pixel buffer between sRGB and linearRGB, preserving alpha.
private func convertPremultipliedPixels(
    _ pixels: [SIMD4<Float>],
    from source: SVGFilterGraph.ColorSpace,
    to destination: SVGFilterGraph.ColorSpace
) -> [SIMD4<Float>] {
    guard source != destination else { return pixels }
    let toLinear = destination == .linearRGB
    var result = [SIMD4<Float>](repeating: .zero, count: pixels.count)
    for i in pixels.indices {
        let p = pixels[i]
        guard p.w.isFinite, p.w > 0 else { continue }
        let a = min(Float(1), p.w)
        let invA = 1 / a
        let ur = p.x * invA
        let ug = p.y * invA
        let ub = p.z * invA
        let cr = toLinear ? sRGBToLinearChannel(ur) : linearToSRGBChannel(ur)
        let cg = toLinear ? sRGBToLinearChannel(ug) : linearToSRGBChannel(ug)
        let cb = toLinear ? sRGBToLinearChannel(ub) : linearToSRGBChannel(ub)
        result[i] = SIMD4(cr * a, cg * a, cb * a, a)
    }
    return result
}

private func copyRegion(
    from source: [SIMD4<Float>],
    into destination: inout [SIMD4<Float>],
    width: Int,
    clip: (x0: Int, y0: Int, x1: Int, y1: Int)
) {
    for y in clip.y0..<clip.y1 {
        let row = y * width
        for x in clip.x0..<clip.x1 {
            destination[row + x] = source[row + x]
        }
    }
}

private func clampedSVGBlurSigma(_ value: Double, dimension: Int) -> Double {
    guard value.isFinite, value > 0, dimension > 0 else { return 0 }
    return min(value, Double(dimension) * 2)
}

private func svgBoxWindows(sigma: Double) -> [(left: Int, right: Int)] {
    let d = max(1, Int(floor(sigma * 3.0 * sqrt(2.0 * .pi) / 4.0 + 0.5)))
    let half = d / 2
    return d % 2 == 1
        ? [(half, half), (half, half), (half, half)] : [(half, half - 1), (half - 1, half), (half, half)]
}

/// Converts an optional `kernelUnitLength` component in `primitiveUnits` to surface pixels.
@inline(__always)
private func resolvedKernelStep(_ raw: Double?, unit: Double) -> Double {
    guard let raw, raw.isFinite, raw > 0, unit.isFinite, unit > 0 else { return 1.0 }
    let step = raw * unit
    guard step.isFinite, step > 0 else { return 1.0 }
    return max(1e-6, min(step, 1e9))
}

@inline(__always)
private func mapEdgeIndex(
    _ coord: Int,
    min lower: Int,
    max upper: Int,
    mode: SVGFilterGraph.EdgeMode
) -> Int {
    switch mode {
    case .duplicate:
        return Swift.max(lower, Swift.min(upper - 1, coord))
    case .wrap:
        let span = upper - lower
        return lower + (((coord - lower) % span) + span) % span
    case .none:
        return coord
    }
}

/// Evaluates `<feGaussianBlur>` for `edgeMode="duplicate"` and `edgeMode="wrap"` over `inputBounds`.
private func svgSeparableBlurRGBAWithEdgeMode(
    source: [SIMD4<Float>],
    output: inout [SIMD4<Float>],
    width: Int,
    height: Int,
    clip: (x0: Int, y0: Int, x1: Int, y1: Int),
    inputBounds: (x0: Int, y0: Int, x1: Int, y1: Int),
    sigmaX: Double,
    sigmaY: Double,
    edgeMode: SVGFilterGraph.EdgeMode
) {
    var scratch = sigmaX > 0 && sigmaY > 0 ? [SIMD4<Float>](repeating: .zero, count: width * height) : []

    if sigmaX > 0 {
        let yStart = sigmaY > 0 ? inputBounds.y0 : clip.y0
        let yEnd = sigmaY > 0 ? inputBounds.y1 : clip.y1
        if sigmaX <= directGaussianMaxSigma {
            let weights = gaussianWeights(sigma: sigmaX)
            let radius = weights.count - 1
            let w0 = weights[0]
            for y in yStart..<yEnd {
                let row = y * width
                for x in clip.x0..<clip.x1 {
                    let cx = mapEdgeIndex(x, min: inputBounds.x0, max: inputBounds.x1, mode: edgeMode)
                    var sum = source[row + cx] * w0
                    for k in 1...radius {
                        let w = weights[k]
                        let lx = mapEdgeIndex(x - k, min: inputBounds.x0, max: inputBounds.x1, mode: edgeMode)
                        let rx = mapEdgeIndex(x + k, min: inputBounds.x0, max: inputBounds.x1, mode: edgeMode)
                        sum += (source[row + lx] + source[row + rx]) * w
                    }
                    if sigmaY > 0 {
                        scratch[row + x] = sum
                    } else {
                        output[row + x] = sum
                    }
                }
            }
        } else {
            let passes = svgBoxWindows(sigma: sigmaX)
            let pad = max(passes.reduce(0) { $0 + $1.left }, passes.reduce(0) { $0 + $1.right })
            let clipW = clip.x1 - clip.x0
            let lineLen = clipW + 2 * pad
            var line = [SIMD4<Float>](repeating: .zero, count: lineLen)
            var out = line
            for y in yStart..<yEnd {
                let row = y * width
                for i in 0..<lineLen {
                    let cx = mapEdgeIndex(
                        clip.x0 - pad + i,
                        min: inputBounds.x0,
                        max: inputBounds.x1,
                        mode: edgeMode
                    )
                    line[i] = source[row + cx]
                }
                for (left, right) in passes {
                    svgBoxLineRGBA(
                        input: line,
                        output: &out,
                        count: lineLen,
                        left: left,
                        right: right
                    )
                    swap(&line, &out)
                }
                if sigmaY > 0 {
                    for dx in 0..<clipW { scratch[row + clip.x0 + dx] = line[pad + dx] }
                } else {
                    for dx in 0..<clipW { output[row + clip.x0 + dx] = line[pad + dx] }
                }
            }
        }
    }

    if sigmaY > 0 {
        let vSrc = sigmaX > 0 ? scratch : source
        if sigmaY <= directGaussianMaxSigma {
            let weights = gaussianWeights(sigma: sigmaY)
            let radius = weights.count - 1
            let w0 = weights[0]
            for y in clip.y0..<clip.y1 {
                let row = y * width
                let cy = mapEdgeIndex(y, min: inputBounds.y0, max: inputBounds.y1, mode: edgeMode) * width
                for x in clip.x0..<clip.x1 {
                    var sum = vSrc[cy + x] * w0
                    for k in 1...radius {
                        let w = weights[k]
                        let ty = mapEdgeIndex(y - k, min: inputBounds.y0, max: inputBounds.y1, mode: edgeMode)
                        let by = mapEdgeIndex(y + k, min: inputBounds.y0, max: inputBounds.y1, mode: edgeMode)
                        sum += (vSrc[ty * width + x] + vSrc[by * width + x]) * w
                    }
                    output[row + x] = sum
                }
            }
        } else {
            let passes = svgBoxWindows(sigma: sigmaY)
            let pad = max(passes.reduce(0) { $0 + $1.left }, passes.reduce(0) { $0 + $1.right })
            let clipH = clip.y1 - clip.y0
            let lineLen = clipH + 2 * pad
            var line = [SIMD4<Float>](repeating: .zero, count: lineLen)
            var out = line
            for x in clip.x0..<clip.x1 {
                for i in 0..<lineLen {
                    let cy = mapEdgeIndex(
                        clip.y0 - pad + i,
                        min: inputBounds.y0,
                        max: inputBounds.y1,
                        mode: edgeMode
                    )
                    line[i] = vSrc[cy * width + x]
                }
                for (left, right) in passes {
                    svgBoxLineRGBA(
                        input: line,
                        output: &out,
                        count: lineLen,
                        left: left,
                        right: right
                    )
                    swap(&line, &out)
                }
                for dy in 0..<clipH { output[(clip.y0 + dy) * width + x] = line[pad + dy] }
            }
        }
    }
}

private func sampleBilinearRGBAWithEdgeMode(
    _ buffer: [SIMD4<Float>],
    width: Int,
    height: Int,
    bounds: (x0: Int, y0: Int, x1: Int, y1: Int),
    x: Double,
    y: Double,
    edgeMode: SVGFilterGraph.EdgeMode
) -> SIMD4<Float> {
    guard x.isFinite, y.isFinite else { return .zero }

    func axisTaps(
        _ coord: Double,
        lower: Int,
        upper: Int,
        limit: Int
    ) -> (i0: Int, i1: Int, frac: Float)? {
        switch edgeMode {
        case .duplicate:
            let clamped = min(Double(upper - 1), max(Double(lower), coord))
            let i0 = Int(floor(clamped))
            let i1 = min(upper - 1, i0 + 1)
            return (i0, i1, Float(clamped - Double(i0)))
        case .wrap:
            let span = upper - lower
            var rel = (coord - Double(lower)).truncatingRemainder(dividingBy: Double(span))
            if rel < 0 { rel += Double(span) }
            let i0Rel = min(span - 1, max(0, Int(floor(rel))))
            let i1Rel = (i0Rel + 1) % span
            return (lower + i0Rel, lower + i1Rel, Float(rel - Double(i0Rel)))
        case .none:
            guard coord > -1, coord < Double(limit) else { return nil }
            let i0 = Int(floor(coord))
            return (i0, i0 + 1, Float(coord - Double(i0)))
        }
    }

    guard let tx = axisTaps(x, lower: bounds.x0, upper: bounds.x1, limit: width),
        let ty = axisTaps(y, lower: bounds.y0, upper: bounds.y1, limit: height)
    else { return .zero }

    @inline(__always)
    func fetch(_ ix: Int, _ iy: Int) -> SIMD4<Float> {
        guard ix >= 0, ix < width, iy >= 0, iy < height else { return .zero }
        return buffer[iy * width + ix]
    }

    let wx0 = 1 - tx.frac
    let wy0 = 1 - ty.frac
    var result = fetch(tx.i0, ty.i0) * (wx0 * wy0)
    if tx.frac > 0 { result += fetch(tx.i1, ty.i0) * (tx.frac * wy0) }
    if ty.frac > 0 { result += fetch(tx.i0, ty.i1) * (wx0 * ty.frac) }
    if tx.frac > 0 && ty.frac > 0 { result += fetch(tx.i1, ty.i1) * (tx.frac * ty.frac) }
    return result
}

private func svgSeparableBlurRGBA(
    _ buffer: inout [SIMD4<Float>],
    width: Int,
    height: Int,
    sigmaX: Double,
    sigmaY: Double
) {
    var scratch = buffer
    if sigmaX > 0 {
        if sigmaX <= directGaussianMaxSigma {
            let weights = gaussianWeights(sigma: sigmaX)
            let radius = weights.count - 1
            let w0 = weights[0]
            for y in 0..<height {
                let row = y * width
                for x in 0..<width {
                    var sum = buffer[row + x] * w0
                    for k in 1...radius {
                        let w = weights[k]
                        if x - k >= 0 { sum += buffer[row + x - k] * w }
                        if x + k < width { sum += buffer[row + x + k] * w }
                    }
                    scratch[row + x] = sum
                }
            }
        } else {
            let passes = svgBoxWindows(sigma: sigmaX)
            let pad = min(passes[1].left + passes[2].left, width * 2)
            var line = [SIMD4<Float>](repeating: .zero, count: width + 2 * pad)
            var out = line
            for y in 0..<height {
                let row = y * width
                for i in 0..<pad { line[i] = .zero }
                for x in 0..<width { line[pad + x] = buffer[row + x] }
                for i in (pad + width)..<(width + 2 * pad) { line[i] = .zero }
                for (left, right) in passes {
                    svgBoxLineRGBA(
                        input: line,
                        output: &out,
                        count: width + 2 * pad,
                        left: left,
                        right: right
                    )
                    swap(&line, &out)
                }
                for x in 0..<width { scratch[row + x] = line[pad + x] }
            }
        }
        swap(&buffer, &scratch)
    }

    if sigmaY > 0 {
        if sigmaY <= directGaussianMaxSigma {
            let weights = gaussianWeights(sigma: sigmaY)
            let radius = weights.count - 1
            let w0 = weights[0]
            for y in 0..<height {
                let row = y * width
                for x in 0..<width {
                    var sum = buffer[row + x] * w0
                    for k in 1...radius {
                        let w = weights[k]
                        if y - k >= 0 { sum += buffer[(y - k) * width + x] * w }
                        if y + k < height { sum += buffer[(y + k) * width + x] * w }
                    }
                    scratch[row + x] = sum
                }
            }
        } else {
            let passes = svgBoxWindows(sigma: sigmaY)
            let pad = min(passes[1].left + passes[2].left, height * 2)
            var line = [SIMD4<Float>](repeating: .zero, count: height + 2 * pad)
            var out = line
            for x in 0..<width {
                for i in 0..<pad { line[i] = .zero }
                for y in 0..<height { line[pad + y] = buffer[y * width + x] }
                for i in (pad + height)..<(height + 2 * pad) { line[i] = .zero }
                for (left, right) in passes {
                    svgBoxLineRGBA(
                        input: line,
                        output: &out,
                        count: height + 2 * pad,
                        left: left,
                        right: right
                    )
                    swap(&line, &out)
                }
                for y in 0..<height { scratch[y * width + x] = line[pad + y] }
            }
        }
        swap(&buffer, &scratch)
    }
}

private func svgSeparableBlurAlpha(
    _ buffer: inout [Float],
    width: Int,
    height: Int,
    sigmaX: Double,
    sigmaY: Double
) {
    var scratch = buffer
    if sigmaX > 0 {
        if sigmaX <= directGaussianMaxSigma {
            let weights = gaussianWeights(sigma: sigmaX)
            let radius = weights.count - 1
            let w0 = weights[0]
            for y in 0..<height {
                let row = y * width
                for x in 0..<width {
                    var sum = buffer[row + x] * w0
                    for k in 1...radius {
                        let w = weights[k]
                        if x - k >= 0 { sum += buffer[row + x - k] * w }
                        if x + k < width { sum += buffer[row + x + k] * w }
                    }
                    scratch[row + x] = sum
                }
            }
        } else {
            let passes = svgBoxWindows(sigma: sigmaX)
            let pad = min(passes[1].left + passes[2].left, width * 2)
            var line = [Float](repeating: 0, count: width + 2 * pad)
            var out = line
            for y in 0..<height {
                let row = y * width
                for i in 0..<pad { line[i] = 0 }
                for x in 0..<width { line[pad + x] = buffer[row + x] }
                for i in (pad + width)..<(width + 2 * pad) { line[i] = 0 }
                for (left, right) in passes {
                    svgBoxLineAlpha(
                        input: line,
                        output: &out,
                        count: width + 2 * pad,
                        left: left,
                        right: right
                    )
                    swap(&line, &out)
                }
                for x in 0..<width { scratch[row + x] = line[pad + x] }
            }
        }
        swap(&buffer, &scratch)
    }

    if sigmaY > 0 {
        if sigmaY <= directGaussianMaxSigma {
            let weights = gaussianWeights(sigma: sigmaY)
            let radius = weights.count - 1
            let w0 = weights[0]
            for y in 0..<height {
                let row = y * width
                for x in 0..<width {
                    var sum = buffer[row + x] * w0
                    for k in 1...radius {
                        let w = weights[k]
                        if y - k >= 0 { sum += buffer[(y - k) * width + x] * w }
                        if y + k < height { sum += buffer[(y + k) * width + x] * w }
                    }
                    scratch[row + x] = sum
                }
            }
        } else {
            let passes = svgBoxWindows(sigma: sigmaY)
            let pad = min(passes[1].left + passes[2].left, height * 2)
            var line = [Float](repeating: 0, count: height + 2 * pad)
            var out = line
            for x in 0..<width {
                for i in 0..<pad { line[i] = 0 }
                for y in 0..<height { line[pad + y] = buffer[y * width + x] }
                for i in (pad + height)..<(height + 2 * pad) { line[i] = 0 }
                for (left, right) in passes {
                    svgBoxLineAlpha(
                        input: line,
                        output: &out,
                        count: height + 2 * pad,
                        left: left,
                        right: right
                    )
                    swap(&line, &out)
                }
                for y in 0..<height { scratch[y * width + x] = line[pad + y] }
            }
        }
        swap(&buffer, &scratch)
    }
}

private func svgBoxLineRGBA(
    input: [SIMD4<Float>],
    output: inout [SIMD4<Float>],
    count: Int,
    left: Int,
    right: Int
) {
    let invWidth = 1.0 / Double(left + right + 1)
    var sum = SIMD4<Double>.zero
    for j in 0...min(right, count - 1) { sum += SIMD4<Double>(input[j]) }
    for i in 0..<count {
        output[i] = SIMD4<Float>(sum * invWidth)
        let leaving = i - left
        if leaving >= 0 && leaving < count { sum -= SIMD4<Double>(input[leaving]) }
        let entering = i + right + 1
        if entering >= 0 && entering < count { sum += SIMD4<Double>(input[entering]) }
    }
}

private func svgBoxLineAlpha(
    input: [Float],
    output: inout [Float],
    count: Int,
    left: Int,
    right: Int
) {
    let invWidth = 1.0 / Double(left + right + 1)
    var sum = 0.0
    for j in 0...min(right, count - 1) { sum += Double(input[j]) }
    for i in 0..<count {
        output[i] = Float(sum * invWidth)
        let leaving = i - left
        if leaving >= 0 && leaving < count { sum -= Double(input[leaving]) }
        let entering = i + right + 1
        if entering >= 0 && entering < count { sum += Double(input[entering]) }
    }
}

private func sampleBilinearRGBA(
    _ buffer: [SIMD4<Float>],
    width: Int,
    height: Int,
    x: Double,
    y: Double
) -> SIMD4<Float> {
    let x0 = Int(floor(x))
    let y0 = Int(floor(y))
    let fx = Float(x - Double(x0))
    let fy = Float(y - Double(y0))
    let wx0 = 1 - fx
    let wy0 = 1 - fy
    var result = SIMD4<Float>.zero
    if y0 >= 0 && y0 < height {
        let r0 = y0 * width
        if x0 >= 0 && x0 < width { result += buffer[r0 + x0] * (wx0 * wy0) }
        if x0 + 1 >= 0 && x0 + 1 < width { result += buffer[r0 + x0 + 1] * (fx * wy0) }
    }
    if y0 + 1 >= 0 && y0 + 1 < height {
        let r1 = (y0 + 1) * width
        if x0 >= 0 && x0 < width { result += buffer[r1 + x0] * (wx0 * fy) }
        if x0 + 1 >= 0 && x0 + 1 < width { result += buffer[r1 + x0 + 1] * (fx * fy) }
    }
    return result
}

private func sampleBilinearAlpha(
    _ buffer: [Float],
    width: Int,
    height: Int,
    x: Double,
    y: Double
) -> Float {
    let x0 = Int(floor(x))
    let y0 = Int(floor(y))
    let fx = Float(x - Double(x0))
    let fy = Float(y - Double(y0))
    let wx0 = 1 - fx
    let wy0 = 1 - fy
    var result: Float = 0
    if y0 >= 0 && y0 < height {
        let r0 = y0 * width
        if x0 >= 0 && x0 < width { result += buffer[r0 + x0] * (wx0 * wy0) }
        if x0 + 1 >= 0 && x0 + 1 < width { result += buffer[r0 + x0 + 1] * (fx * wy0) }
    }
    if y0 + 1 >= 0 && y0 + 1 < height {
        let r1 = (y0 + 1) * width
        if x0 >= 0 && x0 < width { result += buffer[r1 + x0] * (wx0 * fy) }
        if x0 + 1 >= 0 && x0 + 1 < width { result += buffer[r1 + x0 + 1] * (fx * fy) }
    }
    return result
}

private func svgCompositePixel(
    i1: SIMD4<Float>,
    i2: SIMD4<Float>,
    op: SVGFilterGraph.CompositeOperator
) -> SIMD4<Float> {
    switch op {
    case .over:
        return i1 + i2 * (1 - i1.w)
    case .in:
        return i1 * i2.w
    case .out:
        return i1 * (1 - i2.w)
    case .atop:
        return i1 * i2.w + i2 * (1 - i1.w)
    case .xor:
        return i1 * (1 - i2.w) + i2 * (1 - i1.w)
    case .lighter:
        let alpha = min(Float(1), i1.w + i2.w)
        return SIMD4(
            min(alpha, i1.x + i2.x),
            min(alpha, i1.y + i2.y),
            min(alpha, i1.z + i2.z),
            alpha
        )
    case .arithmetic(let k1, let k2, let k3, let k4):
        let result = simd_clamp(k1 * i1 * i2 + k2 * i1 + k3 * i2 + SIMD4(repeating: k4), .zero, .one)
        let alpha = result.w
        return SIMD4(min(alpha, result.x), min(alpha, result.y), min(alpha, result.z), alpha)
    }
}

private func svgBlendPixel(
    source: SIMD4<Float>,
    destination: SIMD4<Float>,
    mode: BlendMode
) -> SIMD4<Float> {
    if mode == .plusLighter {
        return simd_clamp(source + destination, .zero, .one)
    }
    if mode == .normal {
        return source + destination * (1 - source.w)
    }
    if source.w <= 0 { return destination }
    if destination.w <= 0 { return source }
    let front = simd_clamp(SIMD3(source.x, source.y, source.z) / source.w, .zero, .one)
    let back = simd_clamp(SIMD3(destination.x, destination.y, destination.z) / destination.w, .zero, .one)
    let blended: SIMD3<Float>
    switch mode {
    case .hue:
        blended = svgWithLuminosity(svgWithSaturation(front, of: back), of: back)
    case .saturation:
        blended = svgWithLuminosity(svgWithSaturation(back, of: front), of: back)
    case .color:
        blended = svgWithLuminosity(front, of: back)
    case .luminosity:
        blended = svgWithLuminosity(back, of: front)
    default:
        blended = SIMD3(
            svgSeparableBlend(back.x, front.x, mode: mode),
            svgSeparableBlend(back.y, front.y, mode: mode),
            svgSeparableBlend(back.z, front.z, mode: mode)
        )
    }
    let srcRGB = SIMD3(source.x, source.y, source.z)
    let dstRGB = SIMD3(destination.x, destination.y, destination.z)
    let color = srcRGB * (1 - destination.w) + dstRGB * (1 - source.w) + source.w * destination.w * blended
    let alpha = source.w + destination.w * (1 - source.w)
    return simd_clamp(SIMD4(color.x, color.y, color.z, alpha), .zero, SIMD4(repeating: alpha))
}

private func svgSeparableBlend(_ back: Float, _ front: Float, mode: BlendMode) -> Float {
    switch mode {
    case .multiply: return back * front
    case .screen: return back + front - back * front
    case .overlay: return svgHardLight(front, back)
    case .darken: return min(back, front)
    case .lighten: return max(back, front)
    case .colorDodge:
        if back <= 0 { return 0 }
        return front >= 1 ? 1 : min(1, back / (1 - front))
    case .colorBurn:
        if back >= 1 { return 1 }
        return front <= 0 ? 0 : 1 - min(1, (1 - back) / front)
    case .hardLight: return svgHardLight(back, front)
    case .softLight:
        if front <= 0.5 { return back - (1 - 2 * front) * back * (1 - back) }
        let curve = back <= 0.25 ? ((16 * back - 12) * back + 4) * back : back.squareRoot()
        return back + (2 * front - 1) * (curve - back)
    case .difference: return abs(back - front)
    case .exclusion: return back + front - 2 * back * front
    case .normal, .hue, .saturation, .color, .luminosity, .plusLighter: return front
    }
}

private func svgHardLight(_ back: Float, _ front: Float) -> Float {
    front <= 0.5 ? 2 * front * back : 1 - 2 * (1 - front) * (1 - back)
}

private func svgLuminosity(_ color: SIMD3<Float>) -> Float {
    simd_dot(color, SIMD3(0.3, 0.59, 0.11))
}

private func svgWithLuminosity(_ color: SIMD3<Float>, of other: SIMD3<Float>) -> SIMD3<Float> {
    var result = color + (svgLuminosity(other) - svgLuminosity(color))
    let lum = svgLuminosity(result)
    let low = result.min()
    let high = result.max()
    if low < 0 { result = lum + (result - lum) * lum / (lum - low) }
    if high > 1 { result = lum + (result - lum) * (1 - lum) / (high - lum) }
    return result
}

private func svgWithSaturation(_ color: SIMD3<Float>, of other: SIMD3<Float>) -> SIMD3<Float> {
    let range = color.max() - color.min()
    return range > 0 ? (color - color.min()) * (other.max() - other.min()) / range : .zero
}

private func applyTransferFunction(
    _ input: Float,
    _ fn: SVGFilterGraph.TransferFunction
) -> Float {
    let c = min(Float(1), max(Float(0), input))
    let raw: Float
    switch fn {
    case .identity:
        return c
    case .table(let values):
        guard !values.isEmpty else { return c }
        let n = values.count - 1
        if n == 0 || c <= 0 {
            raw = values[0]
        } else if c >= 1 {
            raw = values[n]
        } else {
            let scaled = c * Float(n)
            let k = min(n - 1, max(0, Int(floor(scaled))))
            let frac = scaled - Float(k)
            raw = values[k] + frac * (values[k + 1] - values[k])
        }
    case .discrete(let values):
        guard !values.isEmpty else { return c }
        let n = values.count
        if c <= 0 {
            raw = values[0]
        } else if c >= 1 {
            raw = values[n - 1]
        } else {
            let k = min(n - 1, max(0, Int(floor(c * Float(n)))))
            raw = values[k]
        }
    case .linear(let slope, let intercept):
        guard slope.isFinite, intercept.isFinite else { return c }
        raw = slope * c + intercept
    case .gamma(let amplitude, let exponent, let offset):
        guard amplitude.isFinite, exponent.isFinite, offset.isFinite else { return c }
        if c == 0 && exponent < 0 {
            if amplitude == 0 {
                raw = offset
            } else {
                raw = amplitude > 0 ? 1 : 0
            }
        } else {
            raw = Float(Double(amplitude) * pow(Double(c), Double(exponent)) + Double(offset))
        }
    }
    guard !raw.isNaN else { return c }
    return min(Float(1), max(Float(0), raw))
}

private func colorChannelValue(_ pixel: SIMD4<Float>, _ channel: SVGFilterGraph.ColorChannel) -> Float {
    switch channel {
    case .a:
        return min(Float(1), max(Float(0), pixel.w))
    case .r:
        return pixel.w > 0 ? min(Float(1), max(Float(0), pixel.x / pixel.w)) : 0
    case .g:
        return pixel.w > 0 ? min(Float(1), max(Float(0), pixel.y / pixel.w)) : 0
    case .b:
        return pixel.w > 0 ? min(Float(1), max(Float(0), pixel.z / pixel.w)) : 0
    }
}

/// W3C Filter Effects 1 §15.22 Perlin gradient noise generator for `<feTurbulence>`.
private struct TurbulenceGenerator {
    static let randM: Int64 = 2_147_483_647
    static let randA: Int64 = 16_807
    static let randQ: Int64 = 127_773
    static let randR: Int64 = 2_836
    static let bSize = 0x100
    static let bm = 0xff
    static let perlinN: Int64 = 0x1000

    struct StitchInfo {
        var width: Int64
        var height: Int64
        var wrapX: Int64
        var wrapY: Int64
    }

    private let lattice: [Int]
    private let gradient: [[SIMD2<Double>]]

    init(seed rawSeed: Float) {
        let truncated: Int64
        if rawSeed.isFinite {
            let clamped = max(Double(Int32.min), min(Double(Int32.max), Double(rawSeed).rounded(.towardZero)))
            truncated = Int64(clamped)
        } else {
            truncated = 0
        }
        var lSeed = truncated
        if lSeed <= 0 { lSeed = -(lSeed % (Self.randM - 1)) + 1 }
        if lSeed > Self.randM - 1 { lSeed = Self.randM - 1 }

        func nextRandom() -> Int64 {
            var result = Self.randA * (lSeed % Self.randQ) - Self.randR * (lSeed / Self.randQ)
            if result <= 0 { result += Self.randM }
            lSeed = result
            return result
        }

        let tableSize = Self.bSize + Self.bSize + 2
        var grads = [[SIMD2<Double>]](
            repeating: [SIMD2<Double>](repeating: .zero, count: tableSize),
            count: 4
        )
        var lat = [Int](repeating: 0, count: tableSize)

        for k in 0..<4 {
            for i in 0..<Self.bSize {
                lat[i] = i
                var gx: Double
                var gy: Double
                repeat {
                    gx =
                        Double((nextRandom() % Int64(Self.bSize + Self.bSize)) - Int64(Self.bSize))
                        / Double(Self.bSize)
                    gy =
                        Double((nextRandom() % Int64(Self.bSize + Self.bSize)) - Int64(Self.bSize))
                        / Double(Self.bSize)
                } while gx == 0 && gy == 0
                let length = sqrt(gx * gx + gy * gy)
                grads[k][i] = SIMD2(gx / length, gy / length)
            }
        }

        for i in stride(from: Self.bSize - 1, to: 0, by: -1) {
            let k = lat[i]
            let j = Int(nextRandom() % Int64(Self.bSize))
            lat[i] = lat[j]
            lat[j] = k
        }

        for i in 0..<(Self.bSize + 2) {
            lat[Self.bSize + i] = lat[i]
            for k in 0..<4 {
                grads[k][Self.bSize + i] = grads[k][i]
            }
        }

        self.lattice = lat
        self.gradient = grads
    }

    func noise2(x: Double, y: Double, stitch: StitchInfo?) -> SIMD4<Double> {
        let tx = x + Double(Self.perlinN)
        let ty = y + Double(Self.perlinN)
        // Guard against Int64 conversion traps for extreme finite coordinates.
        let maxCoord = Double(1 << 52)
        guard tx.isFinite, ty.isFinite, abs(tx) < maxCoord, abs(ty) < maxCoord else {
            return .zero
        }
        let ix = Int64(floor(tx))
        var bx0 = ix
        var bx1 = bx0 + 1
        let rx0 = tx - Double(ix)
        let rx1 = rx0 - 1.0

        let iy = Int64(floor(ty))
        var by0 = iy
        var by1 = by0 + 1
        let ry0 = ty - Double(iy)
        let ry1 = ry0 - 1.0

        if let stitch {
            if stitch.width > 0 {
                if bx0 >= stitch.wrapX { bx0 -= stitch.width }
                if bx1 >= stitch.wrapX { bx1 -= stitch.width }
            }
            if stitch.height > 0 {
                if by0 >= stitch.wrapY { by0 -= stitch.height }
                if by1 >= stitch.wrapY { by1 -= stitch.height }
            }
        }

        let mx0 = Int(bx0 & Int64(Self.bm))
        let mx1 = Int(bx1 & Int64(Self.bm))
        let my0 = Int(by0 & Int64(Self.bm))
        let my1 = Int(by1 & Int64(Self.bm))

        let i = lattice[mx0]
        let j = lattice[mx1]
        let b00 = lattice[i + my0]
        let b10 = lattice[j + my0]
        let b01 = lattice[i + my1]
        let b11 = lattice[j + my1]

        let sx = rx0 * rx0 * (3.0 - 2.0 * rx0)
        let sy = ry0 * ry0 * (3.0 - 2.0 * ry0)

        var out = SIMD4<Double>.zero
        for k in 0..<4 {
            let g00 = gradient[k][b00]
            let g10 = gradient[k][b10]
            let u0 = rx0 * g00.x + ry0 * g00.y
            let v0 = rx1 * g10.x + ry0 * g10.y
            let a = u0 + sx * (v0 - u0)

            let g01 = gradient[k][b01]
            let g11 = gradient[k][b11]
            let u1 = rx0 * g01.x + ry1 * g01.y
            let v1 = rx1 * g11.x + ry1 * g11.y
            let b = u1 + sx * (v1 - u1)

            out[k] = a + sy * (b - a)
        }
        return out
    }
}

private enum SVGLightingMode {
    case diffuse(constant: Double)
    case specular(constant: Double, exponent: Double)
}

@inline(__always)
private func normalizeSafe(_ v: SIMD3<Double>) -> SIMD3<Double>? {
    guard v.x.isFinite, v.y.isFinite, v.z.isFinite else { return nil }
    let scale = max(abs(v.x), max(abs(v.y), abs(v.z)))
    guard scale > 0 else { return nil }
    let sv = v / scale
    let len = sqrt(simd_dot(sv, sv))
    guard len > 0, len.isFinite else { return nil }
    return sv / len
}

@inline(__always)
private func clampLightingUnit(_ value: Double) -> Double {
    guard !value.isNaN else { return 0 }
    return min(1.0, max(0.0, value))
}

private func evaluateSVGLighting(
    src: [SIMD4<Float>],
    output: inout [SIMD4<Float>],
    width: Int,
    height: Int,
    clip: (x0: Int, y0: Int, x1: Int, y1: Int),
    surfaceBounds: CGRect,
    origin: CGPoint,
    unit: SIMD3<Double>,
    heightScale: Double,
    kernelStep: SIMD2<Double> = SIMD2(1, 1),
    lightingColor: Color,
    light: SVGFilterGraph.LightSource,
    mode: SVGLightingMode
) {
    let baseRGB = SIMD3<Double>(
        clampLightingUnit(Double(lightingColor.x)),
        clampLightingUnit(Double(lightingColor.y)),
        clampLightingUnit(Double(lightingColor.z))
    )
    let safeHeightScale = heightScale.isFinite ? heightScale : 0
    let stepX = (kernelStep.x.isFinite && kernelStep.x > 0) ? kernelStep.x : 1.0
    let stepY = (kernelStep.y.isFinite && kernelStep.y > 0) ? kernelStep.y : 1.0
    let useUnitStep = stepX == 1.0 && stepY == 1.0
    let scaleX = safeHeightScale / stepX
    let scaleY = safeHeightScale / stepY

    let distantLightVec: SIMD3<Double>?
    let pointPos: SIMD3<Double>?
    let spotAxis: SIMD3<Double>?
    let spotExponent: Double
    let spotConeCos: Double?

    switch light {
    case .distant(let azimuth, let elevation):
        guard azimuth.isFinite, elevation.isFinite else {
            distantLightVec = SIMD3(0, 0, 1)
            pointPos = nil
            spotAxis = nil
            spotExponent = 0
            spotConeCos = nil
            break
        }
        let az = azimuth.truncatingRemainder(dividingBy: 360) * .pi / 180
        let el = elevation.truncatingRemainder(dividingBy: 360) * .pi / 180
        let cosEl = cos(el)
        distantLightVec = SIMD3(cos(az) * cosEl, sin(az) * cosEl, sin(el))
        pointPos = nil
        spotAxis = nil
        spotExponent = 0
        spotConeCos = nil

    case .point(let lx, let ly, let lz):
        distantLightVec = nil
        pointPos = SIMD3(lx * unit.x, ly * unit.y, lz * unit.z)
        spotAxis = nil
        spotExponent = 0
        spotConeCos = nil

    case .spot(let lx, let ly, let lz, let px, let py, let pz, let exp, let coneAngle):
        distantLightVec = nil
        let lPos = SIMD3(lx * unit.x, ly * unit.y, lz * unit.z)
        let target = SIMD3(px * unit.x, py * unit.y, pz * unit.z)
        pointPos = lPos
        spotAxis = normalizeSafe(target - lPos)
        spotExponent = exp.isFinite ? max(0, exp) : 0
        if let coneAngle, coneAngle.isFinite {
            let rad = abs(coneAngle.truncatingRemainder(dividingBy: 360)) * .pi / 180
            spotConeCos = cos(rad)
        } else {
            spotConeCos = nil
        }
    }

    @inline(__always)
    func alphaAt(_ x: Int, _ y: Int) -> Double {
        let a = src[y * width + x].w
        return Double(min(Float(1), max(Float(0), a)))
    }

    @inline(__always)
    func alphaAtContinuous(_ x: Double, _ y: Double) -> Double {
        let cx = min(Double(width - 1), max(0, x))
        let cy = min(Double(height - 1), max(0, y))
        let x0 = Int(floor(cx))
        let y0 = Int(floor(cy))
        let x1 = min(width - 1, x0 + 1)
        let y1 = min(height - 1, y0 + 1)
        let fx = cx - Double(x0)
        let fy = cy - Double(y0)
        let a00 = alphaAt(x0, y0)
        let a10 = fx > 0 ? alphaAt(x1, y0) : a00
        let a01 = fy > 0 ? alphaAt(x0, y1) : a00
        let a11 = (fx > 0 && fy > 0) ? alphaAt(x1, y1) : (fx > 0 ? a10 : a01)
        let top = a00 + (a10 - a00) * fx
        let bot = a01 + (a11 - a01) * fx
        return top + (bot - top) * fy
    }

    for y in clip.y0..<clip.y1 {
        let row = y * width
        let yc = Double(y)
        let hasTop = useUnitStep ? (y > 0) : (yc - stepY >= 0)
        let hasBottom = useUnitStep ? (y < height - 1) : (yc + stepY <= Double(height - 1))
        let ymInt = hasTop ? y - 1 : y
        let ypInt = hasBottom ? y + 1 : y
        let ymCont = hasTop ? yc - stepY : yc
        let ypCont = hasBottom ? yc + stepY : yc
        let wTop: Double = hasTop ? 1 : 0
        let wBot: Double = hasBottom ? 1 : 0
        let py = surfaceBounds.minY + Double(y) - origin.y

        for x in clip.x0..<clip.x1 {
            let xc = Double(x)
            let hasLeft = useUnitStep ? (x > 0) : (xc - stepX >= 0)
            let hasRight = useUnitStep ? (x < width - 1) : (xc + stepX <= Double(width - 1))
            let wLeft: Double = hasLeft ? 1 : 0
            let wRight: Double = hasRight ? 1 : 0

            let aMM: Double
            let aCM: Double
            let aPM: Double
            let aMC: Double
            let aCC = alphaAt(x, y)
            let aPC: Double
            let aMP: Double
            let aCP: Double
            let aPP: Double
            if useUnitStep {
                let xm = hasLeft ? x - 1 : x
                let xp = hasRight ? x + 1 : x
                aMM = alphaAt(xm, ymInt)
                aCM = alphaAt(x, ymInt)
                aPM = alphaAt(xp, ymInt)
                aMC = alphaAt(xm, y)
                aPC = alphaAt(xp, y)
                aMP = alphaAt(xm, ypInt)
                aCP = alphaAt(x, ypInt)
                aPP = alphaAt(xp, ypInt)
            } else {
                let xm = hasLeft ? xc - stepX : xc
                let xp = hasRight ? xc + stepX : xc
                aMM = alphaAtContinuous(xm, ymCont)
                aCM = alphaAtContinuous(xc, ymCont)
                aPM = alphaAtContinuous(xp, ymCont)
                aMC = alphaAtContinuous(xm, yc)
                aPC = alphaAtContinuous(xp, yc)
                aMP = alphaAtContinuous(xm, ypCont)
                aCP = alphaAtContinuous(xc, ypCont)
                aPP = alphaAtContinuous(xp, ypCont)
            }

            let factorX =
                (hasLeft || hasRight)
                ? 2.0 / ((wTop + 2 + wBot) * ((hasLeft && hasRight) ? 2 : 1))
                : 0
            let factorY =
                (hasTop || hasBottom)
                ? 2.0 / ((wLeft + 2 + wRight) * ((hasTop && hasBottom) ? 2 : 1))
                : 0

            let dx = (wTop * aPM + 2 * aPC + wBot * aPP) - (wTop * aMM + 2 * aMC + wBot * aMP)
            let dy = (wLeft * aMP + 2 * aCP + wRight * aPP) - (wLeft * aMM + 2 * aCM + wRight * aPM)
            let normal =
                normalizeSafe(SIMD3(-scaleX * factorX * dx, -scaleY * factorY * dy, 1.0))
                ?? SIMD3(0, 0, 1)

            let lightVec: SIMD3<Double>
            var effColor = baseRGB
            if let distantLightVec {
                lightVec = distantLightVec
            } else if let pointPos {
                let px = surfaceBounds.minX + Double(x) - origin.x
                let pz = safeHeightScale * aCC
                let raw = pointPos - SIMD3(px, py, pz)
                lightVec = normalizeSafe(raw) ?? SIMD3(0, 0, 1)
                if case .spot = light {
                    guard let spotAxis else {
                        effColor = .zero
                        switch mode {
                        case .diffuse:
                            output[row + x] = SIMD4(0, 0, 0, 1)
                        case .specular:
                            output[row + x] = .zero
                        }
                        continue
                    }
                    let minusLDotS = -simd_dot(lightVec, spotAxis)
                    if !minusLDotS.isFinite || minusLDotS <= 0
                        || (spotConeCos.map { minusLDotS < $0 } ?? false)
                    {
                        effColor = .zero
                    } else {
                        let attenuation = spotExponent == 0 ? 1.0 : pow(min(1.0, minusLDotS), spotExponent)
                        effColor *= attenuation
                    }
                }
            } else {
                lightVec = SIMD3(0, 0, 1)
            }

            switch mode {
            case .diffuse(let constant):
                let safeConst = constant.isFinite ? max(0, constant) : 0
                let nDotL = max(0.0, simd_dot(normal, lightVec))
                let k = safeConst * nDotL
                output[row + x] = SIMD4(
                    Float(clampLightingUnit(k * effColor.x)),
                    Float(clampLightingUnit(k * effColor.y)),
                    Float(clampLightingUnit(k * effColor.z)),
                    1.0
                )

            case .specular(let constant, let exponent):
                let safeConst = constant.isFinite ? max(0, constant) : 0
                let safeExp = exponent.isFinite ? max(0, exponent) : 0
                let k: Double
                if let halfVec = normalizeSafe(lightVec + SIMD3(0, 0, 1)) {
                    let nDotH = simd_dot(normal, halfVec)
                    if nDotH > 0 {
                        k = safeConst * (safeExp == 0 ? 1.0 : pow(min(1.0, nDotH), safeExp))
                    } else {
                        k = 0
                    }
                } else {
                    k = 0
                }
                let r = clampLightingUnit(k * effColor.x)
                let g = clampLightingUnit(k * effColor.y)
                let b = clampLightingUnit(k * effColor.z)
                let a = max(r, max(g, b))
                output[row + x] = SIMD4(Float(r), Float(g), Float(b), Float(a))
            }
        }
    }
}
