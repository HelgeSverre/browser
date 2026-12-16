import CoreGraphics
import Foundation
import Graphics

/// Premultiplied sRGB resampling. Use 2x mip levels for large reductions and
/// bilinear interpolation at the final pixel centers.
enum ImageSampling {
    private typealias Pixel = SIMD4<UInt8>
    private typealias Sum = SIMD4<UInt16>
    private static let maximumPixels = 16_777_216

    enum Filter {
        case automatic
        case nearest
        case linear
    }

    enum Preparation: Hashable {
        case original
        case reduce(width: Int, height: Int)
        case replicate(width: Int, height: Int)

        func raster(from source: CGImage) -> Raster? {
            switch self {
            case .original:
                return nil
            case .reduce(let width, let height):
                return ImageSampling.resize(source, width: width, height: height)
            case .replicate(let width, let height):
                return Bitmap(source)?.replicated(width: width, height: height).raster
            }
        }
    }

    static func plan(for source: CGImage, to size: CGSize, sampling: BitmapSampling)
        -> (preparation: Preparation, filter: Filter)
    {
        switch sampling {
        case .auto:
            if let reduced = reductionSize(for: source, to: size) {
                return (.reduce(width: Int(reduced.width), height: Int(reduced.height)), .automatic)
            }
            return (.original, .automatic)
        case .crispEdges:
            return (.original, .nearest)
        case .pixelated:
            // Match the closest positive integer magnification on each backing-pixel axis
            // before applying the final linear pass to the actual destination.
            let width = Double(source.width)
            let height = Double(source.height)
            let intermediateWidth = width * max(1, (size.width / width).rounded())
            let intermediateHeight = height * max(1, (size.height / height).rounded())
            if abs(intermediateWidth - size.width) <= size.width.ulp * 2,
                abs(intermediateHeight - size.height) <= size.height.ulp * 2
            {
                return (.original, .nearest)
            }
            if intermediateWidth == width, intermediateHeight == height {
                return (.original, .linear)
            }
            guard intermediateWidth <= RenderLimits.maximumDimension,
                intermediateHeight <= RenderLimits.maximumDimension,
                intermediateWidth * intermediateHeight <= Double(maximumPixels)
            else { return (.original, .nearest) }
            return (.replicate(width: Int(intermediateWidth), height: Int(intermediateHeight)), .linear)
        }
    }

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
                guard
                    let context = CGContext(
                        data: storage.baseAddress,
                        width: width,
                        height: height,
                        bitsPerComponent: RenderLimits.bitsPerComponent,
                        bytesPerRow: width * RenderLimits.bytesPerPixel,
                        space: RenderLimits.colorSpace,
                        bitmapInfo: RenderLimits.bitmapInfo.rawValue
                    )
                else { return false }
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

        func replicated(width: Int, height: Int) -> Bitmap {
            var result = Bitmap(width: width, height: height)
            let scaleX = width / self.width
            let scaleY = height / self.height
            for y in 0..<height {
                let sourceRow = y / scaleY * self.width
                let targetRow = y * width
                for x in 0..<width {
                    result.pixels[targetRow + x] = pixels[sourceRow + x / scaleX]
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
    private struct Key: Hashable {
        let identity: ObjectIdentifier
        let preparation: ImageSampling.Preparation
    }

    private let cache: ResourceCache<Key, (source: CGImage, resource: Resource)>

    init(byteLimit: Int = 32 * 1024 * 1024) {
        cache = ResourceCache(countLimit: 32, byteLimit: byteLimit)
    }

    func resource(for source: CGImage, size: CGSize, make: (Raster?) throws -> Resource) rethrows -> Resource
    {
        let plan = ImageSampling.plan(for: source, to: size, sampling: .auto)
        return try resource(for: source, preparation: plan.preparation, make: make)
    }

    /// A nil prepared raster lets the software renderer draw the immutable source directly.
    func resource(
        for source: CGImage,
        preparation: ImageSampling.Preparation,
        make: (Raster?) throws -> Resource
    ) rethrows -> Resource {
        let key = Key(identity: ObjectIdentifier(source), preparation: preparation)
        return try cache.value(for: key) {
            let prepared = preparation.raster(from: source)
            let resource = try make(prepared)
            let (sourceBytes, overflow) = source.bytesPerRow.multipliedReportingOverflow(by: source.height)
            guard !overflow,
                let resourceBytes = try? checkedByteCount(
                    width: prepared?.width ?? source.width,
                    height: prepared?.height ?? source.height
                ),
                resourceBytes <= Int.max - sourceBytes
            else { return ((source, resource), 0) }
            return ((source, resource), sourceBytes + resourceBytes)
        }.resource
    }
}
