import CoreGraphics
import Foundation
import PixelTest
import Testing

@Suite("PixelDifference")
struct PixelDifferenceTests {
    @Test("identical images have no differences")
    func identicalImagesHaveNoDifferences() throws {
        let image = try makeImage(
            width: 2,
            height: 1,
            pixels: [
                1, 2, 3, 4,
                255, 0, 127, 255,
            ]
        )

        let difference = try PixelDifference(image, image)

        #expect(difference.count == 0)
        #expect(difference.maximumChannelDifference == 0)
        #expect(
            try pixels(in: difference.image) == [
                0, 0, 0, 0,
                0, 0, 0, 0,
            ]
        )
    }

    @Test("any differing RGBA component counts one pixel and is visible")
    func componentDifferenceIsStrictAndVisible() throws {
        let lhs = try makeImage(
            width: 2,
            height: 1,
            pixels: [
                10, 20, 30, 40,
                50, 60, 70, 80,
            ]
        )
        let rhs = try makeImage(
            width: 2,
            height: 1,
            pixels: [
                9, 22, 27, 44,
                50, 60, 70, 80,
            ]
        )

        let difference = try PixelDifference(lhs, rhs)

        #expect(difference.count == 1)
        #expect(difference.maximumChannelDifference == 4)
        #expect(
            try pixels(in: difference.image) == [
                1, 2, 3, 255,
                0, 0, 0, 0,
            ]
        )
    }

    @Test("different dimensions are rejected")
    func differentDimensionsAreRejected() throws {
        let lhs = try makeImage(width: 1, height: 1, pixels: [0, 0, 0, 0])
        let rhs = try makeImage(width: 2, height: 1, pixels: [0, 0, 0, 0, 0, 0, 0, 0])

        #expect(
            throws: PixelDifferenceError.differentDimensions(
                lhs: CGSize(width: 1, height: 1),
                rhs: CGSize(width: 2, height: 1)
            )
        ) {
            try PixelDifference(lhs, rhs)
        }
    }

    private func makeImage(width: Int, height: Int, pixels: [UInt8]) throws -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        let image = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
        guard let image else { throw PixelDifferenceError.cannotCreateImage }
        return image
    }

    private func pixels(in image: CGImage) throws -> [UInt8] {
        var result = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard
            let context = CGContext(
                data: &result,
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
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return result
    }
}
