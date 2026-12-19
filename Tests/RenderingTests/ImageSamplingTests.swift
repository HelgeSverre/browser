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
        let odd = [clear, clear, clear, clear, red, clear, clear, clear, green]
        var reduced = [BitmapMip.Pixel.zero]
        BitmapMip(width: 3, height: 3).reduced(odd.map { BitmapMip.Pixel($0) }, into: &reduced)
        #expect(reduced[0] == [63, 15, 0, 79])

        // A 3×3 image prepares to 2×2. Each sample sees 1/16 of the center red,
        // and the bottom right also sees 9/16 of the green corner.
        let source = try rgbaImage(width: 3, height: 3, pixels: odd.flatMap { $0 })
        let result = try #require(ImageSampling.resize(source, width: 1, height: 1))
        #expect(Array(result.pixels) == [16, 35, 0, 51])
    }

    @Test func interpolationBetweenMipSamplesUsesDestinationPixelCenters() throws {
        let intensities: [UInt8] = [0, 64, 128, 192]
        let row: [UInt8] = intensities.flatMap { [$0, 0, 0, 255, $0, 0, 0, 255] }
        let source = try rgbaImage(width: 8, height: 2, pixels: row + row)
        let result = try #require(ImageSampling.resize(source, width: 3, height: 1))
        #expect(Array(result.pixels) == [8, 0, 0, 255, 96, 0, 0, 255, 180, 0, 0, 255])

        // Nine alternating samples reduce to five centers (90, 45, 0, 45, 90)
        // before the final interpolation to four. A floor-sized mip loses their phase.
        let stripe: [UInt8] = (0..<9).flatMap { [0, UInt8($0 % 2) * 224, 0, 255] }
        let horizontal = try rgbaImage(width: 9, height: 2, pixels: stripe + stripe)
        let filtered = try #require(ImageSampling.resize(horizontal, width: 4, height: 1))
        #expect(Array(filtered.pixels) == [0, 84, 0, 255, 0, 28, 0, 255, 0, 28, 0, 255, 0, 84, 0, 255])
    }

    @Test func reuseRequiresMatchingSize() throws {
        let source = try rgbaImage(width: 4, height: 4, pixels: Array(repeating: 255, count: 64))
        let cache = ImageResourceCache<Int>()
        var creations = 0
        func sample(_ side: Int) -> Int {
            cache.resource(for: source, size: CGSize(width: side, height: side)) { sampled in
                creations += 1
                return sampled?.width ?? source.width
            }
        }
        #expect([2, 2, 1, 2].map(sample) == [2, 2, 1, 2])
        #expect(creations == 2)
    }

    @Test func cachedCropsStayDistinctWithoutKeepingTheSourceAlive() throws {
        let cache = ImageResourceCache<Int>()
        weak var released: CGImage?
        do {
            let source = try rgbaImage(width: 4, height: 2, pixels: Array(repeating: 255, count: 32))
            released = source
            var creations = 0
            func sample(_ x: Int) -> Int {
                let region = CGRect(x: x, y: 0, width: 2, height: 2)
                return cache.resource(for: source, preparation: .reduce(width: 1, height: 1, crop: region)) {
                    _ in
                    creations += 1
                    return creations
                }
            }
            #expect([0, 2, 0, 2].map(sample) == [1, 2, 1, 2])
        }
        #expect(released == nil)
    }

    @Test func sourceDimensionsMustHaveARepresentableRGBAByteCount() {
        #expect(DecodedImage.canRepresentRGBA(width: 10_000, height: 10_000))
        #expect(!DecodedImage.canRepresentRGBA(width: 512, height: .max))
        #expect(!DecodedImage.canRepresentRGBA(width: .max / 2, height: 1))
        #expect(!DecodedImage.canRepresentRGBA(width: 1, height: 0))
    }

    @Test func retainingCropDetailPreservesTheOrdinaryMip() throws {
        let source = try rgbaImage(width: 12, height: 8, pixels: Array(repeating: 255, count: 384))
        func decode(crop: Bool) throws -> DecodedImage {
            try #require(BitmapMip.image(from: source, maximumSide: 3, keepCropSource: crop))
        }
        let first = try decode(crop: true)
        let second = try decode(crop: false)
        #expect(first.cropSource?.width == 6)
        #expect(second.cropSource == nil)
        #expect(first.naturalSize == second.naturalSize)
        #expect(first.bitmap.width == 3 && second.bitmap.width == 3)
        #expect(rgbaBytes(first.bitmap) == rgbaBytes(second.bitmap))
    }

    @Test func rejectsUnboundedDestination() throws {
        let source = try rgbaImage(width: 1, height: 1, pixels: [0, 0, 0, 0])
        #expect(ImageSampling.resize(source, width: .max, height: 2) == nil)
    }

    @Test func largeRenderTargetsRespectEachTextureAxis() throws {
        let side = RenderLimits.maximumDimension
        let size = CGSize(width: side, height: side)
        let dimensions = try rasterDimensions(size: size, scale: 1)
        #expect(dimensions.width == Int(side) && dimensions.height == Int(side))
        #expect(throws: RenderingError.self) {
            _ = try rasterDimensions(size: CGSize(width: side + 1, height: 1), scale: 1)
        }
    }

    @Test func resourceCacheEvictsLeastRecentlyUsedWithinCostAndCountLimits() {
        let cache = ResourceCache<String, Int>(totalCostLimit: 100, countLimit: 3)
        var builds = 0
        func fetch(_ key: String, cost: Int, valid: Bool = true) -> Int {
            cache.value(
                for: key,
                isValid: { _ in valid },
                make: {
                    builds += 1
                    return (builds, cost)
                }
            )
        }
        // Populate 3 entries totaling cost 90.
        #expect(fetch("a", cost: 30) == 1)
        #expect(fetch("b", cost: 30) == 2)
        #expect(fetch("c", cost: 30) == 3)
        #expect(cache.count == 3 && cache.totalCost == 90)

        // Touch "a" so "b" becomes least recently used.
        #expect(fetch("a", cost: 30) == 1)
        #expect(builds == 3)

        // Adding "d" (cost 30) exceeds both countLimit (3) and totalCostLimit (100), evicting "b".
        #expect(fetch("d", cost: 30) == 4)
        #expect(cache.count == 3 && cache.totalCost == 90)
        #expect(cache.existingValue(for: "b") == nil)
        #expect(cache.existingValue(for: "a") == 1)

        // Invalidation replaces the entry and updates total cost cleanly.
        #expect(fetch("c", cost: 20, valid: false) == 5)
        #expect(cache.totalCost == 80)

        // Oversized single entry is returned without thrashing existing entries.
        #expect(fetch("huge", cost: 500) == 6)
        #expect(cache.existingValue(for: "huge") == nil)
        #expect(cache.count == 3)
    }
}
