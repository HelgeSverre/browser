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
    package static func image(from source: CGImage, maximumSide: Int, byteBudget: Int) -> CGImage? {
        var mip = Self(width: source.width, height: source.height)
        guard maximumSide > 0, max(source.width, source.height) > maximumSide, source.bitsPerComponent <= 8,
            mip.fitsDecodeBudget(sourceRowBytes: source.bytesPerRow, bytes: byteBudget),
            var pixels = mip.seed(from: source)
        else { return nil }
        while max(mip.width, mip.height) > maximumSide {
            mip = Self(width: mip.width, height: mip.height)
            pixels = pixels.withUnsafeBytes { mip.reduced($0.bindMemory(to: Pixel.self)) }
        }
        guard let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(
            width: mip.width,
            height: mip.height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: mip.width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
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

    private func seed(from image: CGImage) -> Data? {
        let bandHeight = scratchHeight
        var scratch = [Pixel](repeating: .zero, count: sourceWidth * bandHeight)
        var output = Data(count: width * height * 4)
        let success = scratch.withUnsafeMutableBytes { rows in
            guard
                let context = CGContext(
                    data: rows.baseAddress,
                    width: sourceWidth,
                    height: bandHeight,
                    bitsPerComponent: 8,
                    bytesPerRow: sourceWidth * 4,
                    space: Self.colorSpace,
                    bitmapInfo: Self.bitmapInfo.rawValue
                )
            else { return false }
            context.setBlendMode(.copy)
            context.interpolationQuality = .none
            let input = UnsafeBufferPointer(rows.bindMemory(to: Pixel.self))
            output.withUnsafeMutableBytes { bytes in
                let pixels = bytes.bindMemory(to: Pixel.self)
                for start in stride(from: 0, to: height, by: Self.batchRows) {
                    let count = min(Self.batchRows, height - start)
                    let sourceY = start * verticalStep
                    context.draw(
                        image,
                        in: CGRect(
                            x: 0,
                            y: bandHeight + sourceY - sourceHeight,
                            width: sourceWidth,
                            height: sourceHeight
                        )
                    )
                    let position = pixels.baseAddress!.advanced(by: start * width)
                    let destination = UnsafeMutableBufferPointer(start: position, count: count * width)
                    filter(input, outputRows: count, into: destination)
                }
            }
            return true
        }
        return success ? output : nil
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
