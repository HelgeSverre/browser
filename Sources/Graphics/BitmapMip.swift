import Accelerate
import CoreGraphics
import Foundation

/// The same 2× filter seeds oversized decoded images and reduces renderer
/// textures. It averages premultiplied sRGB bytes and retains odd outer edges.
package struct BitmapMip {
    package typealias Pixel = SIMD4<UInt8>
    private typealias Sum = SIMD4<UInt16>
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let bitmapInfo = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    )
    private static let batchRows = 64
    private let sourceWidth: Int
    private let sourceHeight: Int
    package let width: Int
    package let height: Int
    private let horizontalStep: Int
    private let verticalStep: Int
    private let horizontalWeights: Int
    private let verticalWeights: Int
    private let shift: UInt16

    private enum RawAlpha {
        case premultiplied
        case straight
        case noneSkip
    }

    private struct RawRGBA8 {
        let data: CFData
        let pointer: UnsafePointer<UInt8>
        let bytesPerRow: Int
        let originX: Int
        let originY: Int
        let alpha: RawAlpha
    }

    package init(width: Int, height: Int) {
        sourceWidth = width
        sourceHeight = height
        self.width = max(1, width / 2)
        self.height = max(1, height / 2)
        horizontalStep = min(2, width)
        verticalStep = min(2, height)
        horizontalWeights = width == 1 ? 1 : 2 + width % 2
        verticalWeights = height == 1 ? 1 : 2 + height % 2
        shift = UInt16((horizontalWeights - 1) + (verticalWeights - 1))
    }

    private var scratchHeight: Int {
        (min(height, Self.batchRows) - 1) * verticalStep + verticalWeights
    }

    /// Allocate backing storage that the caller immediately overwrites in full.
    package static func uninitializedData(byteCount: Int) -> Data {
        precondition(byteCount > 0)
        guard let pointer = malloc(byteCount) else {
            preconditionFailure("Failed to allocate \(byteCount) bytes")
        }
        return Data(bytesNoCopy: pointer, count: byteCount, deallocator: .free)
    }

    /// Copy an integral sRGB RGBA8 rectangle into canonical premultiplied RGBA
    /// without creating a CGContext. Returns false when conversion needs Quartz.
    package static func copyRGBA8(
        from image: CGImage,
        origin: CGPoint = .zero,
        width: Int,
        height: Int,
        into destination: UnsafeMutableBufferPointer<Pixel>
    ) -> Bool {
        precondition(destination.count == width * height)
        guard width > 0, height > 0,
            let raw = rawRGBA8(for: image, origin: origin, width: width, height: height),
            let dstBase = destination.baseAddress
        else { return false }
        let startOffset = raw.originY * raw.bytesPerRow + raw.originX * 4
        switch raw.alpha {
        case .premultiplied:
            let copyBytes = width * 4
            if raw.bytesPerRow == copyBytes, raw.originX == 0 {
                memcpy(dstBase, raw.pointer.advanced(by: startOffset), copyBytes * height)
            } else {
                for y in 0..<height {
                    memcpy(
                        dstBase.advanced(by: y * width),
                        raw.pointer.advanced(by: startOffset + y * raw.bytesPerRow),
                        copyBytes
                    )
                }
            }
            return true
        case .straight:
            var sourceBuffer = vImage_Buffer(
                data: UnsafeMutableRawPointer(mutating: raw.pointer.advanced(by: startOffset)),
                height: vImagePixelCount(height),
                width: vImagePixelCount(width),
                rowBytes: raw.bytesPerRow
            )
            var destinationBuffer = vImage_Buffer(
                data: UnsafeMutableRawPointer(dstBase),
                height: vImagePixelCount(height),
                width: vImagePixelCount(width),
                rowBytes: width * 4
            )
            return vImagePremultiplyData_RGBA8888(
                &sourceBuffer,
                &destinationBuffer,
                vImage_Flags(kvImageNoFlags)
            ) == kvImageNoError
        case .noneSkip:
            copyOpaqueRows(
                from: raw.pointer.advanced(by: startOffset),
                sourceBytesPerRow: raw.bytesPerRow,
                width: width,
                height: height,
                into: dstBase
            )
            return true
        }
    }

    private static func copyOpaqueRows(
        from source: UnsafePointer<UInt8>,
        sourceBytesPerRow: Int,
        width: Int,
        height: Int,
        into destination: UnsafeMutablePointer<Pixel>
    ) {
        let opaque = Pixel(0, 0, 0, 255)
        for y in 0..<height {
            let rowBytes = UnsafeRawPointer(source.advanced(by: y * sourceBytesPerRow))
            let dst = destination.advanced(by: y * width)
            for x in 0..<width {
                var pixel = rowBytes.loadUnaligned(fromByteOffset: x &<< 2, as: Pixel.self)
                pixel |= opaque
                dst[x] = pixel
            }
        }
    }

    private static func integralBounds(
        origin: CGPoint,
        width: Int,
        height: Int,
        in image: CGImage
    ) -> (x: Int, y: Int)? {
        guard width > 0, height > 0, image.width >= width, image.height >= height,
            origin.x.isFinite, origin.y.isFinite,
            origin.x >= 0, origin.y >= 0,
            origin.x.rounded() == origin.x, origin.y.rounded() == origin.y,
            origin.x <= CGFloat(image.width - width),
            origin.y <= CGFloat(image.height - height)
        else { return nil }
        return (Int(origin.x), Int(origin.y))
    }

    private static func rawRGBA8(
        for image: CGImage,
        origin: CGPoint,
        width: Int,
        height: Int
    ) -> RawRGBA8? {
        guard image.bitsPerComponent == 8, image.bitsPerPixel == 32, image.decode == nil,
            let space = image.colorSpace, space == Self.colorSpace || space.name == CGColorSpace.sRGB,
            let bounds = integralBounds(origin: origin, width: width, height: height, in: image)
        else { return nil }
        let order = image.bitmapInfo.intersection(.byteOrderMask)
        guard order.isEmpty || order == .byteOrder32Big else { return nil }
        let alpha: RawAlpha
        switch image.alphaInfo {
        case .premultipliedLast: alpha = .premultiplied
        case .last: alpha = .straight
        case .noneSkipLast: alpha = .noneSkip
        default: return nil
        }
        let bytesPerRow = image.bytesPerRow
        let rowBytes = image.width.multipliedReportingOverflow(by: 4)
        guard !rowBytes.overflow, bytesPerRow % 4 == 0, bytesPerRow >= rowBytes.partialValue,
            let data = image.dataProvider?.data, let pointer = CFDataGetBytePtr(data)
        else { return nil }
        let priorRows = (image.height - 1).multipliedReportingOverflow(by: bytesPerRow)
        guard !priorRows.overflow else { return nil }
        let required = priorRows.partialValue.addingReportingOverflow(rowBytes.partialValue)
        guard !required.overflow, CFDataGetLength(data) >= required.partialValue else { return nil }
        return RawRGBA8(
            data: data,
            pointer: pointer,
            bytesPerRow: bytesPerRow,
            originX: bounds.x,
            originY: bounds.y,
            alpha: alpha
        )
    }

    /// Draw source pixels in bands so conversion to canonical RGBA needs a
    /// small row buffer instead of a second original-sized bitmap.
    package static func image(
        from source: CGImage,
        maximumSide: Int,
        keepCropSource: Bool
    ) -> DecodedImage? {
        var mip = Self(width: source.width, height: source.height)
        guard maximumSide > 0, max(source.width, source.height) > maximumSide, source.bitsPerComponent <= 8,
            DecodedImage.canRepresentRGBA(width: source.width, height: source.height),
            source.bytesPerRow <= Int.max / source.height
        else { return nil }
        var pixels = uninitializedData(byteCount: mip.width * mip.height * 4)
        guard pixels.withUnsafeMutableBytes({ mip.seed(from: source, into: $0.bindMemory(to: Pixel.self)) })
        else { return nil }
        // Unaligned crops need the finer level's own pixel boundaries.
        var detail: CGImage?
        if keepCropSource, max(mip.width, mip.height) <= maximumSide {
            detail = source
        }
        while max(mip.width, mip.height) > maximumSide {
            let next = Self(width: mip.width, height: mip.height)
            if keepCropSource, max(next.width, next.height) <= maximumSide {
                detail = mip.image(pixels)
            }
            pixels = pixels.withUnsafeBytes { next.reduced($0.bindMemory(to: Pixel.self)) }
            mip = next
        }
        guard let bitmap = mip.image(pixels) else { return nil }
        return DecodedImage(
            bitmap: bitmap,
            naturalSize: CGSize(width: source.width, height: source.height),
            cropSource: detail
        )
    }

    private func image(_ pixels: Data) -> CGImage? {
        guard let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: Self.colorSpace,
            bitmapInfo: Self.bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    package func reduced(_ source: [Pixel], into destination: inout [Pixel]) {
        source.withUnsafeBufferPointer { input in
            destination.withUnsafeMutableBufferPointer { output in
                reduced(input, into: output)
            }
        }
    }

    package func reduced(
        _ source: UnsafeBufferPointer<Pixel>,
        into destination: UnsafeMutableBufferPointer<Pixel>
    ) {
        guard let base = source.baseAddress else { return }
        filter(UnsafeRawPointer(base), sourceStride: sourceWidth, outputRows: height, into: destination)
    }

    func reduced(_ source: UnsafeBufferPointer<Pixel>) -> Data {
        var data = Self.uninitializedData(byteCount: width * height * 4)
        data.withUnsafeMutableBytes { output in
            reduced(source, into: output.bindMemory(to: Pixel.self))
        }
        return data
    }

    /// Convert only the requested source rectangle. The first pair of rows
    /// starts at its own top edge, independently of the full image grid.
    package func seed(
        from image: CGImage,
        origin: CGPoint = .zero,
        into pixels: UnsafeMutableBufferPointer<Pixel>
    ) -> Bool {
        precondition(pixels.count == width * height)
        let curve = ImageToneCurve(image)
        // The streaming decoder and the filter must agree on the row weights.
        // Even an origin-aligned crop can have a different height parity.
        if curve == nil, origin == .zero, sourceWidth == image.width, sourceHeight == image.height,
            PNGDecoder.seedMip(from: image, mip: self, into: pixels)
        {
            return true
        }
        if curve == nil,
            let raw = Self.rawRGBA8(for: image, origin: origin, width: sourceWidth, height: sourceHeight),
            seed(from: raw, into: pixels)
        {
            return true
        }
        let bandHeight = scratchHeight
        let coversBand =
            Self.integralBounds(origin: origin, width: sourceWidth, height: sourceHeight, in: image) != nil
        let scratchCount = sourceWidth * bandHeight
        let scratch = UnsafeMutablePointer<Pixel>.allocate(capacity: scratchCount)
        defer { scratch.deallocate() }
        if !coversBand {
            scratch.initialize(repeating: .zero, count: scratchCount)
        }
        guard
            let context = CGContext(
                data: scratch,
                width: sourceWidth,
                height: bandHeight,
                bitsPerComponent: 8,
                bytesPerRow: sourceWidth * 4,
                space: curve?.space ?? Self.colorSpace,
                bitmapInfo: Self.bitmapInfo.rawValue
            )
        else { return false }
        context.setBlendMode(.copy)
        context.interpolationQuality = .none
        let input = UnsafeMutableBufferPointer(start: scratch, count: scratchCount)
        let outputBase = pixels.baseAddress!
        for start in stride(from: 0, to: height, by: Self.batchRows) {
            let count = min(Self.batchRows, height - start)
            let sourceY = start * verticalStep
            context.draw(
                image,
                in: CGRect(
                    x: -origin.x,
                    y: origin.y + CGFloat(bandHeight + sourceY - image.height),
                    width: CGFloat(image.width),
                    height: CGFloat(image.height)
                )
            )
            curve?.apply(to: input)
            let destination = UnsafeMutableBufferPointer(
                start: outputBase.advanced(by: start * width),
                count: count * width
            )
            filter(UnsafeRawPointer(scratch), sourceStride: sourceWidth, outputRows: count, into: destination)
        }
        return true
    }

    private func seed(from raw: RawRGBA8, into pixels: UnsafeMutableBufferPointer<Pixel>) -> Bool {
        let startOffset = raw.originY * raw.bytesPerRow + raw.originX * 4
        if raw.alpha == .premultiplied {
            filter(
                UnsafeRawPointer(raw.pointer.advanced(by: startOffset)),
                sourceStride: raw.bytesPerRow / 4,
                outputRows: height,
                into: pixels
            )
            return true
        }
        let bandHeight = scratchHeight
        let scratch = UnsafeMutablePointer<Pixel>.allocate(capacity: sourceWidth * bandHeight)
        defer { scratch.deallocate() }
        let outputBase = pixels.baseAddress!
        for start in stride(from: 0, to: height, by: Self.batchRows) {
            let count = min(Self.batchRows, height - start)
            let rowsInBand = (count - 1) * verticalStep + verticalWeights
            let bandSource = raw.pointer.advanced(by: startOffset + start * verticalStep * raw.bytesPerRow)
            switch raw.alpha {
            case .straight:
                var sourceBuffer = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: bandSource),
                    height: vImagePixelCount(rowsInBand),
                    width: vImagePixelCount(sourceWidth),
                    rowBytes: raw.bytesPerRow
                )
                var destinationBuffer = vImage_Buffer(
                    data: UnsafeMutableRawPointer(scratch),
                    height: vImagePixelCount(rowsInBand),
                    width: vImagePixelCount(sourceWidth),
                    rowBytes: sourceWidth * 4
                )
                guard
                    vImagePremultiplyData_RGBA8888(
                        &sourceBuffer,
                        &destinationBuffer,
                        vImage_Flags(kvImageNoFlags)
                    ) == kvImageNoError
                else { return false }
            case .noneSkip:
                Self.copyOpaqueRows(
                    from: bandSource,
                    sourceBytesPerRow: raw.bytesPerRow,
                    width: sourceWidth,
                    height: rowsInBand,
                    into: scratch
                )
            case .premultiplied:
                break
            }
            let destination = UnsafeMutableBufferPointer(
                start: outputBase.advanced(by: start * width),
                count: count * width
            )
            filter(UnsafeRawPointer(scratch), sourceStride: sourceWidth, outputRows: count, into: destination)
        }
        return true
    }

    func filter(
        _ source: UnsafeRawPointer,
        sourceStride: Int,
        outputRows: Int,
        into output: UnsafeMutableBufferPointer<Pixel>
    ) {
        if horizontalWeights == 2 && verticalWeights == 2 {
            // Even dimensions use an exact floor 2×2 average with zero lane carries.
            let mask: UInt32 = 0x00FF_00FF
            let rowBytes = sourceStride * 4
            let outPtr = UnsafeMutableRawPointer(output.baseAddress!).assumingMemoryBound(to: UInt32.self)
            for y in 0..<outputRows {
                let r0 = source.advanced(by: y * 2 * rowBytes)
                let r1 = r0.advanced(by: rowBytes)
                let dst = outPtr.advanced(by: y * width)
                for x in 0..<width {
                    let offset = x &<< 3
                    let top = r0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                    let bot = r1.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                    let t0 = UInt32(truncatingIfNeeded: top)
                    let t1 = UInt32(truncatingIfNeeded: top &>> 32)
                    let b0 = UInt32(truncatingIfNeeded: bot)
                    let b1 = UInt32(truncatingIfNeeded: bot &>> 32)
                    let rb = (((t0 & mask) &+ (t1 & mask) &+ (b0 & mask) &+ (b1 & mask)) &>> 2) & mask
                    let ga =
                        ((((t0 &>> 8) & mask) &+ ((t1 &>> 8) & mask) &+ ((b0 &>> 8) & mask)
                            &+ ((b1 &>> 8) & mask)) &>> 2) & mask
                    dst[x] = rb | (ga &<< 8)
                }
            }
            return
        }

        let pixels = source.assumingMemoryBound(to: Pixel.self)
        let outBase = output.baseAddress!
        let hWeights = horizontalWeights
        let vWeights = verticalWeights
        let hStep = horizontalStep
        let vStep = verticalStep
        let shift = self.shift

        @inline(__always)
        func row(_ offset: Int) -> Sum {
            let first = Sum(truncatingIfNeeded: pixels[offset])
            if hWeights == 1 { return first }
            let second = Sum(truncatingIfNeeded: pixels[offset + 1])
            if hWeights == 2 { return first &+ second }
            return first &+ second &+ second &+ Sum(truncatingIfNeeded: pixels[offset + 2])
        }

        for y in 0..<outputRows {
            let sourceRow = y * vStep * sourceStride
            let dst = outBase.advanced(by: y * width)
            if vWeights == 1 {
                for x in 0..<width {
                    dst[x] = Pixel(truncatingIfNeeded: row(sourceRow + x * hStep) &>> shift)
                }
            } else if vWeights == 2 {
                for x in 0..<width {
                    let offset = sourceRow + x * hStep
                    let sum = row(offset) &+ row(offset + sourceStride)
                    dst[x] = Pixel(truncatingIfNeeded: sum &>> shift)
                }
            } else {
                for x in 0..<width {
                    let offset = sourceRow + x * hStep
                    let middle = row(offset + sourceStride)
                    let sum = row(offset) &+ middle &+ middle &+ row(offset + 2 * sourceStride)
                    dst[x] = Pixel(truncatingIfNeeded: sum &>> shift)
                }
            }
        }
    }
}
