import CoreGraphics
import Foundation
import XCTest

@testable import Rendering

final class ImageSamplingTests: XCTestCase {
    func testIdentityPreservesTopLeftRGBAOrder() throws {
        let source = try makeImage(
            width: 2, height: 2,
            bytes: [
                255, 0, 0, 255, 0, 255, 0, 255,
                0, 0, 255, 255, 255, 255, 255, 255,
            ])
        let result = try XCTUnwrap(ImageSampling.resize(source, width: 2, height: 2))

        XCTAssertEqual(bytes(of: result), bytes(of: source))
    }

    func testHalfMipmapAveragesPremultipliedPixels() throws {
        let source = try makeImage(
            width: 2, height: 2,
            bytes: [
                255, 0, 0, 255, 0, 255, 0, 255,
                0, 0, 255, 255, 255, 255, 255, 255,
            ])
        let result = try XCTUnwrap(ImageSampling.resize(source, width: 1, height: 1))

        XCTAssertEqual(bytes(of: result), [128, 128, 128, 255])
    }

    func testTransparentPixelsStayPremultipliedDuringReduction() throws {
        let source = try makeImage(
            width: 2, height: 2,
            bytes: [
                255, 0, 0, 255, 0, 0, 0, 0,
                0, 0, 0, 0, 0, 0, 0, 0,
            ])
        let result = try XCTUnwrap(ImageSampling.resize(source, width: 1, height: 1))

        XCTAssertEqual(bytes(of: result), [64, 0, 0, 64])
    }

    func testMipmapAndBilinearReductionIsDeterministic() throws {
        let source = try makeImage(width: 640, height: 640, bytes: checkerboard(width: 640, height: 640))
        let first = try XCTUnwrap(ImageSampling.resize(source, width: 269, height: 269))
        let second = try XCTUnwrap(ImageSampling.resize(source, width: 269, height: 269))

        XCTAssertEqual(first.width, 269)
        XCTAssertEqual(first.height, 269)
        XCTAssertEqual(bytes(of: first), bytes(of: second))
    }

    func testRejectsUnboundedDestination() throws {
        let source = try makeImage(width: 1, height: 1, bytes: [0, 0, 0, 0])

        XCTAssertNil(ImageSampling.resize(source, width: 20_000, height: 20_000))
    }

    private func makeImage(width: Int, height: Int, bytes: [UInt8]) throws -> CGImage {
        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData),
            let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(
                    rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
                        | CGBitmapInfo.byteOrder32Big.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        else {
            throw RenderingError.imageCreationFailed
        }
        return image
    }

    private func bytes(of image: CGImage) -> [UInt8] {
        let data = image.dataProvider!.data!
        return Array(UnsafeBufferPointer(start: CFDataGetBytePtr(data), count: CFDataGetLength(data)))
    }

    private func checkerboard(width: Int, height: Int) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                let value: UInt8 = ((x / 8 + y / 8) & 1) == 0 ? 24 : 232
                output[offset] = value
                output[offset + 1] = UInt8((Int(value) + x) & 255)
                output[offset + 2] = UInt8((Int(value) + y) & 255)
                output[offset + 3] = 255
            }
        }
        return output
    }
}
