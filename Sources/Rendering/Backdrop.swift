import CoreGraphics
import Foundation
import Graphics
import simd

extension GroupEffects {
    /// Whether the filtered backdrop and the content can go straight to the target, one after the other.
    var paintsBackdropDirectly: Bool {
        opacity == 1 && filters.isEmpty && blendMode == .normal && !needsRasterization
    }

    /// The effects of the content alone, which paints over the filtered backdrop.
    fileprivate var ofContent: GroupEffects {
        var result = GroupEffects(opacity: 1)
        result.blendMode = blendMode
        result.transform = transform
        result.preserves3D = preserves3D
        result.hidesBackface = hidesBackface
        return result
    }
}

/// Filter Effects 2 §2. The parts of an element that filters its backdrop. The filtered pixels take
/// the shape of the border box and the content paints over them. The result passes the filters of the
/// element, its clip and mask, and then its opacity.
struct BackdropPlan {
    /// The device pixels that the blur reads. It mirrors them at the edges.
    let source: CGRect
    /// The device pixels in a unit of the filters, which use the coordinate system of the element.
    let filterScale: Double
    /// The device pixels that the filters of the element need.
    let input: CGRect
    /// The border box on the page, whose alpha is the coverage of the filtered pixels.
    let shape: [DrawCommand]
    let content: DrawCommand
    /// The coverage of the clip and the mask.
    let clip: [DrawCommand]?

    init?(
        effects: GroupEffects,
        commands: [DrawCommand],
        in target: CGRect,
        surface: CGRect,
        scale: Double
    ) {
        guard let backdrop = effects.backdrop,
            let area = effects.transform.projectedBounds(of: backdrop.area)
        else { return nil }
        source = pixelRect(area, scale: scale).integral.intersection(surface)
        guard !source.isNull, !source.isEmpty else { return nil }
        let center = CGPoint(x: backdrop.area.midX, y: backdrop.area.midY)
        filterScale = scale * effects.transform.scale(at: center)
        let content = effects.ofContent
        let paint = DrawCommand.paintBounds(of: commands) ?? .null
        let contentBounds = effects.transform.projectedBounds(of: paint.isNull ? backdrop.area : paint)
        let ink = pixelRect(area.union(contentBounds ?? area), scale: scale).integral
        input =
            effects.hasSpatialFilters
            ? effects.requiredInputBounds(
                for: target,
                contentBounds: ink,
                scale: scale,
                maximumDimension: RenderLimits.maximumDimension
            ).integral : target
        self.content = .group(
            bounds: contentBounds ?? pixelRect(input, scale: 1 / scale),
            effects: content,
            commands: commands
        )
        var place = content
        place.blendMode = .normal
        place.preserves3D = false
        let box = DrawCommand.fill(backdrop.area, Color(repeating: 1), radii: backdrop.radii)
        shape = [.group(bounds: area, effects: place, commands: [box])]
        guard effects.mask != nil || effects.clipShape != nil else {
            clip = nil
            return
        }
        place.mask = effects.mask
        place.clipShape = effects.clipShape
        let visible = effects.covered(.infinite)
        clip = [
            .group(
                bounds: pixelRect(input, scale: 1 / scale),
                effects: place,
                commands: [.fill(visible, Color(repeating: 1), radii: .zero)]
            )
        ]
    }
}

extension SoftwarePass {
    /// Paints the filtered pixels of the context. Returns false if the content must still paint on top.
    func paintBackdrop(
        of effects: GroupEffects,
        commands: [DrawCommand],
        in target: CGRect,
        over context: CGContext,
        at origin: CGPoint
    ) throws -> Bool {
        let surface = CGRect(origin: origin, size: CGSize(width: context.width, height: context.height))
        guard let backdrop = effects.backdrop,
            let plan = BackdropPlan(
                effects: effects,
                commands: commands,
                in: target,
                surface: surface,
                scale: scale
            ),
            var layer = Raster(context, in: plan.source.offsetBy(dx: -origin.x, dy: -origin.y))
        else { return false }
        layer.applyFilters(backdrop.filters, scale: plan.filterScale, mirrorsEdges: true)
        layer = layer.cropped(from: plan.source, to: plan.input)
        layer.multiply(by: try rasterize(plan.shape, in: plan.input))
        if !effects.paintsBackdropDirectly {
            let filtered = try layer.makeImage()
            layer = try SoftwareRenderer.bitmap(in: plan.input, scale: scale) { surface in
                draw(filtered, in: plan.input, on: surface)
                try paint([plan.content], in: surface, bitmapOrigin: plan.input.origin)
            }
            layer.apply(effects, scale: scale)
            if let clip = plan.clip { layer.multiply(by: try rasterize(clip, in: plan.input)) }
        }
        draw(try layer.makeImage(), in: plan.input, on: context, opacity: effects.opacity)
        return !effects.paintsBackdropDirectly
    }

    /// Draws an image on the device pixels that it was made for.
    private func draw(_ image: CGImage, in pixels: CGRect, on context: CGContext, opacity: Double = 1) {
        context.saveGState()
        defer { context.restoreGState() }
        context.setAlpha(opacity)
        let area = pixelRect(pixels, scale: 1 / scale)
        withFlippedRect(area, in: context) {
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(origin: .zero, size: area.size))
        }
    }
}

extension Raster {
    /// Copies pixels of the bitmap of a context. Returns nil for a context without one.
    fileprivate init?(_ context: CGContext, in area: CGRect) {
        guard let storage = context.data else { return nil }
        context.flush()
        let width = Int(area.width)
        let height = Int(area.height)
        let rowBytes = width * RenderLimits.bytesPerPixel
        var pixels = Data(capacity: rowBytes * height)
        for y in Int(area.minY)..<Int(area.maxY) {
            let row = storage + y * context.bytesPerRow + Int(area.minX) * RenderLimits.bytesPerPixel
            pixels.append(row.assumingMemoryBound(to: UInt8.self), count: rowBytes)
        }
        self.init(width: width, height: height, pixels: pixels)
    }

    /// Scales each premultiplied pixel by the alpha of a raster of the same size.
    fileprivate mutating func multiply(by coverage: Raster) {
        coverage.pixels.withUnsafeBytes { (mask: UnsafeRawBufferPointer) in
            pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                let samples = bytes.bindMemory(to: Pixel.self)
                let alphas = mask.bindMemory(to: Pixel.self)
                for index in samples.indices where alphas[index].w != 255 {
                    let scaled = SIMD4<UInt32>(truncatingIfNeeded: samples[index]) &* UInt32(alphas[index].w)
                    samples[index] = Pixel(truncatingIfNeeded: (scaled &+ 127) / 255)
                }
            }
        }
    }
}

/// The place of a sample when an image repeats with each copy mirrored.
func mirrored(_ index: Int, count: Int) -> Int {
    let period = 2 * count
    let place = ((index % period) + period) % period
    return place < count ? place : period - 1 - place
}

/// Convolves both axes with mirrored edges, line by line.
func mirroredGaussianBlur(
    source: inout [SIMD4<Float>],
    scratch: inout [SIMD4<Float>],
    width: Int,
    height: Int,
    sigma: Double
) {
    let weights = gaussianWeights(sigma: sigma)
    guard weights.count > 1 else { return }
    let radius = weights.count - 1
    var line = [SIMD4<Float>](repeating: .zero, count: max(width, height) + 2 * radius)

    func convolve(
        _ input: [SIMD4<Float>],
        into output: inout [SIMD4<Float>],
        start: Int,
        stride: Int,
        count: Int
    ) {
        for i in 0..<count + 2 * radius {
            line[i] = input[start + mirrored(i - radius, count: count) * stride]
        }
        for i in 0..<count {
            var sum = line[i + radius] * weights[0]
            for k in 1...radius { sum += (line[i + radius - k] + line[i + radius + k]) * weights[k] }
            output[start + i * stride] = sum
        }
    }

    for y in 0..<height { convolve(source, into: &scratch, start: y * width, stride: 1, count: width) }
    for x in 0..<width { convolve(scratch, into: &source, start: x, stride: width, count: height) }
}
