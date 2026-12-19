import CoreGraphics
import Foundation
import Graphics
import simd

struct Raster {
    typealias Pixel = SIMD4<UInt8>
    let width: Int
    let height: Int
    var pixels: Data

    func makeImage() throws -> CGImage {
        try image(width: width, height: height, pixels: pixels)
    }

    /// Direct bitmap blending is valid only when the caller has accounted for
    /// the clip and is drawing outside a Core Graphics transparency layer.
    func composite(into context: CGContext, at origin: CGPoint, blend: (Pixel, Pixel) -> Pixel) -> Bool {
        guard let storage = context.data, origin.x >= 0, origin.y >= 0,
            origin.x <= CGFloat(context.width - width), origin.y <= CGFloat(context.height - height)
        else { return false }
        context.flush()
        let pitch = context.bytesPerRow / MemoryLayout<Pixel>.stride
        let start = Int(origin.y) * pitch + Int(origin.x)
        let buffer = UnsafeMutableRawBufferPointer(
            start: storage,
            count: context.bytesPerRow * context.height
        )
        buffer.withMemoryRebound(to: Pixel.self) { destination in
            pixels.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                let source = bytes.bindMemory(to: Pixel.self)
                for row in 0..<height {
                    for column in 0..<width {
                        let pixel = source[row * width + column]
                        guard pixel.w != 0 else { continue }
                        let index = start + row * pitch + column
                        destination[index] = blend(pixel, destination[index])
                    }
                }
            }
        }
        return true
    }

    mutating func apply(_ effects: GroupEffects, scale: Double) {
        if effects.hasSpatialFilters {
            applyFilters(effects.filters, scale: scale)
            return
        }
        guard let matrices = effects.colorMatrices, !matrices.isEmpty else { return }
        pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            let samples = bytes.bindMemory(to: Pixel.self)
            for index in samples.indices where samples[index].w != 0 {
                samples[index] = quantize(effects.filtered(samples[index]))
            }
        }
    }
}

extension GroupEffects {
    fileprivate func filtered(_ pixel: Raster.Pixel) -> SIMD4<Float> {
        // Premultiplied transforms are homogeneous. Keep exact byte inputs through half-way blends.
        var color = SIMD4<Float>(pixel)
        for transform in colorMatrices ?? [] {
            let result = transform * color
            color = simd_clamp(result, .zero, SIMD4(repeating: result.w))
        }
        return color
    }

    /// Keep the filtered alpha at full precision until after source-over.
    func blend(_ source: Raster.Pixel, over backdrop: Raster.Pixel) -> Raster.Pixel {
        let color = filtered(source) * Float(opacity)
        return quantize(color + SIMD4<Float>(backdrop) * (1 - color.w / 255))
    }
}

private func quantize(_ color: SIMD4<Float>) -> Raster.Pixel {
    Raster.Pixel(simd_clamp(color, .zero, SIMD4(repeating: 255)).rounded(.toNearestOrAwayFromZero))
}
