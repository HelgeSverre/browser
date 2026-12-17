import CoreGraphics
import Graphics
import Testing

@testable import Rendering

@Suite("Premultiplied image sampling")
struct ImageSamplingTests {
    @Test func mipLevelsPreserveOpacityAndIncludeOddEdges() throws {
        let red: [UInt8] = [255, 0, 0, 255]
        let green: [UInt8] = [0, 255, 0, 255]
        let clear: [UInt8] = [0, 0, 0, 0]
        let even = try rgbaImage(width: 2, height: 2, pixels: red + green + clear + clear)
        let half = try #require(ImageSampling.resize(even, width: 1, height: 1))
        #expect(Array(half.pixels) == [63, 63, 0, 127])

        // A 1:2:1 filter in each direction gives the center four times the corner's weight.
        let odd = try rgbaImage(
            width: 3,
            height: 3,
            pixels: [
                clear, clear, clear, clear, red, clear, clear, clear, green,
            ].flatMap { $0 }
        )
        let reduced = try #require(ImageSampling.resize(odd, width: 1, height: 1))
        #expect(Array(reduced.pixels) == [63, 15, 0, 79])
    }

    @Test func interpolationBetweenMipSamplesUsesDestinationPixelCenters() throws {
        let intensities: [UInt8] = [0, 64, 128, 192]
        let row: [UInt8] = intensities.flatMap { [$0, 0, 0, 255, $0, 0, 0, 255] }
        let source = try rgbaImage(width: 8, height: 2, pixels: row + row)
        let result = try #require(ImageSampling.resize(source, width: 3, height: 1))
        #expect(Array(result.pixels) == [8, 0, 0, 255, 96, 0, 0, 255, 180, 0, 0, 255])
    }

    @Test func reuseRequiresMatchingSizeAndRespectsMemoryBudget() throws {
        let source = try rgbaImage(width: 4, height: 4, pixels: Array(repeating: 255, count: 64))
        let cache = ImageResourceCache<Int>(byteLimit: 80)
        var creations = 0
        func sample(_ side: Int) -> Int {
            cache.resource(for: source, size: CGSize(width: side, height: side)) { sampled in
                creations += 1
                return sampled?.width ?? source.width
            }
        }
        #expect([2, 2, 1, 2].map(sample) == [2, 2, 1, 2])
        #expect(creations == 3)
    }

    @Test func mipDecodeBudgetIncludesScratchAndIntermediates() {
        let sourceByteCount = 512 * 512 * 4
        #expect(!BitmapMip.fitsDecodeBudget(width: 512, height: 512, bytes: sourceByteCount))
        #expect(BitmapMip.fitsDecodeBudget(width: 512, height: 512, bytes: sourceByteCount * 2))
        #expect(!BitmapMip.fitsDecodeBudget(width: 512, height: .max, bytes: .max))
    }

    @Test func rejectsUnboundedDestination() throws {
        let source = try rgbaImage(width: 1, height: 1, pixels: [0, 0, 0, 0])
        #expect(ImageSampling.resize(source, width: .max, height: 2) == nil)
    }
}
