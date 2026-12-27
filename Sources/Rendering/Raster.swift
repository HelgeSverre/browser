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

    /// Converts premultiplied sRGB mask pixels to linear luminance multiplied by alpha
    /// (CSS Masking 1 §7.8 / SVG Masking).
    mutating func convertToLuminanceMask() {
        func linearize(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            let samples = bytes.bindMemory(to: Pixel.self)
            for index in samples.indices {
                let pixel = samples[index]
                let a = pixel.w
                if a == 0 {
                    samples[index] = Pixel(0, 0, 0, 0)
                } else {
                    let alpha = Double(a)
                    let r = linearize(Double(pixel.x) / alpha)
                    let g = linearize(Double(pixel.y) / alpha)
                    let b = linearize(Double(pixel.z) / alpha)
                    let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    let masked = UInt8(
                        min(255, max(0, (luminance * alpha).rounded(.toNearestOrAwayFromZero)))
                    )
                    samples[index] = Pixel(masked, masked, masked, masked)
                }
            }
        }
    }

    /// Composites a source mask layer over this accumulated destination mask layer
    /// per CSS Masking 1 §7.10 (`subtract` is Porter-Duff `source-out`).
    mutating func compositeMask(_ source: Raster, using composite: MaskComposite) {
        source.pixels.withUnsafeBytes { (srcBytes: UnsafeRawBufferPointer) in
            pixels.withUnsafeMutableBytes { (dstBytes: UnsafeMutableRawBufferPointer) in
                let src = srcBytes.bindMemory(to: Pixel.self)
                let dst = dstBytes.bindMemory(to: Pixel.self)
                for index in dst.indices {
                    let s = Float(src[index].w) / 255
                    let d = Float(dst[index].w) / 255
                    let out: Float
                    switch composite {
                    case .add:
                        out = s + d * (1 - s)
                    case .subtract:
                        out = s * (1 - d)
                    case .intersect:
                        out = s * d
                    case .exclude:
                        out = s * (1 - d) + d * (1 - s)
                    }
                    let byte = UInt8(min(255, max(0, (out * 255).rounded(.toNearestOrAwayFromZero))))
                    dst[index] = Pixel(byte, byte, byte, byte)
                }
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
