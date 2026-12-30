import CoreGraphics
import Foundation
import Graphics

/// Premultiplied sRGB resampling. Use 2x mip levels for large reductions and
/// bilinear interpolation at the final pixel centers.
enum ImageSampling {
    private typealias Pixel = SIMD4<UInt8>
    private typealias Sum = SIMD4<UInt32>

    enum Filter {
        case automatic
        case nearest
        case linear
    }

    enum Preparation: Hashable {
        case original
        case reduce(width: Int, height: Int, crop: CGRect? = nil)
        case replicate(width: Int, height: Int)

        func raster(from source: CGImage) -> Raster? {
            switch self {
            case .original:
                guard DecodedImage.canRepresentRGBA(width: source.width, height: source.height),
                    let curve = ImageToneCurve(source)
                else { return nil }
                return Bitmap(source, curve: curve)?.raster
            case .reduce(let width, let height, let crop):
                return ImageSampling.resize(source, width: width, height: height, crop: crop)
            case .replicate(let width, let height):
                return Bitmap(source)?.replicated(width: width, height: height).raster
            }
        }
    }

    static func plan(for source: CGImage, to size: CGSize, sampling: BitmapSampling)
        -> (preparation: Preparation, filter: Filter)
    {
        switch sampling {
        case .video, .linear:
            return (.original, .linear)
        case .auto, .cropped:
            let width = size.width.rounded()
            let height = size.height.rounded()
            guard width > 0, height > 0, width <= RenderLimits.maximumDimension,
                height <= RenderLimits.maximumDimension
            else {
                return (.original, .automatic)
            }
            // A display list can be replayed at a different scale. Its crop
            // remains part of the image even when it no longer needs mips.
            if case .cropped(let crop) = sampling {
                return (.reduce(width: Int(width), height: Int(height), crop: crop), .automatic)
            }
            // Even reductions smaller than 2× need the same final interpolation
            // on both renderers. Leave native sizes and magnification alone.
            let original = CGSize(width: source.width, height: source.height)
            guard width <= original.width, height <= original.height,
                width < original.width || height < original.height
            else { return (.original, .automatic) }
            return (.reduce(width: Int(width), height: Int(height)), .automatic)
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
                intermediateHeight <= RenderLimits.maximumDimension
            else { return (.original, .nearest) }
            return (.replicate(width: Int(intermediateWidth), height: Int(intermediateHeight)), .linear)
        }
    }

    /// Normalize unscaled texture uploads to the same premultiplied RGBA format.
    static func raster(of source: CGImage) throws -> Raster {
        let size = CGSize(width: source.width, height: source.height)
        _ = try rasterDimensions(size: size, scale: 1)
        guard let bitmap = Bitmap(source) else { throw RenderingError.bitmapContextCreationFailed }
        return bitmap.raster
    }

    static func resize(_ source: CGImage, width: Int, height: Int, crop: CGRect? = nil) -> Raster? {
        let bounds = CGRect(x: 0, y: 0, width: source.width, height: source.height)
        let region = crop ?? bounds
        let subset = region.integral.intersection(bounds)
        guard width > 0, height > 0, width <= DecodedImage.maximumTextureDimension,
            height <= DecodedImage.maximumTextureDimension,
            DecodedImage.canRepresentRGBA(width: source.width, height: source.height),
            region.width >= 1, region.height >= 1, !subset.isEmpty
        else { return nil }
        // A prepared image covers whole source blocks, including the partial
        // block on an odd edge. Intermediate box mips themselves round down.
        var divisor = 1
        while min(region.width, subset.width) >= CGFloat(width * divisor * 2),
            min(region.height, subset.height) >= CGFloat(height * divisor * 2)
        {
            divisor *= 2
        }
        let sourceWidth = Int(subset.width)
        let sourceHeight = Int(subset.height)
        let levelWidth = (sourceWidth + divisor - 1) / divisor
        let levelHeight = (sourceHeight + divisor - 1) / divisor
        var bitmap: Bitmap
        if sourceWidth / 2 >= levelWidth, sourceHeight / 2 >= levelHeight {
            // Seed the first mip in bands instead of allocating a full intermediate bitmap.
            let mip = BitmapMip(width: sourceWidth, height: sourceHeight)
            bitmap = Bitmap(uninitializedWidth: mip.width, height: mip.height)
            guard
                bitmap.data.withUnsafeMutableBytes({
                    mip.seed(from: source, origin: subset.origin, into: $0.bindMemory(to: Pixel.self))
                })
            else { return nil }
        } else {
            guard let original = Bitmap(source, subset: subset) else { return nil }
            bitmap = original
        }
        while bitmap.width / 2 >= levelWidth, bitmap.height / 2 >= levelHeight {
            bitmap = bitmap.halfSize()
        }
        if bitmap.width != levelWidth || bitmap.height != levelHeight {
            bitmap = bitmap.interpolated(width: levelWidth, height: levelHeight, pass: .preparation)
        }
        if width != bitmap.width || height != bitmap.height || region != subset {
            // Retain the fractional edges within the integer source subset when
            // mapping the centers of the output pixels into the prepared level.
            let scaleX = CGFloat(width) / region.width
            let scaleY = CGFloat(height) / region.height
            let target = CGRect(
                x: (subset.minX - region.minX) * scaleX,
                y: (subset.minY - region.minY) * scaleY,
                width: subset.width * scaleX,
                height: subset.height * scaleY
            )
            bitmap = bitmap.interpolated(width: width, height: height, pass: .destination, target: target)
        }
        return bitmap.raster
    }

    private struct Bitmap {
        let width: Int
        let height: Int
        var data: Data

        var raster: Raster {
            Raster(width: width, height: height, pixels: data)
        }

        init(uninitializedWidth width: Int, height: Int) {
            self.width = width
            self.height = height
            data = BitmapMip.uninitializedData(byteCount: width * height * RenderLimits.bytesPerPixel)
        }

        init?(_ source: CGImage, subset: CGRect? = nil, curve: ImageToneCurve? = nil) {
            let curve = curve ?? ImageToneCurve(source)
            let portion = subset ?? CGRect(x: 0, y: 0, width: source.width, height: source.height)
            let width = Int(portion.width)
            let height = Int(portion.height)
            guard width > 0, height > 0 else { return nil }
            self.width = width
            self.height = height
            let coversDestination =
                portion.minX >= 0 && portion.minY >= 0 && portion.maxX <= CGFloat(source.width)
                && portion.maxY <= CGFloat(source.height)
            data =
                coversDestination
                ? BitmapMip.uninitializedData(byteCount: width * height * RenderLimits.bytesPerPixel)
                : Data(count: width * height * RenderLimits.bytesPerPixel)
            if curve == nil,
                data.withUnsafeMutableBytes({ storage in
                    BitmapMip.copyRGBA8(
                        from: source,
                        origin: portion.origin,
                        width: width,
                        height: height,
                        into: storage.bindMemory(to: Pixel.self)
                    )
                })
            {
                return
            }
            // Quartz draws bottom-up. The subset is measured from the top.
            let bounds = CGRect(
                x: -portion.minX,
                y: portion.maxY - CGFloat(source.height),
                width: CGFloat(source.width),
                height: CGFloat(source.height)
            )
            let success = data.withUnsafeMutableBytes { storage in
                guard
                    let context = CGContext(
                        data: storage.baseAddress,
                        width: width,
                        height: height,
                        bitsPerComponent: RenderLimits.bitsPerComponent,
                        bytesPerRow: width * RenderLimits.bytesPerPixel,
                        space: curve?.space ?? RenderLimits.colorSpace,
                        bitmapInfo: RenderLimits.bitmapInfo.rawValue
                    )
                else { return false }
                if coversDestination {
                    context.setBlendMode(.copy)
                }
                context.interpolationQuality = .none
                context.draw(source, in: bounds)
                curve?.apply(to: storage.bindMemory(to: Pixel.self))
                return true
            }
            if !success { return nil }
        }

        func halfSize() -> Bitmap {
            let mip = BitmapMip(width: width, height: height)
            var result = Bitmap(uninitializedWidth: mip.width, height: mip.height)
            data.withUnsafeBytes { input in
                result.data.withUnsafeMutableBytes { output in
                    mip.reduced(
                        input.bindMemory(to: Pixel.self),
                        into: output.bindMemory(to: Pixel.self)
                    )
                }
            }
            return result
        }

        func replicated(width: Int, height: Int) -> Bitmap {
            var result = Bitmap(uninitializedWidth: width, height: height)
            let scaleX = width / self.width
            let scaleY = height / self.height
            let sourceWidth = self.width
            data.withUnsafeBytes { srcRaw in
                let src = srcRaw.bindMemory(to: Pixel.self)
                result.data.withUnsafeMutableBytes { dstRaw in
                    let dst = dstRaw.bindMemory(to: Pixel.self)
                    for y in 0..<height {
                        let sourceRow = y / scaleY * sourceWidth
                        let targetRow = y * width
                        for x in 0..<width {
                            dst[targetRow + x] = src[sourceRow + x / scaleX]
                        }
                    }
                }
            }
            return result
        }

        enum Pass {
            case preparation
            case destination
        }

        func interpolated(width: Int, height: Int, pass: Pass, target: CGRect? = nil) -> Bitmap {
            let rect = target ?? CGRect(x: 0, y: 0, width: width, height: height)
            // Leave eight bits for the channel. Preparation uses the remaining
            // twelve bits per axis. The final scanline pass truncates to four.
            let preparing = pass == .preparation
            let bits: UInt32 = preparing ? 12 : 4
            let one: UInt32 = 1 << bits
            let shift = 2 * bits
            let half: UInt32 = 1 << (shift - 1)
            var result = Bitmap(uninitializedWidth: width, height: height)

            func sample(_ center: Double, limit: Int) -> (lower: Int, upper: Int, fraction: UInt32) {
                let position = min(Double(limit - 1), max(0, center - 0.5))
                let start = Int(position)
                let fraction = (position - Double(start)) * Double(one)
                return (start, min(start + 1, limit - 1), UInt32(preparing ? fraction.rounded() : fraction))
            }
            let dx =
                preparing
                ? Double(self.width) / Double(width) : Double(1 / (Float(rect.width) / Float(self.width)))
            let scaleY = Float(rect.height) / Float(self.height)
            let horizontal = (0..<width).map {
                sample((Double($0) + 0.5 - rect.minX) * dx, limit: self.width)
            }
            let sourceWidth = self.width
            let sourceHeight = self.height
            data.withUnsafeBytes { srcRaw in
                let pixels = srcRaw.bindMemory(to: Pixel.self)
                result.data.withUnsafeMutableBytes { dstRaw in
                    let dst = dstRaw.bindMemory(to: Pixel.self)
                    for y in 0..<height {
                        let center =
                            preparing
                            ? (Double(y) + 0.5) * Double(sourceHeight) / Double(height)
                            : Double((Float(y) + 0.5 - Float(rect.minY)) / scaleY)
                        let v = sample(center, limit: sourceHeight)
                        let top = v.lower * sourceWidth
                        let bottom = v.upper * sourceWidth
                        for (x, u) in horizontal.enumerated() {
                            let a = Sum(truncatingIfNeeded: pixels[top + u.lower])
                            let b = Sum(truncatingIfNeeded: pixels[top + u.upper])
                            let c = Sum(truncatingIfNeeded: pixels[bottom + u.lower])
                            let d = Sum(truncatingIfNeeded: pixels[bottom + u.upper])
                            let upper = a &* (one - u.fraction) &+ b &* u.fraction
                            let lower = c &* (one - u.fraction) &+ d &* u.fraction
                            var color = upper &* (one - v.fraction) &+ lower &* v.fraction
                            if preparing {
                                // Round half to even when converting the intermediate back to bytes.
                                color &+= (half - 1) &+ ((color &>> shift) & 1)
                            }
                            dst[y * width + x] = Pixel(truncatingIfNeeded: color &>> shift)
                        }
                    }
                }
            }
            return result
        }
    }
}

/// Prepared pixels do not need to retain the original. Validate the weak
/// reference on lookup in case the host has reused an image's address.
final class ImageResourceCache<Resource> {
    private struct Key: Hashable {
        let identity: ObjectIdentifier
        let preparation: ImageSampling.Preparation
    }

    private struct Entry {
        weak var source: CGImage?
        let resource: Resource
    }

    private let cache = ResourceCache<Key, Entry>()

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
        return try cache.value(
            for: key,
            isValid: { $0.source === source },
            make: {
                let prepared = preparation.raster(from: source)
                let resource = try make(prepared)
                let entry = Entry(source: source, resource: resource)
                if let prepared { return (entry, prepared.pixels.count) }
                // An unprepared draw can hold the native bitmap or an RGBA upload.
                guard
                    let native = try? checkedByteCount(
                        bytesPerRow: source.bytesPerRow,
                        height: source.height
                    ),
                    let rgba = try? checkedByteCount(width: source.width, height: source.height)
                else { return (entry, 0) }
                return (entry, max(native, rgba))
            }
        ).resource
    }
}
