import CoreGraphics
import Foundation

/// The failure modes for an exact RGBA image comparison.
public enum PixelDifferenceError: Error, Equatable, Sendable {
    case differentDimensions(lhs: CGSize, rhs: CGSize)
    case cannotCreateBitmapContext
    case cannotCreateImage
}

/// A strict, per-channel RGBA comparison and a diagnostic image.
///
/// Both inputs are rendered into an 8-bit, premultiplied sRGB RGBA bitmap before
/// comparison. `count` is the number of pixels for which any of the four channels
/// differs. There is deliberately no tolerance or colour-distance calculation.
public struct PixelDifference: Sendable {
    /// Number of pixels with at least one distinct R, G, B, or A component.
    public var count: Int

    /// Largest absolute difference in any R, G, B, or A component.
    public var maximumChannelDifference: UInt8

    /// An sRGB RGBA diagnostic image. Matching pixels are transparent black.
    /// Differing pixels use the absolute per-channel difference with opaque alpha.
    public var image: CGImage

    public init(_ lhs: CGImage, _ rhs: CGImage) throws {
        let lhsSize = CGSize(width: lhs.width, height: lhs.height)
        let rhsSize = CGSize(width: rhs.width, height: rhs.height)
        guard lhsSize == rhsSize else {
            throw PixelDifferenceError.differentDimensions(lhs: lhsSize, rhs: rhsSize)
        }

        let lhsPixels = try Self.rgbaPixels(from: lhs)
        let rhsPixels = try Self.rgbaPixels(from: rhs)
        var differencePixels = [UInt8](repeating: 0, count: lhsPixels.count)
        var differentPixelCount = 0
        var maximumChannelDifference: UInt8 = 0

        for offset in stride(from: 0, to: lhsPixels.count, by: 4) {
            let red = Self.absoluteDifference(lhsPixels[offset], rhsPixels[offset])
            let green = Self.absoluteDifference(lhsPixels[offset + 1], rhsPixels[offset + 1])
            let blue = Self.absoluteDifference(lhsPixels[offset + 2], rhsPixels[offset + 2])
            let alpha = Self.absoluteDifference(lhsPixels[offset + 3], rhsPixels[offset + 3])
            if red != 0 || green != 0 || blue != 0 || alpha != 0 {
                differentPixelCount += 1
                maximumChannelDifference = max(maximumChannelDifference, red, green, blue, alpha)
                differencePixels[offset] = red
                differencePixels[offset + 1] = green
                differencePixels[offset + 2] = blue
                differencePixels[offset + 3] = .max
            }
        }

        count = differentPixelCount
        self.maximumChannelDifference = maximumChannelDifference
        image = try Self.makeImage(width: lhs.width, height: lhs.height, pixels: differencePixels)
    }

    private static func absoluteDifference(_ lhs: UInt8, _ rhs: UInt8) -> UInt8 {
        lhs >= rhs ? lhs - rhs : rhs - lhs
    }

    static func rgbaPixels(from image: CGImage) throws -> [UInt8] {
        let byteCount = image.width * image.height * 4
        var pixels = [UInt8](repeating: 0, count: byteCount)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard
            let context = CGContext(
                data: &pixels,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: image.width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            )
        else {
            throw PixelDifferenceError.cannotCreateBitmapContext
        }
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return pixels
    }

    private static func makeImage(width: Int, height: Int, pixels: [UInt8]) throws -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        guard
            let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(
                    rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
                        | CGBitmapInfo.byteOrder32Big.rawValue
                ),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        else {
            throw PixelDifferenceError.cannotCreateImage
        }
        return image
    }
}
