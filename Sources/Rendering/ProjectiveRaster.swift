import CoreGraphics
import Foundation
import Graphics
import simd

extension Raster {
    /// Resample this layer through a projective map. `source` is in
    /// `sourceScale` device pixels and `target` is in `targetScale` device
    /// pixels; `transform` maps CSS pixels of the layer to CSS pixels of the
    /// destination. Each target pixel center is mapped back into the layer and
    /// sampled bilinearly, with transparent black outside it, so the edges of
    /// the warped layer are antialiased.
    func warped(
        from source: CGRect,
        through transform: Transform3D,
        into target: CGRect,
        sourceScale: Double,
        targetScale: Double
    ) throws -> Raster {
        let width = Int(target.width)
        let height = Int(target.height)
        var output = Data(count: try checkedByteCount(width: width, height: height))
        let h = transform.homography
        guard abs(h.determinant) > 1e-12,
            sourceScale.isFinite, sourceScale > 0,
            targetScale.isFinite, targetScale > 0
        else { return Raster(width: width, height: height, pixels: output) }
        // Work in device pixels on both sides: target device -> CSS -> layer CSS -> layer device.
        let toCSS = simd_double3x3(diagonal: SIMD3(1 / targetScale, 1 / targetScale, 1))
        var toLayer = simd_double3x3(diagonal: SIMD3(sourceScale, sourceScale, 1))
        toLayer[2] = SIMD3(-source.minX - 0.5, -source.minY - 0.5, 1)
        let inverse = toLayer * h.inverse * toCSS
        let stepX = inverse[0]
        let stepY = inverse[1]
        let start = inverse * SIMD3(target.minX + 0.5, target.minY + 0.5, 1)
        let sourceWidth = self.width
        let sourceHeight = self.height
        let maxX = Double(sourceWidth)
        let maxY = Double(sourceHeight)
        output.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
            let out = destination.bindMemory(to: Pixel.self)
            pixels.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                let input = bytes.bindMemory(to: Pixel.self)
                var rowStart = start
                for row in 0..<height {
                    var mapped = rowStart
                    let rowOffset = row * width
                    for column in 0..<width {
                        if mapped.z > 1e-12 {
                            let invZ = 1 / mapped.z
                            let u = mapped.x * invZ
                            let v = mapped.y * invZ
                            if u > -1 && v > -1 && u < maxX && v < maxY {
                                let x0 = Int(floor(u))
                                let y0 = Int(floor(v))
                                let fx = Float(u - Double(x0))
                                let fy = Float(v - Double(y0))
                                let x1 = x0 + 1
                                let y1 = y0 + 1
                                let topLeft =
                                    (x0 >= 0 && y0 >= 0 && x0 < sourceWidth && y0 < sourceHeight)
                                    ? SIMD4<Float>(input[y0 * sourceWidth + x0]) : .zero
                                let topRight =
                                    (x1 >= 0 && y0 >= 0 && x1 < sourceWidth && y0 < sourceHeight)
                                    ? SIMD4<Float>(input[y0 * sourceWidth + x1]) : .zero
                                let bottomLeft =
                                    (x0 >= 0 && y1 >= 0 && x0 < sourceWidth && y1 < sourceHeight)
                                    ? SIMD4<Float>(input[y1 * sourceWidth + x0]) : .zero
                                let bottomRight =
                                    (x1 >= 0 && y1 >= 0 && x1 < sourceWidth && y1 < sourceHeight)
                                    ? SIMD4<Float>(input[y1 * sourceWidth + x1]) : .zero
                                let top = topLeft + (topRight - topLeft) * fx
                                let bottom = bottomLeft + (bottomRight - bottomLeft) * fx
                                let color = top + (bottom - top) * fy
                                if color.w > 0 {
                                    out[rowOffset + column] = Pixel(
                                        simd_clamp(color, .zero, SIMD4(repeating: 255))
                                            .rounded(.toNearestOrAwayFromZero)
                                    )
                                }
                            }
                        }
                        mapped += stepX
                    }
                    rowStart += stepY
                }
            }
        }
        return Raster(width: width, height: height, pixels: output)
    }
}
