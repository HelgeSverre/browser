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
