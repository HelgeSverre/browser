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

    /// Bound decoded rows and working buffers before asking ImageIO for an
    /// original-size image. An exact native row stride can be checked again
    /// before drawing the lazy decode into a bitmap context.
    package static func fitsDecodeBudget(width: Int, height: Int, bytes: Int) -> Bool {
        guard (1...16_384).contains(width), (1...16_384).contains(height) else { return false }
        let mip = Self(width: width, height: height)
        let alignedSourceRowBytes = (width * 4 + 63) / 64 * 64
        return mip.fitsDecodeBudget(sourceRowBytes: alignedSourceRowBytes, bytes: bytes)
    }

    private func fitsDecodeBudget(sourceRowBytes: Int, bytes: Int) -> Bool {
        let scratchBytes = sourceWidth * scratchHeight * 4
        let nextMip = Self(width: width, height: height)
        let workingBytes = width * height * 4 + max(scratchBytes, nextMip.width * nextMip.height * 4)
        return bytes >= workingBytes && sourceRowBytes <= (bytes - workingBytes) / sourceHeight
    }

    private var scratchHeight: Int {
        (min(height, Self.batchRows) - 1) * verticalStep + verticalWeights
    }

    /// Draw source pixels in bands so conversion to canonical RGBA needs a
    /// small row buffer instead of a second original-sized bitmap.
    package static func image(
        from source: CGImage,
        maximumSide: Int,
        byteBudget: Int,
        encodedBytes: Int,
        cropBytes: inout Int
    ) -> DecodedImage? {
        var mip = Self(width: source.width, height: source.height)
        guard maximumSide > 0, max(source.width, source.height) > maximumSide, source.bitsPerComponent <= 8,
            mip.fitsDecodeBudget(sourceRowBytes: source.bytesPerRow, bytes: byteBudget)
        else { return nil }
        var pixels = Data(count: mip.width * mip.height * 4)
        guard pixels.withUnsafeMutableBytes({ mip.seed(from: source, into: $0.bindMemory(to: Pixel.self)) })
        else { return nil }
        // Preserve at most the level just above the ordinary bitmap. When
        // that level is the decoder's original, also account for its provider.
        var detail: CGImage?
        var detailCost = max(source.bytesPerRow, source.width * 4) * source.height + encodedBytes
        if max(mip.width, mip.height) <= maximumSide, detailCost <= cropBytes {
            detail = source
        }
        while max(mip.width, mip.height) > maximumSide {
            let next = Self(width: mip.width, height: mip.height)
            if max(next.width, next.height) <= maximumSide, pixels.count <= cropBytes {
                detailCost = pixels.count
                detail = mip.image(pixels)
            }
            pixels = pixels.withUnsafeBytes { next.reduced($0.bindMemory(to: Pixel.self)) }
            mip = next
        }
        guard let bitmap = mip.image(pixels) else { return nil }
        if detail != nil { cropBytes -= detailCost }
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
                filter(input, outputRows: height, into: output)
            }
        }
    }

    private func reduced(_ source: UnsafeBufferPointer<Pixel>) -> Data {
        var data = Data(count: width * height * 4)
        data.withUnsafeMutableBytes { output in
            filter(source, outputRows: height, into: output.bindMemory(to: Pixel.self))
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
        let bandHeight = scratchHeight
        let curve = ImageToneCurve(image)
        var scratch = [Pixel](repeating: .zero, count: sourceWidth * bandHeight)
        return scratch.withUnsafeMutableBytes { rows in
            guard
                let context = CGContext(
                    data: rows.baseAddress,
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
            let input = rows.bindMemory(to: Pixel.self)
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
                let position = pixels.baseAddress!.advanced(by: start * width)
                let destination = UnsafeMutableBufferPointer(start: position, count: count * width)
                filter(UnsafeBufferPointer(input), outputRows: count, into: destination)
            }
            return true
        }
    }

    private func filter(
        _ source: UnsafeBufferPointer<Pixel>,
        outputRows: Int,
        into output: UnsafeMutableBufferPointer<Pixel>
    ) {
        func row(_ start: Int) -> Sum {
            let first = Sum(truncatingIfNeeded: source[start])
            guard horizontalWeights > 1 else { return first }
            let second = Sum(truncatingIfNeeded: source[start + 1])
            guard horizontalWeights == 3 else { return first &+ second }
            return first &+ second &+ second &+ Sum(truncatingIfNeeded: source[start + 2])
        }

        for y in 0..<outputRows {
            let sourceRow = y * verticalStep * sourceWidth
            for x in 0..<width {
                let offset = sourceRow + x * horizontalStep
                var sum = row(offset)
                if verticalWeights > 1 {
                    let next = row(offset + sourceWidth)
                    sum = sum &+ next
                    if verticalWeights == 3 { sum = sum &+ next &+ row(offset + 2 * sourceWidth) }
                }
                output[y * width + x] = Pixel(truncatingIfNeeded: sum &>> shift)
            }
        }
    }
}
