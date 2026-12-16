import CoreGraphics
import Foundation
import Graphics
import simd

/// A clipped, premultiplied RGBA surface in device pixels, shared by both compositors.
struct ShadowRaster {
    let bounds: CGRect
    let raster: Raster

    init?(_ shadow: BoxShadow, scale: Double, clip: CGRect) throws {
        let box = pixelRect(shadow.box, scale: scale)
        let shape = pixelRect(shadow.silhouette, scale: scale)
        let blur = shadow.blur * scale
        let radius = shadow.silhouetteRadius * scale
        let color = simd_clamp(shadow.color, .zero, SIMD4(repeating: 1))
        guard !box.isEmpty, color.w > 0, blur.isFinite, radius.isFinite,
            (shape.minX + shape.minY + shape.width + shape.height).isFinite,
            shadow.inset || !shape.isEmpty
        else {
            return nil
        }
        let padding = ceil(1.5 * blur)
        let area = shadow.inset ? box : shape.insetBy(dx: -padding, dy: -padding)
        bounds = area.intersection(clip).integral
        guard !bounds.isEmpty else { return nil }
        let (width, height) = try rasterDimensions(size: bounds.size, scale: 1)
        let cutout = try Self.mask(box, radius: shadow.radius * scale, in: bounds)
        let coverage: [UInt8]
        if blur == 0 {
            coverage = try Self.mask(shape, radius: radius, in: bounds)
        } else if radius == 0 && min(shape.width, shape.height) > 3 * blur {
            coverage = Self.rectangle(shape, blur: blur, in: bounds)
        } else {
            coverage = try Self.blurredMask(shape, radius: radius, blur: blur, in: bounds)
        }

        let colors = (0...255).map { intensity -> SIMD4<UInt8> in
            let alpha = color.w * Float(intensity)
            let components = SIMD4(color.x, color.y, color.z, 1) * alpha
            return SIMD4<UInt8>(clamping: SIMD4<Int32>(components.rounded(.toNearestOrAwayFromZero)))
        }
        var data = Data(count: try checkedByteCount(width: width, height: height))
        data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            let output = buffer.bindMemory(to: SIMD4<UInt8>.self)
            for index in coverage.indices {
                let inside = Int(cutout[index])
                let amount = Int(coverage[index])
                let opacity = shadow.inset ? inside * (255 - amount) : (255 - inside) * amount
                output[index] = colors[(opacity + 127) / 255]
            }
        }
        raster = Raster(width: width, height: height, pixels: data)
    }

    /// Premultiplied source-over with an 8-bit fixed-point destination weight.
    /// The bitmap and Metal paths use identical integer rounding for masks.
    func composite(into context: CGContext) -> Bool {
        guard let storage = context.data, bounds.minX >= 0, bounds.minY >= 0,
            bounds.maxX <= Double(context.width), bounds.maxY <= Double(context.height)
        else { return false }
        context.flush()
        let pitch = context.bytesPerRow / MemoryLayout<SIMD4<UInt8>>.stride
        let pixels = UnsafeMutableRawBufferPointer(
            start: storage,
            count: context.bytesPerRow * context.height
        )
        let start = Int(bounds.minY) * pitch + Int(bounds.minX)
        pixels.withMemoryRebound(to: SIMD4<UInt8>.self) { pixels in
            raster.pixels.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                let source = bytes.bindMemory(to: SIMD4<UInt8>.self)
                for row in 0..<raster.height {
                    for column in 0..<raster.width {
                        let src = source[row * raster.width + column]
                        guard src.w != 0 else { continue }
                        let index = start + row * pitch + column
                        let dest = SIMD4<UInt16>(truncatingIfNeeded: pixels[index])
                        let weight = UInt16(256) - UInt16(src.w)
                        let background = (dest &* weight) &>> 8
                        pixels[index] = src &+ SIMD4<UInt8>(truncatingIfNeeded: background)
                    }
                }
            }
        }
        return true
    }

    private static func mask(_ shape: CGRect, radius: Double, in bounds: CGRect) throws -> [UInt8] {
        let width = Int(bounds.width)
        let height = Int(bounds.height)
        var result = [UInt8](repeating: 0, count: width * height)
        guard !shape.isEmpty, shape.intersects(bounds) else { return result }
        try result.withUnsafeMutableBytes { buffer in
            guard
                let context = CGContext(
                    data: buffer.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                )
            else { throw RenderingError.bitmapContextCreationFailed }
            context.translateBy(x: -bounds.minX, y: bounds.maxY)
            context.scaleBy(x: 1, y: -1)
            context.setFillColor(gray: 1, alpha: 1)
            context.addPath(roundedPath(shape, radius: radius))
            context.fillPath()
        }
        return result
    }

    /// Integrate three unit-width boxes at each pixel center. When opposite edges
    /// cannot overlap this is separable, with no blur-sized intermediate bitmap.
    private static func rectangle(_ shape: CGRect, blur: Double, in bounds: CGRect) -> [UInt8] {
        func profile(_ start: Double, _ end: Double, count: Int) -> [Int] {
            (0..<count).map { index in
                let center = Double(index) + 0.5
                let x = min(center - start, end - center) / blur
                let a = max(0, 1.5 - abs(x))
                let b = max(0, 0.5 - abs(x))
                let tail = (a * a * a - 3 * b * b * b) / 6
                return Int(ceil(255 * (x < 0 ? tail : 1 - tail)))
            }
        }
        let x = profile(shape.minX - bounds.minX, shape.maxX - bounds.minX, count: Int(bounds.width))
        let y = profile(shape.minY - bounds.minY, shape.maxY - bounds.minY, count: Int(bounds.height))
        var result = [UInt8](repeating: 0, count: x.count * y.count)
        for row in y.indices {
            for column in x.indices {
                result[row * x.count + column] = UInt8((x[column] * y[row] + 127) / 255)
            }
        }
        return result
    }

    /// Three box filters approximate a Gaussian with σ = CSS blur radius / 2.
    /// Even windows straddle successive pixel boundaries in opposite directions.
    private static func blurredMask(
        _ shape: CGRect,
        radius: Double,
        blur: Double,
        in bounds: CGRect
    ) throws -> [UInt8] {
        // Limit the filter halo independently of the document and visible canvas.
        let maximumDiameter = 512.0
        let diameter = max(1, Int(min(maximumDiameter, (blur * 3 * sqrt(2 * .pi) / 8).rounded())))
        let widths = [diameter, diameter, diameter | 1]
        let pad = widths.reduce(0) { $0 + $1 - 1 } / 2
        let width = Int(bounds.width)
        let height = Int(bounds.height)
        let stride = width + 2 * pad
        let rows = height + 2 * pad
        let area = bounds.insetBy(dx: -Double(pad), dy: -Double(pad))
        guard stride * rows <= RenderLimits.maximumPixels else {
            throw RenderingError.invalidCanvasSize(area.size)
        }
        var mask = try mask(shape, radius: radius, in: area)
        let divisor = widths.reduce(1, *)
        var line = [Int](repeating: 0, count: max(stride, rows))
        var scratch = line
        func filter(from start: Int, step: Int, count: Int) {
            for i in 0..<count { line[i] = Int(mask[start + i * step]) }
            var length = count
            for window in widths {
                length -= window - 1
                var sum = line.prefix(window).reduce(0, +)
                scratch[0] = sum
                for i in 1..<length {
                    sum += line[i + window - 1] - line[i - 1]
                    scratch[i] = sum
                }
                swap(&scratch, &line)
            }
            for i in 0..<length {
                mask[start + (i + pad) * step] = UInt8((line[i] + divisor / 2) / divisor)
            }
        }
        for row in 0..<rows { filter(from: row * stride, step: 1, count: stride) }
        for column in pad..<(pad + width) { filter(from: column, step: stride, count: rows) }
        var result: [UInt8] = []
        result.reserveCapacity(width * height)
        for row in pad..<(pad + height) {
            let start = row * stride + pad
            result.append(contentsOf: mask[start..<(start + width)])
        }
        return result
    }
}
