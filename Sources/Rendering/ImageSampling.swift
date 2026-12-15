import CoreGraphics
import Foundation

/// Premultiplied sRGB resampling. Use 2x mip levels for large reductions and
/// bilinear interpolation at the final pixel centers.
enum ImageSampling {
    private typealias Pixel = SIMD4<UInt8>
    private typealias Sum = SIMD4<UInt16>
    private static let maximumPixels = 16_777_216

    static func reductionSize(for source: CGImage, to size: CGSize) -> CGSize? {
        let width = size.width.rounded()
        let height = size.height.rounded()
        guard width > 0, height > 0, width * 2 <= CGFloat(source.width), height * 2 <= CGFloat(source.height)
        else { return nil }
        return CGSize(width: width, height: height)
    }

    /// Normalize unscaled texture uploads to the same premultiplied RGBA format.
    static func raster(of source: CGImage) throws -> Raster {
        let size = CGSize(width: source.width, height: source.height)
        _ = try rasterDimensions(size: size, scale: 1)
        guard let bitmap = Bitmap(source) else { throw RenderingError.bitmapContextCreationFailed }
        return bitmap.raster
    }

    static func resize(_ source: CGImage, width: Int, height: Int) -> Raster? {
        guard width > 0, height > 0, width <= maximumPixels / height,
            source.width > 0, source.height > 0, source.width <= maximumPixels / source.height,
            var bitmap = Bitmap(source)
        else { return nil }
        while bitmap.width / 2 >= width, bitmap.height / 2 >= height {
            bitmap = bitmap.halfSize()
        }
        if width != bitmap.width || height != bitmap.height {
            bitmap = bitmap.interpolated(width: width, height: height)
        }
        return bitmap.raster
    }

    private struct Bitmap {
        let width: Int
        let height: Int
        var pixels: [Pixel]

        var raster: Raster {
            Raster(width: width, height: height, pixels: pixels.withUnsafeBytes { Data($0) })
        }

        init(width: Int, height: Int) {
            self.width = width
            self.height = height
            pixels = Array(repeating: .zero, count: width * height)
        }

        init?(_ source: CGImage) {
            self.init(width: source.width, height: source.height)
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            let success = pixels.withUnsafeMutableBytes { storage in
                guard let context = CGContext(
                    data: storage.baseAddress, width: width, height: height,
                    bitsPerComponent: RenderLimits.bitsPerComponent,
                    bytesPerRow: width * RenderLimits.bytesPerPixel,
                    space: RenderLimits.colorSpace, bitmapInfo: RenderLimits.bitmapInfo.rawValue
                ) else { return false }
                context.interpolationQuality = .none
                context.draw(source, in: bounds)
                return true
            }
            if !success { return nil }
        }

        func halfSize() -> Bitmap {
            var result = Bitmap(width: width / 2, height: height / 2)
            let oddWidth = width % 2 != 0
            let oddHeight = height % 2 != 0
            // With an odd source dimension the middle texel has double weight.
            // Both exterior edges therefore contribute to the next mip level.
            let shift: UInt16 = 2 + (oddWidth ? 1 : 0) + (oddHeight ? 1 : 0)
            func row(_ start: Int) -> Sum {
                let first = Sum(truncatingIfNeeded: pixels[start])
                let second = Sum(truncatingIfNeeded: pixels[start + 1])
                guard oddWidth else { return first &+ second }
                return first &+ second &+ second &+ Sum(truncatingIfNeeded: pixels[start + 2])
            }
            for y in 0..<result.height {
                for x in 0..<result.width {
                    let offset = 2 * (y * width + x)
                    let next = row(offset + width)
                    var sum = row(offset) &+ next
                    if oddHeight { sum = sum &+ next &+ row(offset + 2 * width) }
                    result.pixels[y * result.width + x] = Pixel(truncatingIfNeeded: sum &>> shift)
                }
            }
            return result
        }

        func interpolated(width: Int, height: Int) -> Bitmap {
            var result = Bitmap(width: width, height: height)
            // Step across each scanline in high precision from a single inverse
            // scale. Map row centers independently in the texture's Float space.
            let dx = Double(1 / (Float(width) / Float(self.width)))
            let scaleY = Float(height) / Float(self.height)
            let horizontal = (0..<width).map { sample((Double($0) + 0.5) * dx, limit: self.width) }
            let vertical = (0..<height).map { sample(Double((Float($0) + 0.5) / scaleY), limit: self.height) }
            for (y, v) in vertical.enumerated() {
                let top = v.lower * self.width
                let bottom = v.upper * self.width
                for (x, u) in horizontal.enumerated() {
                    let a = Sum(truncatingIfNeeded: pixels[top + u.lower])
                    let b = Sum(truncatingIfNeeded: pixels[top + u.upper])
                    let c = Sum(truncatingIfNeeded: pixels[bottom + u.lower])
                    let d = Sum(truncatingIfNeeded: pixels[bottom + u.upper])
                    // Four fractional bits per axis keep the largest sum at 255 × 256.
                    let upper = a &* (16 - u.fraction) &+ b &* u.fraction
                    let lower = c &* (16 - u.fraction) &+ d &* u.fraction
                    let sum = upper &* (16 - v.fraction) &+ lower &* v.fraction
                    result.pixels[y * width + x] = Pixel(truncatingIfNeeded: sum &>> 8)
                }
            }
            return result
        }

        private func sample(_ center: Double, limit: Int) -> (lower: Int, upper: Int, fraction: UInt16) {
            let position = min(Double(limit - 1), max(0, center - 0.5))
            let start = Int(position)
            return (start, min(start + 1, limit - 1), UInt16((position - Double(start)) * 16))
        }
    }
}

/// Per-renderer cache. Retaining the immutable source prevents identity collisions
/// if the host releases it while old resources are still in use.
final class ImageResourceCache<Resource> {
    private struct Entry {
        let source: CGImage
        let size: CGSize
        let cost: Int
        let resource: Resource
    }

    private var entries: [Entry] = []
    private var cost = 0
    private let byteLimit: Int

    init(byteLimit: Int = 32 * 1024 * 1024) {
        self.byteLimit = max(0, byteLimit)
    }

    /// A nil reduction lets the software renderer reuse the original image directly.
    func resource(for source: CGImage, size: CGSize, make: (Raster?) throws -> Resource) rethrows -> Resource {
        let reduced = ImageSampling.reductionSize(for: source, to: size)
        let key = reduced ?? CGSize(width: source.width, height: source.height)
        if let index = entries.lastIndex(where: { $0.source === source && $0.size == key }) {
            let hit = entries.remove(at: index)
            entries.append(hit)
            return hit.resource
        }
        let reduction = reduced.flatMap { ImageSampling.resize(source, width: Int($0.width), height: Int($0.height)) }
        let resource = try make(reduction)
        let (sourceBytes, overflow) = source.bytesPerRow.multipliedReportingOverflow(by: source.height)
        guard !overflow, sourceBytes <= byteLimit,
            let resourceBytes = try? checkedByteCount(
                width: reduction?.width ?? source.width, height: reduction?.height ?? source.height),
            resourceBytes <= byteLimit - sourceBytes
        else { return resource }
        let added = sourceBytes + resourceBytes
        while entries.count >= 32 || cost > byteLimit - added {
            cost -= entries.removeFirst().cost
        }
        entries.append(Entry(source: source, size: key, cost: added, resource: resource))
        cost += added
        return resource
    }
}
