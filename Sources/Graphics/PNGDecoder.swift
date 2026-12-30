import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import zlib

/// Fast path for 8-bit non-interlaced sRGB PNG decoding (RGB, indexed palette,
/// and RGBA) using chunk parsing, streaming zlib inflate, SIMD unfiltering, and
/// lazy zero-copy `CGDataProvider` backing. Unsupported features, color-managed
/// chunks, or malformed streams return `nil` so callers fall back to ImageIO.
package enum PNGDecoder {
    private static let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let bitmapInfo = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    )
    private static let mipBandRows = 64
    private static let decodeBandRows = 128

    // Weak registry mapping lazily created PNG CGImages to their provider so
    // `BitmapMip.seed` can stream directly from compressed PNG data into a
    // reduced mip buffer without materializing a full-resolution RGBA image.
    private struct WeakProviderEntry {
        weak var image: CGImage?
        weak var provider: LazyPNGProvider?
    }

    private static let registryLock = NSLock()
    private nonisolated(unsafe) static var lazyRegistry: [ObjectIdentifier: WeakProviderEntry] = [:]

    private static func registerLazyProvider(_ provider: LazyPNGProvider, for image: CGImage) {
        let key = ObjectIdentifier(image)
        registryLock.lock()
        defer { registryLock.unlock() }
        if lazyRegistry.count >= 64 {
            lazyRegistry = lazyRegistry.filter { $0.value.image != nil && $0.value.provider != nil }
        }
        lazyRegistry[key] = WeakProviderEntry(image: image, provider: provider)
    }

    private static func lazyProvider(for image: CGImage) -> LazyPNGProvider? {
        let key = ObjectIdentifier(image)
        registryLock.lock()
        defer { registryLock.unlock() }
        guard let entry = lazyRegistry[key] else { return nil }
        guard entry.image === image, let provider = entry.provider else {
            lazyRegistry.removeValue(forKey: key)
            return nil
        }
        return provider
    }

    /// Decode a supported 8-bit non-interlaced sRGB PNG into a `DecodedImage`.
    /// Non-oversized images decode lazily on first pixel access; oversized
    /// images stream straight into the first `BitmapMip` level.
    package static func decode(
        _ data: Data,
        maximumSide: Int,
        keepCropSource: Bool
    ) -> DecodedImage? {
        guard maximumSide > 0, let parsed = parse(data) else { return nil }
        let naturalSize = CGSize(width: parsed.width, height: parsed.height)
        if max(parsed.width, parsed.height) > maximumSide {
            var mip = BitmapMip(width: parsed.width, height: parsed.height)
            var pixels = BitmapMip.uninitializedData(byteCount: mip.width * mip.height * 4)
            let ok = pixels.withUnsafeMutableBytes {
                decodeMip(parsed, data: data, mip: mip, into: $0.bindMemory(to: BitmapMip.Pixel.self))
            }
            guard ok else { return nil }
            var detail: CGImage?
            if keepCropSource, max(mip.width, mip.height) <= maximumSide {
                detail = makeLazyImage(parsed: parsed, data: data)
            }
            while max(mip.width, mip.height) > maximumSide {
                let next = BitmapMip(width: mip.width, height: mip.height)
                if keepCropSource, max(next.width, next.height) <= maximumSide {
                    detail = makeCGImage(pixels: pixels, width: mip.width, height: mip.height)
                }
                pixels = pixels.withUnsafeBytes { next.reduced($0.bindMemory(to: BitmapMip.Pixel.self)) }
                mip = next
            }
            guard let bitmap = makeCGImage(pixels: pixels, width: mip.width, height: mip.height) else {
                return nil
            }
            return DecodedImage(bitmap: bitmap, naturalSize: naturalSize, cropSource: detail)
        }
        guard let image = makeLazyImage(parsed: parsed, data: data) else { return nil }
        return DecodedImage(bitmap: image, naturalSize: naturalSize)
    }

    /// Stream an undecoded lazy PNG directly into a `BitmapMip` destination
    /// buffer without allocating a full-resolution RGBA8 bitmap. Returns `false`
    /// when `image` is not a pending lazy PNG or when decoding fails so the
    /// caller can fall back to the regular `CGImage` path.
    static func seedMip(
        from image: CGImage,
        mip: BitmapMip,
        into pixels: UnsafeMutableBufferPointer<BitmapMip.Pixel>
    ) -> Bool {
        guard let provider = lazyProvider(for: image),
            !provider.isDecoded
        else { return false }
        let parsed = provider.parsed
        guard parsed.width == image.width, parsed.height == image.height else { return false }
        return decodeMip(parsed, data: provider.data, mip: mip, into: pixels)
    }

    // MARK: - Chunk parsing & validation

    fileprivate enum ColorFormat {
        case rgb(transparentRGB: (UInt8, UInt8, UInt8)?)
        case palette(table: [BitmapMip.Pixel], count: Int)
        case rgba

        var bytesPerPixel: Int {
            switch self {
            case .rgb: 3
            case .palette: 1
            case .rgba: 4
            }
        }
    }

    fileprivate struct ParsedPNG {
        let width: Int
        let height: Int
        let format: ColorFormat
        let idatRanges: [Range<Int>]

        var rowByteCount: Int {
            width * format.bytesPerPixel
        }
    }

    private static func makeChunkTag(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> UInt32 {
        (UInt32(a) << 24) | (UInt32(b) << 16) | (UInt32(c) << 8) | UInt32(d)
    }

    private static let tagIHDR = makeChunkTag(0x49, 0x48, 0x44, 0x52)
    private static let tagPLTE = makeChunkTag(0x50, 0x4C, 0x54, 0x45)
    private static let tagtRNS = makeChunkTag(0x74, 0x52, 0x4E, 0x53)
    private static let tagsRGB = makeChunkTag(0x73, 0x52, 0x47, 0x42)
    private static let tagIDAT = makeChunkTag(0x49, 0x44, 0x41, 0x54)
    private static let tagIEND = makeChunkTag(0x49, 0x45, 0x4E, 0x44)
    // Unsupported metadata chunks that affect color, precision, orientation, or animation.
    private static let tagiCCP = makeChunkTag(0x69, 0x43, 0x43, 0x50)
    private static let taggAMA = makeChunkTag(0x67, 0x41, 0x4D, 0x41)
    private static let tagcHRM = makeChunkTag(0x63, 0x48, 0x52, 0x4D)
    private static let tagcICP = makeChunkTag(0x63, 0x49, 0x43, 0x50)
    private static let tagmDCv = makeChunkTag(0x6D, 0x44, 0x43, 0x76)
    private static let tagcLLi = makeChunkTag(0x63, 0x4C, 0x4C, 0x69)
    private static let tagsBIT = makeChunkTag(0x73, 0x42, 0x49, 0x54)
    private static let tageXIf = makeChunkTag(0x65, 0x58, 0x49, 0x66)
    private static let tagacTL = makeChunkTag(0x61, 0x63, 0x54, 0x4C)
    private static let tagfcTL = makeChunkTag(0x66, 0x63, 0x54, 0x4C)
    private static let tagfdAT = makeChunkTag(0x66, 0x64, 0x41, 0x54)

    @inline(__always)
    private static func readBE16(_ ptr: UnsafePointer<UInt8>) -> UInt16 {
        (UInt16(ptr[0]) << 8) | UInt16(ptr[1])
    }

    @inline(__always)
    private static func readBE32(_ ptr: UnsafePointer<UInt8>) -> UInt32 {
        (UInt32(ptr[0]) << 24) | (UInt32(ptr[1]) << 16) | (UInt32(ptr[2]) << 8) | UInt32(ptr[3])
    }

    private static func verifyCRC(_ typeAndData: UnsafePointer<UInt8>, length: Int, expected: UInt32) -> Bool
    {
        var remaining = length
        var ptr = typeAndData
        var crc = crc32(0, nil, 0)
        while remaining > 0 {
            let chunk = min(remaining, 1 << 30)
            crc = crc32(crc, ptr, uInt(chunk))
            ptr = ptr.advanced(by: chunk)
            remaining -= chunk
        }
        return UInt32(truncatingIfNeeded: crc) == expected
    }

    private static func parse(_ data: Data) -> ParsedPNG? {
        guard data.count >= 8 + 12 + 13 + 12 else { return nil }
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            for i in 0..<8 where base[i] != signature[i] { return nil }

            var pos = 8
            let total = data.count
            var sawIHDR = false
            var sawPLTE = false
            var sawTRNS = false
            var sawSRGB = false
            var sawIDAT = false
            var finishedIDAT = false
            var sawIEND = false

            var width = 0
            var height = 0
            var colorType: UInt8 = 0
            var plteOffset = 0
            var plteLength = 0
            var trnsOffset = 0
            var trnsLength = 0
            var idatRanges: [Range<Int>] = []
            var idatTotalBytes = 0

            while pos + 12 <= total {
                let lenU32 = readBE32(base.advanced(by: pos))
                guard let len = Int(exactly: lenU32), len <= Int.max - 12 else { return nil }
                let nextPos = pos.addingReportingOverflow(12 + len)
                guard !nextPos.overflow, nextPos.partialValue <= total else { return nil }
                let typePtr = base.advanced(by: pos + 4)
                let tag = readBE32(typePtr)
                let bodyOffset = pos + 8
                let bodyPtr = base.advanced(by: bodyOffset)
                let expectedCRC = readBE32(bodyPtr.advanced(by: len))

                if !sawIHDR {
                    guard tag == tagIHDR, len == 13,
                        verifyCRC(typePtr, length: 4 + len, expected: expectedCRC)
                    else { return nil }
                    let w = readBE32(bodyPtr)
                    let h = readBE32(bodyPtr.advanced(by: 4))
                    let bitDepth = bodyPtr[8]
                    let ct = bodyPtr[9]
                    let compression = bodyPtr[10]
                    let filter = bodyPtr[11]
                    let interlace = bodyPtr[12]
                    guard let wInt = Int(exactly: w), let hInt = Int(exactly: h),
                        wInt > 0, hInt > 0,
                        bitDepth == 8,
                        ct == 2 || ct == 3 || ct == 6,
                        compression == 0,
                        filter == 0,
                        interlace == 0
                    else { return nil }
                    width = wInt
                    height = hInt
                    colorType = ct
                    guard DecodedImage.canRepresentRGBA(width: width, height: height) else { return nil }
                    sawIHDR = true
                    pos = nextPos.partialValue
                    continue
                }

                if tag == tagIDAT {
                    guard !finishedIDAT, verifyCRC(typePtr, length: 4 + len, expected: expectedCRC) else {
                        return nil
                    }
                    sawIDAT = true
                    if len > 0 {
                        let sum = idatTotalBytes.addingReportingOverflow(len)
                        guard !sum.overflow else { return nil }
                        idatTotalBytes = sum.partialValue
                        idatRanges.append(bodyOffset..<(bodyOffset + len))
                    }
                } else {
                    if sawIDAT { finishedIDAT = true }
                    switch tag {
                    case tagIHDR:
                        return nil
                    case tagPLTE:
                        guard !sawPLTE, !sawIDAT, len > 0, len <= 768, len % 3 == 0,
                            verifyCRC(typePtr, length: 4 + len, expected: expectedCRC)
                        else { return nil }
                        sawPLTE = true
                        plteOffset = bodyOffset
                        plteLength = len
                    case tagtRNS:
                        guard !sawTRNS, !sawIDAT,
                            verifyCRC(typePtr, length: 4 + len, expected: expectedCRC)
                        else { return nil }
                        if colorType == 3 {
                            guard sawPLTE, len <= plteLength / 3 else { return nil }
                        } else if colorType == 2 {
                            guard len == 6 else { return nil }
                        } else {
                            return nil
                        }
                        sawTRNS = true
                        trnsOffset = bodyOffset
                        trnsLength = len
                    case tagsRGB:
                        guard !sawSRGB, !sawIDAT, len == 1, bodyPtr[0] <= 3,
                            verifyCRC(typePtr, length: 4 + len, expected: expectedCRC)
                        else { return nil }
                        sawSRGB = true
                    case tagIEND:
                        guard len == 0, verifyCRC(typePtr, length: 4, expected: expectedCRC) else {
                            return nil
                        }
                        sawIEND = true
                        pos = nextPos.partialValue
                        // Reject trailing bytes after IEND so ImageIO handles unusual containers.
                        guard pos == total else { return nil }
                    case tagiCCP, taggAMA, tagcHRM, tagcICP, tagmDCv, tagcLLi, tagsBIT, tageXIf, tagacTL,
                        tagfcTL, tagfdAT:
                        return nil
                    default:
                        // Unknown critical chunks (uppercase first byte) must fall back.
                        if (typePtr[0] & 0x20) == 0 { return nil }
                    }
                }

                if sawIEND { break }
                pos = nextPos.partialValue
            }

            guard sawIHDR, sawIDAT, sawIEND, idatTotalBytes > 0 else { return nil }

            let format: ColorFormat
            switch colorType {
            case 2:
                var transparent: (UInt8, UInt8, UInt8)?
                if sawTRNS {
                    let tPtr = base.advanced(by: trnsOffset)
                    let r = readBE16(tPtr)
                    let g = readBE16(tPtr.advanced(by: 2))
                    let b = readBE16(tPtr.advanced(by: 4))
                    // Out-of-range 16-bit tRNS values fall back to ImageIO for parity.
                    guard r <= 255, g <= 255, b <= 255 else { return nil }
                    transparent = (UInt8(r), UInt8(g), UInt8(b))
                }
                format = .rgb(transparentRGB: transparent)
            case 3:
                guard sawPLTE else { return nil }
                let count = plteLength / 3
                let pPtr = base.advanced(by: plteOffset)
                let tPtr = sawTRNS ? base.advanced(by: trnsOffset) : nil
                var table = [BitmapMip.Pixel](repeating: .zero, count: 256)
                for i in 0..<count {
                    let r = UInt32(pPtr[i * 3])
                    let g = UInt32(pPtr[i * 3 + 1])
                    let b = UInt32(pPtr[i * 3 + 2])
                    let a = (tPtr != nil && i < trnsLength) ? UInt32(tPtr![i]) : 255
                    if a == 255 {
                        table[i] = BitmapMip.Pixel(UInt8(r), UInt8(g), UInt8(b), 255)
                    } else if a == 0 {
                        table[i] = .zero
                    } else {
                        table[i] = BitmapMip.Pixel(
                            UInt8((r * a + 127) / 255),
                            UInt8((g * a + 127) / 255),
                            UInt8((b * a + 127) / 255),
                            UInt8(a)
                        )
                    }
                }
                format = .palette(table: table, count: count)
            case 6:
                format = .rgba
            default:
                return nil
            }

            let rowBytes = width.multipliedReportingOverflow(by: format.bytesPerPixel)
            guard !rowBytes.overflow, !rowBytes.partialValue.addingReportingOverflow(1).overflow else {
                return nil
            }
            return ParsedPNG(width: width, height: height, format: format, idatRanges: idatRanges)
        }
    }

    // MARK: - Lazy CGImage backing

    private final class LazyPNGProvider: @unchecked Sendable {
        let parsed: ParsedPNG
        let data: Data
        private let lock = NSLock()
        private var buffer: UnsafeMutableRawPointer?

        init(parsed: ParsedPNG, data: Data) {
            self.parsed = parsed
            self.data = data
        }

        var isDecoded: Bool {
            lock.lock()
            defer { lock.unlock() }
            return buffer != nil
        }

        var byteCount: Int {
            parsed.width * parsed.height * 4
        }

        func bytePointer() -> UnsafeRawPointer {
            lock.lock()
            defer { lock.unlock() }
            if let buffer { return UnsafeRawPointer(buffer) }
            let size = byteCount
            guard let destination = malloc(size) else {
                preconditionFailure("Failed to allocate \(size) bytes for PNG decode")
            }
            let outBuffer = UnsafeMutableBufferPointer(
                start: destination.assumingMemoryBound(to: BitmapMip.Pixel.self),
                count: parsed.width * parsed.height
            )
            if !decodeFull(parsed, data: data, into: outBuffer),
                !decodeFallbackWithImageIO(
                    data: data,
                    width: parsed.width,
                    height: parsed.height,
                    into: destination
                )
            {
                memset(destination, 0, size)
            }
            buffer = destination
            return UnsafeRawPointer(destination)
        }

        deinit {
            if let buffer { free(buffer) }
        }
    }

    private static let directCallbacks = CGDataProviderDirectCallbacks(
        version: 0,
        getBytePointer: { info in
            guard let info else { return nil }
            let provider = Unmanaged<LazyPNGProvider>.fromOpaque(info).takeUnretainedValue()
            return provider.bytePointer()
        },
        releaseBytePointer: { _, _ in },
        getBytesAtPosition: { info, destination, position, count in
            guard let info, position >= 0, count > 0 else { return 0 }
            let provider = Unmanaged<LazyPNGProvider>.fromOpaque(info).takeUnretainedValue()
            let total = provider.byteCount
            guard position < Int64(total) else { return 0 }
            let copyCount = min(count, total - Int(position))
            memcpy(destination, provider.bytePointer().advanced(by: Int(position)), copyCount)
            return copyCount
        },
        releaseInfo: { info in
            guard let info else { return }
            Unmanaged<LazyPNGProvider>.fromOpaque(info).release()
        }
    )

    private static func makeLazyImage(parsed: ParsedPNG, data: Data) -> CGImage? {
        let holder = LazyPNGProvider(parsed: parsed, data: data)
        let retained = Unmanaged.passRetained(holder)
        var callbacks = directCallbacks
        guard
            let provider = CGDataProvider(
                directInfo: retained.toOpaque(),
                size: off_t(holder.byteCount),
                callbacks: &callbacks
            )
        else {
            retained.release()
            return nil
        }
        guard
            let image = CGImage(
                width: parsed.width,
                height: parsed.height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: parsed.width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        else { return nil }
        registerLazyProvider(holder, for: image)
        return image
    }

    private static func makeCGImage(pixels: Data, width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private static func decodeFallbackWithImageIO(
        data: Data,
        width: Int,
        height: Int,
        into destination: UnsafeMutableRawPointer
    ) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
            image.width == width, image.height == height,
            let context = CGContext(
                data: destination,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo.rawValue
            )
        else { return false }
        context.setBlendMode(.copy)
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }

    // MARK: - Streaming inflate & SIMD unfiltering

    private final class IDATStream {
        var stream = z_stream()
        let base: UnsafePointer<UInt8>
        let ranges: [Range<Int>]
        var rangeIndex = 0
        var offsetInRange = 0
        var finished = false
        private let initialized: Bool

        init?(base: UnsafePointer<UInt8>, ranges: [Range<Int>]) {
            self.base = base
            self.ranges = ranges
            let rc = inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
            self.initialized = (rc == Z_OK)
            guard self.initialized else { return nil }
        }

        deinit {
            if initialized { inflateEnd(&stream) }
        }

        func read(into destination: UnsafeMutablePointer<UInt8>, count: Int) -> Bool {
            produce(into: destination, count: count) == count
        }

        // The zlib trailer can be in a later IDAT. Require the end marker
        // without another decoded byte. Unused padding after it is harmless.
        func finish() -> Bool {
            var extra: UInt8 = 0
            return produce(into: &extra, count: 1) == 0
        }

        private func produce(into destination: UnsafeMutablePointer<UInt8>, count: Int) -> Int? {
            var remaining = count
            var outPtr = destination
            while remaining > 0 && !finished {
                if stream.avail_in == 0 {
                    guard rangeIndex < ranges.count else { return nil }
                    let range = ranges[rangeIndex]
                    let available = range.count - offsetInRange
                    let chunk = min(available, 1 << 30)
                    stream.next_in = UnsafeMutablePointer(
                        mutating: base.advanced(by: range.lowerBound + offsetInRange)
                    )
                    stream.avail_in = uInt(chunk)
                    offsetInRange += chunk
                    if offsetInRange == range.count {
                        rangeIndex += 1
                        offsetInRange = 0
                    }
                }
                let outChunk = min(remaining, 1 << 30)
                stream.next_out = outPtr
                stream.avail_out = uInt(outChunk)
                let rc = inflate(&stream, Z_NO_FLUSH)
                let produced = outChunk - Int(stream.avail_out)
                outPtr = outPtr.advanced(by: produced)
                remaining -= produced
                if rc == Z_STREAM_END {
                    finished = true
                } else if rc != Z_OK {
                    return nil
                }
            }
            return count - remaining
        }
    }

    @inline(__always)
    private static func paethScalar(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> UInt8 {
        let ia = Int(a)
        let ib = Int(b)
        let ic = Int(c)
        let da = ib - ic
        let db = ia - ic
        let dc = da + db
        let pa = abs(da)
        let pb = abs(db)
        let pc = abs(dc)
        if pa <= pb && pa <= pc { return a }
        if pb <= pc { return b }
        return c
    }

    @inline(__always)
    private static func paeth4(_ a: SIMD4<Int16>, _ b: SIMD4<Int16>, _ c: SIMD4<Int16>) -> SIMD4<Int16> {
        let da = b &- c
        let db = a &- c
        let dc = da &+ db
        let ma = da &>> 15
        let mb = db &>> 15
        let mc = dc &>> 15
        let pa = (da ^ ma) &- ma
        let pb = (db ^ mb) &- mb
        let pc = (dc ^ mc) &- mc
        let useA = (pa .<= pb) .& (pa .<= pc)
        let useB = pb .<= pc
        return c.replacing(with: b, where: useB).replacing(with: a, where: useA)
    }

    @inline(__always)
    private static func unfilterRowInPlace(
        filter: UInt8,
        current: UnsafeMutablePointer<UInt8>,
        previous: UnsafePointer<UInt8>,
        stride: Int,
        bytesPerPixel bpp: Int,
        hasPrevious: Bool
    ) -> Bool {
        switch filter {
        case 0:
            return true
        case 1:
            if bpp == 4 {
                var acc = SIMD4<UInt8>.zero
                var i = 0
                while i < stride {
                    let s = UnsafeRawPointer(current.advanced(by: i)).loadUnaligned(as: SIMD4<UInt8>.self)
                    acc &+= s
                    UnsafeMutableRawPointer(current.advanced(by: i)).storeBytes(
                        of: acc,
                        as: SIMD4<UInt8>.self
                    )
                    i += 4
                }
            } else {
                var i = bpp
                while i < stride {
                    current[i] &+= current[i - bpp]
                    i += 1
                }
            }
            return true
        case 2:
            if !hasPrevious { return true }
            var i = 0
            while i + 16 <= stride {
                let s = UnsafeRawPointer(current.advanced(by: i)).loadUnaligned(as: SIMD16<UInt8>.self)
                let p = UnsafeRawPointer(previous.advanced(by: i)).loadUnaligned(as: SIMD16<UInt8>.self)
                UnsafeMutableRawPointer(current.advanced(by: i)).storeBytes(
                    of: s &+ p,
                    as: SIMD16<UInt8>.self
                )
                i += 16
            }
            while i < stride {
                current[i] &+= previous[i]
                i += 1
            }
            return true
        case 3:
            if !hasPrevious {
                var i = bpp
                while i < stride {
                    current[i] &+= current[i - bpp] &>> 1
                    i += 1
                }
            } else if bpp == 4 {
                let p0 = UnsafeRawPointer(previous).loadUnaligned(as: SIMD4<UInt8>.self)
                let s0 = UnsafeRawPointer(current).loadUnaligned(as: SIMD4<UInt8>.self)
                var left = s0 &+ (p0 &>> 1)
                UnsafeMutableRawPointer(current).storeBytes(of: left, as: SIMD4<UInt8>.self)
                var i = 4
                while i < stride {
                    let s = UnsafeRawPointer(current.advanced(by: i)).loadUnaligned(as: SIMD4<UInt8>.self)
                    let p = UnsafeRawPointer(previous.advanced(by: i)).loadUnaligned(as: SIMD4<UInt8>.self)
                    let avg =
                        (SIMD4<UInt16>(truncatingIfNeeded: left) &+ SIMD4<UInt16>(truncatingIfNeeded: p))
                        &>> 1
                    left = s &+ SIMD4<UInt8>(truncatingIfNeeded: avg)
                    UnsafeMutableRawPointer(current.advanced(by: i)).storeBytes(
                        of: left,
                        as: SIMD4<UInt8>.self
                    )
                    i += 4
                }
            } else {
                for i in 0..<bpp {
                    current[i] &+= previous[i] &>> 1
                }
                var i = bpp
                while i < stride {
                    current[i] &+= UInt8((UInt16(current[i - bpp]) &+ UInt16(previous[i])) &>> 1)
                    i += 1
                }
            }
            return true
        case 4:
            if !hasPrevious {
                var i = bpp
                while i < stride {
                    current[i] &+= current[i - bpp]
                    i += 1
                }
            } else if bpp == 4 {
                var a = SIMD4<Int16>.zero
                var c = SIMD4<Int16>.zero
                var i = 0
                while i < stride {
                    let s = UnsafeRawPointer(current.advanced(by: i)).loadUnaligned(as: SIMD4<UInt8>.self)
                    let bu = UnsafeRawPointer(previous.advanced(by: i)).loadUnaligned(as: SIMD4<UInt8>.self)
                    let b = SIMD4<Int16>(truncatingIfNeeded: bu)
                    let predictor = paeth4(a, b, c)
                    let out = s &+ SIMD4<UInt8>(truncatingIfNeeded: predictor)
                    UnsafeMutableRawPointer(current.advanced(by: i)).storeBytes(
                        of: out,
                        as: SIMD4<UInt8>.self
                    )
                    a = SIMD4<Int16>(truncatingIfNeeded: out)
                    c = b
                    i += 4
                }
            } else {
                for i in 0..<bpp {
                    current[i] &+= previous[i]
                }
                var i = bpp
                while i < stride {
                    current[i] &+= paethScalar(current[i - bpp], previous[i], previous[i - bpp])
                    i += 1
                }
            }
            return true
        default:
            return false
        }
    }

    // MARK: - Pixel conversion helpers

    private static func convertBandToRGBA(
        format: ColorFormat,
        bandStart: UnsafeMutablePointer<UInt8>,
        rowLength: Int,
        width: Int,
        rows: Int,
        palettePointer: UnsafePointer<BitmapMip.Pixel>?,
        paletteCount: Int,
        into destination: UnsafeMutablePointer<BitmapMip.Pixel>
    ) -> Bool {
        switch format {
        case .palette:
            guard let palette = palettePointer else { return false }
            for r in 0..<rows {
                let src = bandStart.advanced(by: r * rowLength + 1)
                let dst = destination.advanced(by: r * width)
                if paletteCount == 256 {
                    for x in 0..<width {
                        dst[x] = palette[Int(src[x])]
                    }
                } else {
                    for x in 0..<width {
                        let idx = Int(src[x])
                        guard idx < paletteCount else { return false }
                        dst[x] = palette[idx]
                    }
                }
            }
            return true
        case .rgb(let transparent):
            if let (tr, tg, tb) = transparent {
                for r in 0..<rows {
                    let src = bandStart.advanced(by: r * rowLength + 1)
                    let dst = destination.advanced(by: r * width)
                    for x in 0..<width {
                        let o = x * 3
                        let red = src[o]
                        let green = src[o + 1]
                        let blue = src[o + 2]
                        dst[x] =
                            (red == tr && green == tg && blue == tb)
                            ? .zero
                            : BitmapMip.Pixel(red, green, blue, 255)
                    }
                }
            } else {
                for r in 0..<rows {
                    let src = bandStart.advanced(by: r * rowLength + 1)
                    let dst = destination.advanced(by: r * width)
                    for x in 0..<width {
                        let o = x * 3
                        dst[x] = BitmapMip.Pixel(src[o], src[o + 1], src[o + 2], 255)
                    }
                }
            }
            return true
        case .rgba:
            var sourceBuffer = vImage_Buffer(
                data: bandStart.advanced(by: 1),
                height: vImagePixelCount(rows),
                width: vImagePixelCount(width),
                rowBytes: rowLength
            )
            var destinationBuffer = vImage_Buffer(
                data: destination,
                height: vImagePixelCount(rows),
                width: vImagePixelCount(width),
                rowBytes: width * 4
            )
            return vImagePremultiplyData_RGBA8888(
                &sourceBuffer,
                &destinationBuffer,
                vImage_Flags(kvImageNoFlags)
            ) == kvImageNoError
        }
    }

    private static func decodeFull(
        _ parsed: ParsedPNG,
        data: Data,
        into destination: UnsafeMutableBufferPointer<BitmapMip.Pixel>
    ) -> Bool {
        guard let outBase = destination.baseAddress, destination.count == parsed.width * parsed.height else {
            return false
        }
        let width = parsed.width
        let height = parsed.height
        let bpp = parsed.format.bytesPerPixel
        let stride = width * bpp
        let rowLength = 1 + stride
        let bandRows = min(height, decodeBandRows)
        let band = UnsafeMutablePointer<UInt8>.allocate(capacity: (bandRows + 1) * rowLength)
        defer { band.deallocate() }
        let bandStart = band.advanced(by: rowLength)

        var paletteTable: [BitmapMip.Pixel]?
        var paletteCount = 0
        if case .palette(let table, let count) = parsed.format {
            paletteTable = table
            paletteCount = count
        }

        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                let idat = IDATStream(base: base, ranges: parsed.idatRanges)
            else { return false }

            func run(_ palettePtr: UnsafePointer<BitmapMip.Pixel>?) -> Bool {
                var y = 0
                while y < height {
                    let rows = min(bandRows, height - y)
                    guard idat.read(into: bandStart, count: rows * rowLength) else { return false }
                    for r in 0..<rows {
                        let rowPtr = bandStart.advanced(by: r * rowLength)
                        let prevPtr = bandStart.advanced(by: (r - 1) * rowLength + 1)
                        guard
                            unfilterRowInPlace(
                                filter: rowPtr[0],
                                current: rowPtr.advanced(by: 1),
                                previous: prevPtr,
                                stride: stride,
                                bytesPerPixel: bpp,
                                hasPrevious: y + r > 0
                            )
                        else { return false }
                    }
                    guard
                        convertBandToRGBA(
                            format: parsed.format,
                            bandStart: bandStart,
                            rowLength: rowLength,
                            width: width,
                            rows: rows,
                            palettePointer: palettePtr,
                            paletteCount: paletteCount,
                            into: outBase.advanced(by: y * width)
                        )
                    else { return false }
                    if y + rows < height {
                        memcpy(
                            band.advanced(by: 1),
                            bandStart.advanced(by: (rows - 1) * rowLength + 1),
                            stride
                        )
                    }
                    y += rows
                }
                return idat.finish()
            }

            if let paletteTable {
                return paletteTable.withUnsafeBufferPointer { run($0.baseAddress) }
            }
            return run(nil)
        }
    }

    private static func decodeMip(
        _ parsed: ParsedPNG,
        data: Data,
        mip: BitmapMip,
        into output: UnsafeMutableBufferPointer<BitmapMip.Pixel>
    ) -> Bool {
        guard let outBase = output.baseAddress, output.count == mip.width * mip.height else { return false }
        let width = parsed.width
        let height = parsed.height
        let bpp = parsed.format.bytesPerPixel
        let stride = width * bpp
        let rowLength = 1 + stride
        let outWidth = mip.width
        let outHeight = mip.height

        var paletteTable: [BitmapMip.Pixel]?
        var paletteCount = 0
        if case .palette(let table, let count) = parsed.format {
            paletteTable = table
            paletteCount = count
        }

        // Fast direct 2×2 palette box filter without an intermediate RGBA band.
        if case .palette = parsed.format, width == outWidth * 2, height == outHeight * 2 {
            let bandRows = min(height, mipBandRows * 2)
            let band = UnsafeMutablePointer<UInt8>.allocate(capacity: (bandRows + 1) * rowLength)
            defer { band.deallocate() }
            let bandStart = band.advanced(by: rowLength)
            return data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    let idat = IDATStream(base: base, ranges: parsed.idatRanges),
                    let paletteTable
                else { return false }
                return paletteTable.withUnsafeBufferPointer { palBuf in
                    let palU32 = UnsafeRawPointer(palBuf.baseAddress!).assumingMemoryBound(to: UInt32.self)
                    let outU32 = UnsafeMutableRawPointer(outBase).assumingMemoryBound(to: UInt32.self)
                    let mask: UInt32 = 0x00FF_00FF
                    var y = 0
                    while y < height {
                        let rows = min(bandRows, height - y)
                        guard idat.read(into: bandStart, count: rows * rowLength) else { return false }
                        for r in 0..<rows {
                            let rowPtr = bandStart.advanced(by: r * rowLength)
                            let prevPtr = bandStart.advanced(by: (r - 1) * rowLength + 1)
                            guard
                                unfilterRowInPlace(
                                    filter: rowPtr[0],
                                    current: rowPtr.advanced(by: 1),
                                    previous: prevPtr,
                                    stride: stride,
                                    bytesPerPixel: bpp,
                                    hasPrevious: y + r > 0
                                )
                            else { return false }
                        }
                        if paletteCount < 256 {
                            for r in 0..<rows {
                                let src = bandStart.advanced(by: r * rowLength + 1)
                                for x in 0..<width where Int(src[x]) >= paletteCount {
                                    return false
                                }
                            }
                        }
                        var r = 0
                        while r + 1 < rows {
                            let s0 = bandStart.advanced(by: r * rowLength + 1)
                            let s1 = bandStart.advanced(by: (r + 1) * rowLength + 1)
                            let dst = outU32.advanced(by: ((y + r) >> 1) * outWidth)
                            for x in 0..<outWidth {
                                let x2 = x &<< 1
                                let t0 = palU32[Int(s0[x2])]
                                let t1 = palU32[Int(s0[x2 + 1])]
                                let b0 = palU32[Int(s1[x2])]
                                let b1 = palU32[Int(s1[x2 + 1])]
                                let rb =
                                    (((t0 & mask) &+ (t1 & mask) &+ (b0 & mask) &+ (b1 & mask)) &>> 2) & mask
                                let ga =
                                    ((((t0 &>> 8) & mask) &+ ((t1 &>> 8) & mask) &+ ((b0 &>> 8) & mask)
                                        &+ ((b1 &>> 8) & mask)) &>> 2) & mask
                                dst[x] = rb | (ga &<< 8)
                            }
                            r += 2
                        }
                        if y + rows < height {
                            memcpy(
                                band.advanced(by: 1),
                                bandStart.advanced(by: (rows - 1) * rowLength + 1),
                                stride
                            )
                        }
                        y += rows
                    }
                    return idat.finish()
                }
            }
        }

        // General streaming mip path (handles RGB, RGBA, and odd/1×N/N×1 dimensions).
        let vStep = min(2, height)
        let vWeights = height == 1 ? 1 : 2 + height % 2
        let overlap = max(0, vWeights - vStep)
        let maxOutPerBand = min(outHeight, mipBandRows)
        let maxBandSourceRows = (maxOutPerBand - 1) * vStep + vWeights

        let rawBand = UnsafeMutablePointer<UInt8>.allocate(capacity: (maxBandSourceRows + 1) * rowLength)
        defer { rawBand.deallocate() }
        let rawStart = rawBand.advanced(by: rowLength)

        let rgbaScratch = UnsafeMutablePointer<BitmapMip.Pixel>.allocate(capacity: width * maxBandSourceRows)
        defer { rgbaScratch.deallocate() }

        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                let idat = IDATStream(base: base, ranges: parsed.idatRanges)
            else { return false }

            func run(_ palettePtr: UnsafePointer<BitmapMip.Pixel>?) -> Bool {
                var outY = 0
                var carriedRows = 0
                var nextSourceY = 0
                while outY < outHeight {
                    let count = min(mipBandRows, outHeight - outY)
                    let neededSourceRows = (count - 1) * vStep + vWeights
                    let rowsToRead = neededSourceRows - carriedRows
                    guard rowsToRead >= 0, nextSourceY + rowsToRead <= height else { return false }
                    if rowsToRead > 0 {
                        let readDst = rawStart.advanced(by: carriedRows * rowLength)
                        guard idat.read(into: readDst, count: rowsToRead * rowLength) else { return false }
                        for r in 0..<rowsToRead {
                            let rowIndex = carriedRows + r
                            let rowPtr = rawStart.advanced(by: rowIndex * rowLength)
                            let prevPtr = rawStart.advanced(by: (rowIndex - 1) * rowLength + 1)
                            guard
                                unfilterRowInPlace(
                                    filter: rowPtr[0],
                                    current: rowPtr.advanced(by: 1),
                                    previous: prevPtr,
                                    stride: stride,
                                    bytesPerPixel: bpp,
                                    hasPrevious: nextSourceY + r > 0
                                )
                            else { return false }
                        }
                        guard
                            convertBandToRGBA(
                                format: parsed.format,
                                bandStart: readDst,
                                rowLength: rowLength,
                                width: width,
                                rows: rowsToRead,
                                palettePointer: palettePtr,
                                paletteCount: paletteCount,
                                into: rgbaScratch.advanced(by: carriedRows * width)
                            )
                        else { return false }
                        nextSourceY += rowsToRead
                    }
                    let destination = UnsafeMutableBufferPointer(
                        start: outBase.advanced(by: outY * outWidth),
                        count: count * outWidth
                    )
                    mip.filter(
                        UnsafeRawPointer(rgbaScratch),
                        sourceStride: width,
                        outputRows: count,
                        into: destination
                    )
                    outY += count
                    if outY < outHeight {
                        let nextCarried = overlap
                        memcpy(
                            rawBand.advanced(by: 1),
                            rawStart.advanced(by: (neededSourceRows - nextCarried - 1) * rowLength + 1),
                            stride
                        )
                        if nextCarried > 0 {
                            let srcOffset = (neededSourceRows - nextCarried) * rowLength
                            memmove(rawStart, rawStart.advanced(by: srcOffset), nextCarried * rowLength)
                            memmove(
                                rgbaScratch,
                                rgbaScratch.advanced(by: (neededSourceRows - nextCarried) * width),
                                nextCarried * width * 4
                            )
                        }
                        carriedRows = nextCarried
                    }
                }
                return idat.finish()
            }

            if let paletteTable {
                return paletteTable.withUnsafeBufferPointer { run($0.baseAddress) }
            }
            return run(nil)
        }
    }
}
