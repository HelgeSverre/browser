import CoreGraphics
import Foundation
import Graphics
import ImageIO
import Testing
import zlib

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

    @Test(arguments: [
        (width: 1, height: 1, originX: 0, originY: 0, padBytes: 0),
        (width: 1, height: 7, originX: 0, originY: 0, padBytes: 4),
        (width: 7, height: 1, originX: 0, originY: 0, padBytes: 8),
        (width: 6, height: 4, originX: 0, originY: 0, padBytes: 0),
        (width: 6, height: 4, originX: 1, originY: 1, padBytes: 12),
        (width: 5, height: 7, originX: 1, originY: 2, padBytes: 4),
        (width: 8, height: 136, originX: 1, originY: 2, padBytes: 8),
        (width: 5, height: 133, originX: 0, originY: 1, padBytes: 4),
    ])
    func mipSeedMatchesReferenceAcrossFormatsAndBoundaries(
        width: Int,
        height: Int,
        originX: Int,
        originY: Int,
        padBytes: Int
    ) throws {
        let fullWidth = width + originX + 1
        let fullHeight = height + originY + 2
        let rowBytes = fullWidth * 4 + padBytes
        var bytes = [UInt8](repeating: 0, count: rowBytes * fullHeight)
        for y in 0..<fullHeight {
            for x in 0..<fullWidth {
                let offset = y * rowBytes + x * 4
                let a = UInt8((x * 37 + y * 53 + 17) & 255)
                let r = UInt8((x * 19 + y * 71 + 3) & 255)
                let g = UInt8((x * 61 + y * 29 + 11) & 255)
                let b = UInt8((x * 43 + y * 89 + 5) & 255)
                bytes[offset] = r
                bytes[offset + 1] = g
                bytes[offset + 2] = b
                bytes[offset + 3] = a
            }
        }
        let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let alphaModes: [CGImageAlphaInfo] = [.premultipliedLast, .last, .noneSkipLast]
        for alphaInfo in alphaModes {
            var inputBytes = bytes
            if alphaInfo == .premultipliedLast {
                for y in 0..<fullHeight {
                    for x in 0..<fullWidth {
                        let offset = y * rowBytes + x * 4
                        let a = UInt16(inputBytes[offset + 3])
                        for c in 0..<3 {
                            inputBytes[offset + c] = UInt8((UInt16(inputBytes[offset + c]) * a + 127) / 255)
                        }
                    }
                }
            }
            let provider = try #require(CGDataProvider(data: Data(inputBytes) as CFData))
            let info = CGBitmapInfo(rawValue: alphaInfo.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            let image = try #require(
                CGImage(
                    width: fullWidth,
                    height: fullHeight,
                    bitsPerComponent: 8,
                    bitsPerPixel: 32,
                    bytesPerRow: rowBytes,
                    space: srgb,
                    bitmapInfo: info,
                    provider: provider,
                    decode: nil,
                    shouldInterpolate: false,
                    intent: .defaultIntent
                )
            )
            // Compute the expected canonical RGBA bytes independently via Quartz.
            let canonicalInfo = CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            )
            var canonical = [BitmapMip.Pixel](repeating: .zero, count: width * height)
            let drew = canonical.withUnsafeMutableBytes { raw in
                guard
                    let context = CGContext(
                        data: raw.baseAddress,
                        width: width,
                        height: height,
                        bitsPerComponent: 8,
                        bytesPerRow: width * 4,
                        space: srgb,
                        bitmapInfo: canonicalInfo.rawValue
                    )
                else { return false }
                context.setBlendMode(.copy)
                context.interpolationQuality = .none
                context.draw(
                    image,
                    in: CGRect(
                        x: -CGFloat(originX),
                        y: CGFloat(originY + height - fullHeight),
                        width: CGFloat(fullWidth),
                        height: CGFloat(fullHeight)
                    )
                )
                return true
            }
            #expect(drew)

            // Verify copyRGBA8 matches Quartz byte-for-byte.
            var copied = [BitmapMip.Pixel](repeating: .zero, count: width * height)
            let didCopy = copied.withUnsafeMutableBufferPointer {
                BitmapMip.copyRGBA8(
                    from: image,
                    origin: CGPoint(x: originX, y: originY),
                    width: width,
                    height: height,
                    into: $0
                )
            }
            #expect(didCopy)
            #expect(copied == canonical)

            // Verify seed matches reference mip reduction of the canonical rectangle.
            let mip = BitmapMip(width: width, height: height)
            var expected = [BitmapMip.Pixel](repeating: .zero, count: mip.width * mip.height)
            let hStep = min(2, width)
            let vStep = min(2, height)
            let hWeights = width == 1 ? 1 : 2 + width % 2
            let vWeights = height == 1 ? 1 : 2 + height % 2
            let shift = UInt16((hWeights - 1) + (vWeights - 1))
            for y in 0..<mip.height {
                for x in 0..<mip.width {
                    var sum = SIMD4<UInt16>.zero
                    for dy in 0..<vWeights {
                        let vy = (vWeights == 3 && dy == 1) ? UInt16(2) : 1
                        for dx in 0..<hWeights {
                            let hx = (hWeights == 3 && dx == 1) ? UInt16(2) : 1
                            let p = canonical[(y * vStep + dy) * width + x * hStep + dx]
                            sum &+= SIMD4<UInt16>(truncatingIfNeeded: p) &* (vy * hx)
                        }
                    }
                    expected[y * mip.width + x] = BitmapMip.Pixel(truncatingIfNeeded: sum &>> shift)
                }
            }
            var actual = [BitmapMip.Pixel](repeating: .zero, count: mip.width * mip.height)
            let seeded = actual.withUnsafeMutableBufferPointer {
                mip.seed(from: image, origin: CGPoint(x: originX, y: originY), into: $0)
            }
            #expect(seeded)
            #expect(actual == expected)

            var reduced = [BitmapMip.Pixel](repeating: .zero, count: mip.width * mip.height)
            mip.reduced(canonical, into: &reduced)
            #expect(reduced == expected)
        }
    }

    @Test func resizeWithoutCropUsesBandedSeedWithExactParity() throws {
        let width = 12
        let height = 10
        var pixels = [UInt8]()
        pixels.reserveCapacity(width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                pixels.append(UInt8((x * 23 + y * 41) & 255))
                pixels.append(UInt8((x * 31 + y * 13) & 255))
                pixels.append(UInt8((x * 17 + y * 59) & 255))
                pixels.append(UInt8(128 + ((x + y) & 127)))
            }
        }
        let image = try rgbaImage(width: width, height: height, pixels: pixels)
        let uncropped = try #require(ImageSampling.resize(image, width: 3, height: 2))
        let cropped = try #require(
            ImageSampling.resize(
                image,
                width: 3,
                height: 2,
                crop: CGRect(x: 0, y: 0, width: width, height: height)
            )
        )
        #expect(uncropped.width == cropped.width && uncropped.height == cropped.height)
        #expect(uncropped.pixels == cropped.pixels)
    }

    // MARK: - PNGDecoder parity and fallback tests

    private static func pngChunk(_ type: String, _ payload: [UInt8], corruptCRC: Bool = false) -> [UInt8] {
        var out = [UInt8]()
        var len = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        let typeBytes = Array(type.utf8)
        let body = typeBytes + payload
        out.append(contentsOf: body)
        var crc = UInt32(truncatingIfNeeded: zlib.crc32(0, body, uInt(body.count)))
        if corruptCRC { crc ^= 0xFF }
        var crcBE = crc.bigEndian
        withUnsafeBytes(of: &crcBE) { out.append(contentsOf: $0) }
        return out
    }

    private static func compressedRows(_ raw: [UInt8]) -> [UInt8] {
        var dstLen = uLong(compressBound(uLong(raw.count)))
        var buf = [UInt8](repeating: 0, count: Int(dstLen))
        let rc = compress(&buf, &dstLen, raw, uLong(raw.count))
        precondition(rc == Z_OK)
        buf.removeSubrange(Int(dstLen)..<buf.count)
        return buf
    }

    private static func encodePNG(
        width: Int,
        height: Int,
        bitDepth: UInt8 = 8,
        colorType: UInt8,
        interlace: UInt8 = 0,
        pixels: [UInt8],
        plte: [UInt8]? = nil,
        trns: [UInt8]? = nil,
        extraChunks: [(String, [UInt8])] = [],
        filters: [UInt8] = [0],
        splitIDAT: Int? = nil,
        trailingBytes: [UInt8] = [],
        corruptIDATCRC: Bool = false,
        overrideIDAT: [UInt8]? = nil
    ) -> Data {
        var out: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        var ihdr = [UInt8]()
        var wBE = UInt32(width).bigEndian
        var hBE = UInt32(height).bigEndian
        withUnsafeBytes(of: &wBE) { ihdr.append(contentsOf: $0) }
        withUnsafeBytes(of: &hBE) { ihdr.append(contentsOf: $0) }
        ihdr.append(contentsOf: [bitDepth, colorType, 0, 0, interlace])
        out.append(contentsOf: pngChunk("IHDR", ihdr))
        for (name, body) in extraChunks {
            out.append(contentsOf: pngChunk(name, body))
        }
        if let plte { out.append(contentsOf: pngChunk("PLTE", plte)) }
        if let trns { out.append(contentsOf: pngChunk("tRNS", trns)) }

        let bpp: Int = [0: 1, 2: 3, 3: 1, 4: 2, 6: 4][Int(colorType)] ?? 1
        let stride = width * bpp
        let compressed: [UInt8]
        if let overrideIDAT {
            compressed = overrideIDAT
        } else {
            func paeth(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> UInt8 {
                let ia = Int(a)
                let ib = Int(b)
                let ic = Int(c)
                let p = ia + ib - ic
                let pa = abs(p - ia)
                let pb = abs(p - ib)
                let pc = abs(p - ic)
                if pa <= pb && pa <= pc { return a }
                if pb <= pc { return b }
                return c
            }
            var raw = [UInt8]()
            raw.reserveCapacity(height * (1 + stride))
            for y in 0..<height {
                let filter = filters[y % filters.count]
                raw.append(filter)
                let curOffset = y * stride
                let prevOffset = (y - 1) * stride
                for i in 0..<stride {
                    let x = pixels[curOffset + i]
                    let a: UInt8 = i >= bpp ? pixels[curOffset + i - bpp] : 0
                    let b: UInt8 = y > 0 ? pixels[prevOffset + i] : 0
                    let c: UInt8 = (y > 0 && i >= bpp) ? pixels[prevOffset + i - bpp] : 0
                    let predicted: UInt8
                    switch filter {
                    case 0: predicted = 0
                    case 1: predicted = a
                    case 2: predicted = b
                    case 3: predicted = UInt8((UInt16(a) + UInt16(b)) >> 1)
                    case 4: predicted = paeth(a, b, c)
                    default: predicted = 0
                    }
                    raw.append(x &- predicted)
                }
            }
            compressed = compressedRows(raw)
        }
        if let splitIDAT, splitIDAT > 0, splitIDAT < compressed.count {
            var offset = 0
            while offset < compressed.count {
                let end = min(compressed.count, offset + splitIDAT)
                out.append(
                    contentsOf: pngChunk(
                        "IDAT",
                        Array(compressed[offset..<end]),
                        corruptCRC: corruptIDATCRC && offset == 0
                    )
                )
                offset = end
            }
        } else {
            out.append(contentsOf: pngChunk("IDAT", compressed, corruptCRC: corruptIDATCRC))
        }
        out.append(contentsOf: pngChunk("IEND", []))
        out.append(contentsOf: trailingBytes)
        return Data(out)
    }

    private static func imageIORGBA(_ data: Data) throws -> [UInt8] {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return rgbaBytes(image)
    }

    @Test func pngDecoderMatchesImageIOForRGBPaletteAndRGBAWithFiltersAndTRNS() throws {
        // RGB (ct=2) with sRGB chunk, split IDAT, and all 5 filter types.
        let rgbW = 11
        let rgbH = 135
        var rgbPixels = [UInt8]()
        rgbPixels.reserveCapacity(rgbW * rgbH * 3)
        for y in 0..<rgbH {
            for x in 0..<rgbW {
                rgbPixels.append(UInt8((x * 29 + y * 13) & 255))
                rgbPixels.append(UInt8((x * 17 + y * 47) & 255))
                rgbPixels.append(UInt8((x * 53 + y * 7) & 255))
            }
        }
        let rgbData = Self.encodePNG(
            width: rgbW,
            height: rgbH,
            colorType: 2,
            pixels: rgbPixels,
            extraChunks: [("sRGB", [0])],
            filters: [0, 1, 2, 3, 4],
            splitIDAT: 128
        )
        let rgbDecoded = try #require(PNGDecoder.decode(rgbData, maximumSide: 16_384, keepCropSource: false))
        #expect(rgbaBytes(rgbDecoded.bitmap) == (try Self.imageIORGBA(rgbData)))

        // RGB (ct=2) with tRNS matching pixel (0, 0) and another with >255 value (matches nothing).
        let tR = rgbPixels[0]
        let tG = rgbPixels[1]
        let tB = rgbPixels[2]
        let rgbTrnsData = Self.encodePNG(
            width: rgbW,
            height: rgbH,
            colorType: 2,
            pixels: rgbPixels,
            trns: [0, tR, 0, tG, 0, tB],
            filters: [0, 4, 2, 1, 3]
        )
        let rgbTrnsDecoded = try #require(
            PNGDecoder.decode(rgbTrnsData, maximumSide: 16_384, keepCropSource: false)
        )
        #expect(rgbaBytes(rgbTrnsDecoded.bitmap) == (try Self.imageIORGBA(rgbTrnsData)))

        // Out-of-range 16-bit RGB tRNS (>255) falls back to ImageIO for exact parity.
        let rgbOutOfRangeTrns = Self.encodePNG(
            width: 4,
            height: 2,
            colorType: 2,
            pixels: Array(rgbPixels.prefix(24)),
            trns: [0x01, 0x00, 0, tG, 0, tB]
        )
        #expect(PNGDecoder.decode(rgbOutOfRangeTrns, maximumSide: 16_384, keepCropSource: false) == nil)

        // Indexed palette (ct=3) with 256 entries and partial tRNS.
        let palW = 16
        let palH = 132
        var plte256 = [UInt8]()
        var trnsPartial = [UInt8]()
        for i in 0..<256 {
            plte256.append(UInt8((i * 37) & 255))
            plte256.append(UInt8((i * 73 + 11) & 255))
            plte256.append(UInt8((i * 19 + 5) & 255))
            if i < 40 {
                trnsPartial.append(UInt8(i * 6))
            }
        }
        var palPixels = [UInt8]()
        for y in 0..<palH {
            for x in 0..<palW {
                palPixels.append(UInt8((x * 17 + y * 29) & 255))
            }
        }
        let palData = Self.encodePNG(
            width: palW,
            height: palH,
            colorType: 3,
            pixels: palPixels,
            plte: plte256,
            trns: trnsPartial,
            filters: [0, 1, 2, 3, 4],
            splitIDAT: 97
        )
        let palDecoded = try #require(PNGDecoder.decode(palData, maximumSide: 16_384, keepCropSource: false))
        #expect(rgbaBytes(palDecoded.bitmap) == (try Self.imageIORGBA(palData)))

        // Indexed palette (ct=3) with small palette (<256 entries).
        let smallPlte: [UInt8] = [255, 0, 0, 0, 255, 0, 0, 0, 255, 128, 64, 32]
        let smallTrns: [UInt8] = [0, 127, 255]
        let smallPixels: [UInt8] = (0..<(7 * 9)).map { UInt8($0 % 4) }
        let smallData = Self.encodePNG(
            width: 7,
            height: 9,
            colorType: 3,
            pixels: smallPixels,
            plte: smallPlte,
            trns: smallTrns,
            filters: [0, 2, 4]
        )
        let smallDecoded = try #require(
            PNGDecoder.decode(smallData, maximumSide: 16_384, keepCropSource: false)
        )
        #expect(rgbaBytes(smallDecoded.bitmap) == (try Self.imageIORGBA(smallData)))

        // RGBA (ct=6) with all 5 filters and multi-band height (>128).
        let rgbaW = 13
        let rgbaH = 140
        var rgbaPixels = [UInt8]()
        for y in 0..<rgbaH {
            for x in 0..<rgbaW {
                rgbaPixels.append(UInt8((x * 19 + y * 43) & 255))
                rgbaPixels.append(UInt8((x * 61 + y * 11) & 255))
                rgbaPixels.append(UInt8((x * 31 + y * 59) & 255))
                rgbaPixels.append(UInt8((x * 41 + y * 17) & 255))
            }
        }
        let rgbaData = Self.encodePNG(
            width: rgbaW,
            height: rgbaH,
            colorType: 6,
            pixels: rgbaPixels,
            extraChunks: [("caBX", [1, 2, 3, 4])],
            filters: [0, 1, 2, 3, 4],
            splitIDAT: 256
        )
        let rgbaDecoded = try #require(
            PNGDecoder.decode(rgbaData, maximumSide: 16_384, keepCropSource: false)
        )
        #expect(rgbaBytes(rgbaDecoded.bitmap) == (try Self.imageIORGBA(rgbaData)))
    }

    @Test(arguments: [
        (width: 1, height: 1, colorType: UInt8(3)),
        (width: 1, height: 7, colorType: UInt8(3)),
        (width: 7, height: 1, colorType: UInt8(3)),
        (width: 16, height: 132, colorType: UInt8(3)),
        (width: 15, height: 135, colorType: UInt8(3)),
        (width: 16, height: 132, colorType: UInt8(6)),
        (width: 15, height: 135, colorType: UInt8(6)),
        (width: 9, height: 133, colorType: UInt8(2)),
    ])
    func pngDecoderDirectMipMatchesReference(width: Int, height: Int, colorType: UInt8) throws {
        let bpp = colorType == 6 ? 4 : (colorType == 2 ? 3 : 1)
        var pixels = [UInt8]()
        var plte: [UInt8]?
        var trns: [UInt8]?
        if colorType == 3 {
            var p = [UInt8]()
            var t = [UInt8]()
            for i in 0..<256 {
                p.append(UInt8((i * 41) & 255))
                p.append(UInt8((i * 83 + 7) & 255))
                p.append(UInt8((i * 23 + 13) & 255))
                if i < 64 { t.append(UInt8(i * 4)) }
            }
            plte = p
            trns = t
        }
        pixels.reserveCapacity(width * height * bpp)
        for y in 0..<height {
            for x in 0..<width {
                if colorType == 3 {
                    pixels.append(UInt8((x * 13 + y * 37) & 255))
                } else {
                    for c in 0..<bpp {
                        pixels.append(UInt8((x * 23 + y * 47 + c * 71) & 255))
                    }
                }
            }
        }
        let data = Self.encodePNG(
            width: width,
            height: height,
            colorType: colorType,
            pixels: pixels,
            plte: plte,
            trns: trns,
            filters: [0, 1, 2, 3, 4]
        )

        // Compare direct lazy-PNG BitmapMip.seed against ImageIO CGImage seed.
        let decoded = try #require(PNGDecoder.decode(data, maximumSide: 16_384, keepCropSource: false))
        let ioSource = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let ioImage = try #require(CGImageSourceCreateImageAtIndex(ioSource, 0, nil))
        let mip = BitmapMip(width: width, height: height)
        var fast = [BitmapMip.Pixel](repeating: .zero, count: mip.width * mip.height)
        var ref = [BitmapMip.Pixel](repeating: .zero, count: mip.width * mip.height)
        #expect(fast.withUnsafeMutableBufferPointer { mip.seed(from: decoded.bitmap, into: $0) })
        #expect(ref.withUnsafeMutableBufferPointer { mip.seed(from: ioImage, into: $0) })
        #expect(fast == ref)

        if width >= 14, height >= 12 {
            let crop = CGRect(x: 0, y: 0, width: 13, height: 11)
            let expected = try #require(ImageSampling.resize(ioImage, width: 2, height: 2, crop: crop))
            let actual = try #require(ImageSampling.resize(decoded.bitmap, width: 2, height: 2, crop: crop))
            #expect(actual.pixels == expected.pixels)
        }

        // Also check oversized decode path (maximumSide smaller than image) with keepCropSource.
        if max(width, height) > 4 {
            let capped = try #require(PNGDecoder.decode(data, maximumSide: 4, keepCropSource: true))
            #expect(capped.naturalSize == CGSize(width: width, height: height))
            #expect(max(capped.bitmap.width, capped.bitmap.height) <= 4)
            #expect(capped.cropSource != nil)
            let refCapped = try #require(BitmapMip.image(from: ioImage, maximumSide: 4, keepCropSource: true))
            #expect(rgbaBytes(capped.bitmap) == rgbaBytes(refCapped.bitmap))
        }
    }

    @Test func pngDecoderFallsBackForUnsupportedAndMalformedInputs() {
        let rgb = Self.encodePNG(width: 2, height: 2, colorType: 2, pixels: Array(repeating: 120, count: 12))

        // Non-PNG / empty
        #expect(PNGDecoder.decode(Data(), maximumSide: 16_384, keepCropSource: false) == nil)
        #expect(PNGDecoder.decode(Data("not a png".utf8), maximumSide: 16_384, keepCropSource: false) == nil)
        // Interlaced
        #expect(
            PNGDecoder.decode(
                Self.encodePNG(
                    width: 2,
                    height: 2,
                    colorType: 6,
                    interlace: 1,
                    pixels: Array(repeating: 1, count: 16)
                ),
                maximumSide: 16_384,
                keepCropSource: false
            ) == nil
        )
        // Non-8-bit
        #expect(
            PNGDecoder.decode(
                Self.encodePNG(
                    width: 1,
                    height: 1,
                    bitDepth: 16,
                    colorType: 6,
                    pixels: Array(repeating: 0, count: 8)
                ),
                maximumSide: 16_384,
                keepCropSource: false
            ) == nil
        )
        // Grayscale / Gray+Alpha
        #expect(
            PNGDecoder.decode(
                Self.encodePNG(width: 2, height: 1, colorType: 0, pixels: [10, 20]),
                maximumSide: 16_384,
                keepCropSource: false
            ) == nil
        )
        #expect(
            PNGDecoder.decode(
                Self.encodePNG(width: 2, height: 1, colorType: 4, pixels: [10, 255, 20, 128]),
                maximumSide: 16_384,
                keepCropSource: false
            ) == nil
        )
        // Color-managed / orientation / precision / APNG chunks
        for chunk in ["gAMA", "cHRM", "iCCP", "sBIT", "eXIf", "acTL", "cICP"] {
            let data = Self.encodePNG(
                width: 1,
                height: 1,
                colorType: 2,
                pixels: [10, 20, 30],
                extraChunks: [(chunk, [0, 0, 0, 0])]
            )
            #expect(PNGDecoder.decode(data, maximumSide: 16_384, keepCropSource: false) == nil)
        }
        // Forbidden tRNS on RGBA
        #expect(
            PNGDecoder.decode(
                Self.encodePNG(
                    width: 1,
                    height: 1,
                    colorType: 6,
                    pixels: [1, 2, 3, 4],
                    trns: [0, 0, 0, 0, 0, 0]
                ),
                maximumSide: 16_384,
                keepCropSource: false
            ) == nil
        )
        // Split the stream trailer across chunks, keeping every outer chunk CRC valid.
        let row: [UInt8] = [0, 10, 20, 30, 40, 50, 60]
        let complete = Self.compressedRows(row + row)
        for (bytes, valid) in [
            (complete, true), (Array(complete.dropLast()), false),
            (Self.compressedRows(row + row + row), false),
        ] {
            let data = Self.encodePNG(
                width: 2,
                height: 2,
                colorType: 2,
                pixels: [],
                splitIDAT: 1,
                overrideIDAT: bytes
            )
            let decoded = PNGDecoder.decode(data, maximumSide: 1, keepCropSource: false)
            #expect((decoded != nil) == valid)
        }

        // Bad CRC, truncated, trailing bytes
        #expect(
            PNGDecoder.decode(
                Self.encodePNG(
                    width: 1,
                    height: 1,
                    colorType: 2,
                    pixels: [1, 2, 3],
                    corruptIDATCRC: true
                ),
                maximumSide: 16_384,
                keepCropSource: false
            ) == nil
        )
        #expect(
            PNGDecoder.decode(rgb.dropLast(5), maximumSide: 16_384, keepCropSource: false) == nil
        )
        #expect(
            PNGDecoder.decode(
                Self.encodePNG(width: 1, height: 1, colorType: 2, pixels: [1, 2, 3], trailingBytes: [0]),
                maximumSide: 16_384,
                keepCropSource: false
            ) == nil
        )
    }

    @Test func pngDecoderDataProviderSurvivesImageRelease() throws {
        let data = Self.encodePNG(
            width: 3,
            height: 2,
            colorType: 6,
            pixels: [
                255, 0, 0, 255, 0, 255, 0, 128, 0, 0, 255, 64,
                10, 20, 30, 255, 40, 50, 60, 0, 70, 80, 90, 200,
            ]
        )
        let expected = try Self.imageIORGBA(data)
        let retainedData: CFData
        do {
            let decoded = try #require(PNGDecoder.decode(data, maximumSide: 16_384, keepCropSource: false))
            retainedData = try #require(decoded.bitmap.dataProvider?.data)
        }
        let ptr = try #require(CFDataGetBytePtr(retainedData))
        let actual = Array(UnsafeBufferPointer(start: ptr, count: CFDataGetLength(retainedData)))
        #expect(actual == expected)
    }
}
