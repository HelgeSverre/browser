import CoreGraphics
import DOM
import Foundation
import Graphics
import JavaScript

/// Decoded image source ready for WebGL texture upload.
enum WebGLTexImageSource {
    case straightRGBA(bytes: [UInt8], width: Int, height: Int)
    case cgImage(CGImage)
    case blank(width: Int, height: Int)

    var width: Int {
        switch self {
        case .straightRGBA(_, let width, _): width
        case .cgImage(let image): image.width
        case .blank(let width, _): width
        }
    }

    var height: Int {
        switch self {
        case .straightRGBA(_, _, let height): height
        case .cgImage(let image): image.height
        case .blank(_, let height): height
        }
    }
}

/// Manages WebGL 1 & 2 `pixelStorei` state and CPU pixel extraction, flipping,
/// premultiplication, and format conversion for texture uploads and `readPixels`.
struct WebGLPixelStore {
    var unpackFlipY = false
    var unpackPremultiplyAlpha = false
    var unpackColorspaceConversion: UInt32 = WebGLConstants.browserDefaultWebGL
    var unpackAlignment: Int32 = 4
    var packAlignment: Int32 = 4

    // WebGL 2 parameters
    var unpackRowLength: Int32 = 0
    var unpackSkipRows: Int32 = 0
    var unpackSkipPixels: Int32 = 0
    var unpackImageHeight: Int32 = 0
    var unpackSkipImages: Int32 = 0
    var packRowLength: Int32 = 0
    var packSkipRows: Int32 = 0
    var packSkipPixels: Int32 = 0

    mutating func set(pname: UInt32, param: Int32, isWebGL2: Bool, backend: WebGLBackend) -> UInt32? {
        switch pname {
        case WebGLConstants.unpackFlipYWebGL:
            unpackFlipY = param != 0
            return nil
        case WebGLConstants.unpackPremultiplyAlphaWebGL:
            unpackPremultiplyAlpha = param != 0
            return nil
        case WebGLConstants.unpackColorspaceConversionWebGL:
            let mode = UInt32(bitPattern: param)
            guard mode == WebGLConstants.none || mode == WebGLConstants.browserDefaultWebGL else {
                return WebGLConstants.invalidEnum
            }
            unpackColorspaceConversion = mode
            return nil
        case WebGLConstants.unpackAlignment:
            guard param == 1 || param == 2 || param == 4 || param == 8 else {
                return WebGLConstants.invalidValue
            }
            unpackAlignment = param
            backend.pixelStorei(pname: pname, param: param)
            return nil
        case WebGLConstants.packAlignment:
            guard param == 1 || param == 2 || param == 4 || param == 8 else {
                return WebGLConstants.invalidValue
            }
            packAlignment = param
            backend.pixelStorei(pname: pname, param: param)
            return nil
        case WebGLConstants.unpackRowLength where isWebGL2:
            guard param >= 0 else { return WebGLConstants.invalidValue }
            unpackRowLength = param
            backend.pixelStorei(pname: pname, param: param)
            return nil
        case WebGLConstants.unpackSkipRows where isWebGL2:
            guard param >= 0 else { return WebGLConstants.invalidValue }
            unpackSkipRows = param
            backend.pixelStorei(pname: pname, param: param)
            return nil
        case WebGLConstants.unpackSkipPixels where isWebGL2:
            guard param >= 0 else { return WebGLConstants.invalidValue }
            unpackSkipPixels = param
            backend.pixelStorei(pname: pname, param: param)
            return nil
        case WebGLConstants.unpackImageHeight where isWebGL2:
            guard param >= 0 else { return WebGLConstants.invalidValue }
            unpackImageHeight = param
            backend.pixelStorei(pname: pname, param: param)
            return nil
        case WebGLConstants.unpackSkipImages where isWebGL2:
            guard param >= 0 else { return WebGLConstants.invalidValue }
            unpackSkipImages = param
            backend.pixelStorei(pname: pname, param: param)
            return nil
        case WebGLConstants.packRowLength where isWebGL2:
            guard param >= 0 else { return WebGLConstants.invalidValue }
            packRowLength = param
            backend.pixelStorei(pname: pname, param: param)
            return nil
        case WebGLConstants.packSkipRows where isWebGL2:
            guard param >= 0 else { return WebGLConstants.invalidValue }
            packSkipRows = param
            backend.pixelStorei(pname: pname, param: param)
            return nil
        case WebGLConstants.packSkipPixels where isWebGL2:
            guard param >= 0 else { return WebGLConstants.invalidValue }
            packSkipPixels = param
            backend.pixelStorei(pname: pname, param: param)
            return nil
        default:
            return WebGLConstants.invalidEnum
        }
    }

    func withTightUnpack(isWebGL2: Bool, backend: WebGLBackend, _ body: () -> Void) {
        let needsAlignment = unpackAlignment != 1
        let needsRow = isWebGL2 && unpackRowLength != 0
        let needsSkipRows = isWebGL2 && unpackSkipRows != 0
        let needsSkipPixels = isWebGL2 && unpackSkipPixels != 0
        let needsImageHeight = isWebGL2 && unpackImageHeight != 0
        let needsSkipImages = isWebGL2 && unpackSkipImages != 0

        if needsAlignment { backend.pixelStorei(pname: WebGLConstants.unpackAlignment, param: 1) }
        if needsRow { backend.pixelStorei(pname: WebGLConstants.unpackRowLength, param: 0) }
        if needsSkipRows { backend.pixelStorei(pname: WebGLConstants.unpackSkipRows, param: 0) }
        if needsSkipPixels { backend.pixelStorei(pname: WebGLConstants.unpackSkipPixels, param: 0) }
        if needsImageHeight { backend.pixelStorei(pname: WebGLConstants.unpackImageHeight, param: 0) }
        if needsSkipImages { backend.pixelStorei(pname: WebGLConstants.unpackSkipImages, param: 0) }

        body()

        if needsAlignment {
            backend.pixelStorei(pname: WebGLConstants.unpackAlignment, param: unpackAlignment)
        }
        if needsRow { backend.pixelStorei(pname: WebGLConstants.unpackRowLength, param: unpackRowLength) }
        if needsSkipRows { backend.pixelStorei(pname: WebGLConstants.unpackSkipRows, param: unpackSkipRows) }
        if needsSkipPixels {
            backend.pixelStorei(pname: WebGLConstants.unpackSkipPixels, param: unpackSkipPixels)
        }
        if needsImageHeight {
            backend.pixelStorei(pname: WebGLConstants.unpackImageHeight, param: unpackImageHeight)
        }
        if needsSkipImages {
            backend.pixelStorei(pname: WebGLConstants.unpackSkipImages, param: unpackSkipImages)
        }
    }

    // MARK: - DOM / Image Source Extraction

    /// Extracts an image source for `texImage2D`/`texSubImage2D`/`texImage3D`/`texSubImage3D`.
    /// Throws `SecurityError` when the source is not origin-clean per WebGL §4.2.
    static func extractDOMSource(
        _ value: JSValue,
        realm: CanvasRealm
    ) throws -> WebGLTexImageSource? {
        guard case .object(let object) = value else { return nil }

        if let imageData = object.hostState as? ImageData {
            let bytes = try realm.context.uint8ClampedArrayBytes(imageData.data, operation: "texImage2D")
            return .straightRGBA(bytes: bytes, width: imageData.width, height: imageData.height)
        }

        if let bitmap = object.hostState as? ImageBitmapState {
            guard !bitmap.closed, let image = bitmap.cgImage else {
                throw JSHostException("InvalidStateError", "The source ImageBitmap is closed")
            }
            guard bitmap.originClean else {
                throw JSHostException(
                    "SecurityError",
                    "The operation is insecure: cross-origin ImageBitmap cannot be uploaded to WebGL"
                )
            }
            return .cgImage(image)
        }

        if let canvas = object.hostState as? OffscreenCanvas {
            return try canvasSource(canvas.snapshot(), size: canvas.dimensions)
        }

        if let node = object.hostState as? Node, node.namespace == .html,
            let bridge = realm.context.hostObjectCache as? ScriptBridge
        {
            if node.tag == "img" {
                guard let selection = bridge.imageRequests.selection(for: node),
                    selection.state == .available,
                    let decoded = selection.image
                else {
                    return .blank(width: 0, height: 0)
                }
                guard decoded.originClean else {
                    throw JSHostException(
                        "SecurityError",
                        "The operation is insecure: cross-origin HTMLImageElement cannot be uploaded to WebGL"
                    )
                }
                return .cgImage(decoded.bitmap)
            }
            if node.tag == "canvas" {
                return try canvasSource(
                    bridge.canvases.snapshot(for: node),
                    size: bridge.canvases.dimensions(of: node)
                )
            }
        }

        return nil
    }

    private static func canvasSource(
        _ snapshot: (image: CGImage, originClean: Bool)?,
        size: CanvasDimensions
    ) throws -> WebGLTexImageSource {
        guard !size.isEmpty else { return .blank(width: 0, height: 0) }
        guard let snapshot else { return .blank(width: size.width, height: size.height) }
        guard snapshot.originClean else {
            throw JSHostException(
                "SecurityError",
                "The operation is insecure: a tainted canvas cannot be uploaded to WebGL"
            )
        }
        return .cgImage(snapshot.image)
    }

    // MARK: - DOM Pixel Conversion

    /// Converts a DOM/image source to tightly packed pixels in the requested WebGL `(format, type)`,
    /// applying `UNPACK_SKIP_PIXELS`/`UNPACK_SKIP_ROWS` (WebGL 2), `UNPACK_FLIP_Y_WEBGL`,
    /// and `UNPACK_PREMULTIPLY_ALPHA_WEBGL`.
    func convertDOMSource(
        _ source: WebGLTexImageSource,
        targetWidth: Int?,
        targetHeight: Int?,
        format: UInt32,
        type: UInt32,
        isWebGL2: Bool
    ) -> (width: Int, height: Int, bytes: [UInt8])? {
        let srcW = source.width
        let srcH = source.height
        let outW = targetWidth ?? srcW
        let outH = targetHeight ?? srcH
        guard outW > 0, outH > 0 else { return nil }

        let skipX = isWebGL2 ? Int(unpackSkipPixels) : 0
        let skipY = isWebGL2 ? Int(unpackSkipRows) : 0

        // Step 1: Produce an RGBA8 top-down buffer of size (outW x outH) with premultiplication matching unpackPremultiplyAlpha.
        var rgba = extractRGBA8(
            source,
            skipX: skipX,
            skipY: skipY,
            outWidth: outW,
            outHeight: outH,
            wantPremultiplied: unpackPremultiplyAlpha
        )

        // Step 2: Apply UNPACK_FLIP_Y_WEBGL.
        if unpackFlipY && outH > 1 {
            let rowBytes = outW * 4
            var temp = [UInt8](repeating: 0, count: rowBytes)
            for y in 0..<(outH / 2) {
                let top = y * rowBytes
                let bottom = (outH - 1 - y) * rowBytes
                rgba.withUnsafeMutableBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    temp.withUnsafeMutableBytes { tmp in
                        guard let tmpBase = tmp.baseAddress else { return }
                        memcpy(tmpBase, base.advanced(by: top), rowBytes)
                        memcpy(base.advanced(by: top), base.advanced(by: bottom), rowBytes)
                        memcpy(base.advanced(by: bottom), tmpBase, rowBytes)
                    }
                }
            }
        }

        // Step 3: Pack RGBA8 into the target WebGL format & type (tightly packed, alignment = 1).
        guard let packed = Self.packRGBA8(rgba, width: outW, height: outH, format: format, type: type) else {
            return nil
        }
        return (outW, outH, packed)
    }

    private func extractRGBA8(
        _ source: WebGLTexImageSource,
        skipX: Int,
        skipY: Int,
        outWidth: Int,
        outHeight: Int,
        wantPremultiplied: Bool
    ) -> [UInt8] {
        var result = [UInt8](repeating: 0, count: outWidth * outHeight * 4)

        switch source {
        case .blank:
            return result

        case .straightRGBA(let bytes, let srcW, let srcH):
            let copyW = max(0, min(outWidth, srcW - skipX))
            let copyH = max(0, min(outHeight, srcH - skipY))
            if copyW > 0 && copyH > 0 {
                for y in 0..<copyH {
                    let srcRow = ((y + skipY) * srcW + skipX) * 4
                    let dstRow = y * outWidth * 4
                    let count = copyW * 4
                    if srcRow >= 0 && srcRow + count <= bytes.count {
                        result.replaceSubrange(
                            dstRow..<(dstRow + count),
                            with: bytes[srcRow..<(srcRow + count)]
                        )
                    }
                }
            }
            if wantPremultiplied {
                Self.premultiplyRGBA8(&result)
            }
            return result

        case .cgImage(let image):
            let srcW = image.width
            let srcH = image.height
            guard srcW > 0, srcH > 0 else { return result }

            // Fast path: straight RGBA8 CGImage when caller wants straight alpha.
            let isStraightRGBA8 =
                image.bitsPerComponent == 8
                && image.bitsPerPixel == 32
                && image.alphaInfo == .last
                && (image.bitmapInfo.contains(.byteOrder32Big)
                    || !image.bitmapInfo.contains(.byteOrder32Little))

            if isStraightRGBA8, let rawData = image.dataProvider?.data {
                let srcBytesPerRow = image.bytesPerRow
                let ptr = CFDataGetBytePtr(rawData)
                let totalLen = CFDataGetLength(rawData)
                if let ptr {
                    let copyW = max(0, min(outWidth, srcW - skipX))
                    let copyH = max(0, min(outHeight, srcH - skipY))
                    for y in 0..<copyH {
                        let srcOffset = (y + skipY) * srcBytesPerRow + skipX * 4
                        let dstOffset = y * outWidth * 4
                        let byteCount = copyW * 4
                        if srcOffset >= 0 && srcOffset + byteCount <= totalLen {
                            result.withUnsafeMutableBytes { dstRaw in
                                if let dstBase = dstRaw.baseAddress {
                                    memcpy(
                                        dstBase.advanced(by: dstOffset),
                                        ptr.advanced(by: srcOffset),
                                        byteCount
                                    )
                                }
                            }
                        }
                    }
                    if wantPremultiplied {
                        Self.premultiplyRGBA8(&result)
                    }
                    return result
                }
            }

            // General path: render CGImage into premultiplied RGBA8 sRGB bitmap context.
            var full = [UInt8](repeating: 0, count: srcW * srcH * 4)
            let bitmapInfo = CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            )
            if let space = CGColorSpace(name: CGColorSpace.sRGB) {
                full.withUnsafeMutableBytes { raw in
                    guard
                        let cg = CGContext(
                            data: raw.baseAddress,
                            width: srcW,
                            height: srcH,
                            bitsPerComponent: 8,
                            bytesPerRow: srcW * 4,
                            space: space,
                            bitmapInfo: bitmapInfo.rawValue
                        )
                    else { return }
                    cg.draw(image, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))
                }
            }

            if !wantPremultiplied {
                Self.unpremultiplyRGBA8(&full)
            }

            if skipX == 0 && skipY == 0 && outWidth == srcW && outHeight == srcH {
                return full
            }
            let copyW = max(0, min(outWidth, srcW - skipX))
            let copyH = max(0, min(outHeight, srcH - skipY))
            if copyW > 0 && copyH > 0 {
                for y in 0..<copyH {
                    let srcRow = ((y + skipY) * srcW + skipX) * 4
                    let dstRow = y * outWidth * 4
                    let count = copyW * 4
                    if srcRow >= 0 && srcRow + count <= full.count {
                        result.replaceSubrange(
                            dstRow..<(dstRow + count),
                            with: full[srcRow..<(srcRow + count)]
                        )
                    }
                }
            }
            return result
        }
    }

    // Fixed-point 16-bit reciprocal table matching `min(255, (c * 255 + a / 2) / a)` for all
    // (c, a) in 0...255 x 1...254 using `((c * scale + 32768) >> 16)`.
    private static let unpremultiplyScaleTable: [UInt32] = (0..<256).map { a in
        guard a > 0 else { return 0 }
        return ((255 << 16) + UInt32(a) - 1) / UInt32(a)
    }

    static func premultiplyRGBA8(_ bytes: inout [UInt8]) {
        bytes.withUnsafeMutableBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            let count = buf.count & ~3
            var i = 0
            while i < count {
                let a = UInt32(ptr[i + 3])
                if a == 0 {
                    ptr[i] = 0
                    ptr[i + 1] = 0
                    ptr[i + 2] = 0
                } else if a != 255 {
                    let rn = UInt32(ptr[i]) &* a &+ 128
                    let gn = UInt32(ptr[i + 1]) &* a &+ 128
                    let bn = UInt32(ptr[i + 2]) &* a &+ 128
                    ptr[i] = UInt8((rn &+ (rn >> 8)) >> 8)
                    ptr[i + 1] = UInt8((gn &+ (gn >> 8)) >> 8)
                    ptr[i + 2] = UInt8((bn &+ (bn >> 8)) >> 8)
                }
                i += 4
            }
        }
    }

    static func unpremultiplyRGBA8(_ bytes: inout [UInt8]) {
        unpremultiplyScaleTable.withUnsafeBufferPointer { lut in
            guard let scaleTable = lut.baseAddress else { return }
            bytes.withUnsafeMutableBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return }
                let count = buf.count & ~3
                var i = 0
                while i < count {
                    let a = Int(ptr[i + 3])
                    if a != 0 && a != 255 {
                        let scale = scaleTable[a]
                        let r = (UInt32(ptr[i]) &* scale &+ 32_768) >> 16
                        let g = (UInt32(ptr[i + 1]) &* scale &+ 32_768) >> 16
                        let b = (UInt32(ptr[i + 2]) &* scale &+ 32_768) >> 16
                        ptr[i] = r > 255 ? 255 : UInt8(r)
                        ptr[i + 1] = g > 255 ? 255 : UInt8(g)
                        ptr[i + 2] = b > 255 ? 255 : UInt8(b)
                    }
                    i += 4
                }
            }
        }
    }

    private static func packRGBA8(
        _ rgba: [UInt8],
        width: Int,
        height: Int,
        format: UInt32,
        type: UInt32
    ) -> [UInt8]? {
        let pixelCount = width * height
        switch (format, type) {
        case (WebGLConstants.rgba, WebGLConstants.unsignedByte),
            (WebGLConstants.rgbaInteger, WebGLConstants.unsignedByte),
            (WebGLConstants.srgb8Alpha8, WebGLConstants.unsignedByte):
            return rgba

        case (WebGLConstants.rgb, WebGLConstants.unsignedByte),
            (WebGLConstants.rgbInteger, WebGLConstants.unsignedByte),
            (WebGLConstants.srgb, WebGLConstants.unsignedByte):
            var out = [UInt8](repeating: 0, count: pixelCount * 3)
            for p in 0..<pixelCount {
                out[p * 3] = rgba[p * 4]
                out[p * 3 + 1] = rgba[p * 4 + 1]
                out[p * 3 + 2] = rgba[p * 4 + 2]
            }
            return out

        case (WebGLConstants.alpha, WebGLConstants.unsignedByte):
            var out = [UInt8](repeating: 0, count: pixelCount)
            for p in 0..<pixelCount { out[p] = rgba[p * 4 + 3] }
            return out

        case (WebGLConstants.luminance, WebGLConstants.unsignedByte),
            (WebGLConstants.red, WebGLConstants.unsignedByte),
            (WebGLConstants.redInteger, WebGLConstants.unsignedByte):
            var out = [UInt8](repeating: 0, count: pixelCount)
            for p in 0..<pixelCount { out[p] = rgba[p * 4] }
            return out

        case (WebGLConstants.luminanceAlpha, WebGLConstants.unsignedByte):
            var out = [UInt8](repeating: 0, count: pixelCount * 2)
            for p in 0..<pixelCount {
                out[p * 2] = rgba[p * 4]
                out[p * 2 + 1] = rgba[p * 4 + 3]
            }
            return out

        case (WebGLConstants.rg, WebGLConstants.unsignedByte),
            (WebGLConstants.rgInteger, WebGLConstants.unsignedByte):
            var out = [UInt8](repeating: 0, count: pixelCount * 2)
            for p in 0..<pixelCount {
                out[p * 2] = rgba[p * 4]
                out[p * 2 + 1] = rgba[p * 4 + 1]
            }
            return out

        case (WebGLConstants.rgba, WebGLConstants.unsignedShort4444):
            var out = [UInt16](repeating: 0, count: pixelCount)
            for p in 0..<pixelCount {
                let r = UInt16(rgba[p * 4] >> 4)
                let g = UInt16(rgba[p * 4 + 1] >> 4)
                let b = UInt16(rgba[p * 4 + 2] >> 4)
                let a = UInt16(rgba[p * 4 + 3] >> 4)
                out[p] = (r << 12) | (g << 8) | (b << 4) | a
            }
            return out.withUnsafeBytes { Array($0) }

        case (WebGLConstants.rgba, WebGLConstants.unsignedShort5551):
            var out = [UInt16](repeating: 0, count: pixelCount)
            for p in 0..<pixelCount {
                let r = UInt16(rgba[p * 4] >> 3)
                let g = UInt16(rgba[p * 4 + 1] >> 3)
                let b = UInt16(rgba[p * 4 + 2] >> 3)
                let a = UInt16(rgba[p * 4 + 3] >= 128 ? 1 : 0)
                out[p] = (r << 11) | (g << 6) | (b << 1) | a
            }
            return out.withUnsafeBytes { Array($0) }

        case (WebGLConstants.rgb, WebGLConstants.unsignedShort565):
            var out = [UInt16](repeating: 0, count: pixelCount)
            for p in 0..<pixelCount {
                let r = UInt16(rgba[p * 4] >> 3)
                let g = UInt16(rgba[p * 4 + 1] >> 2)
                let b = UInt16(rgba[p * 4 + 2] >> 3)
                out[p] = (r << 11) | (g << 5) | b
            }
            return out.withUnsafeBytes { Array($0) }

        case (_, WebGLConstants.float):
            let channels = channelCount(for: format)
            guard channels > 0 else { return nil }
            var floats = [Float](repeating: 0, count: pixelCount * channels)
            for p in 0..<pixelCount {
                let r = Float(rgba[p * 4]) / 255.0
                let g = Float(rgba[p * 4 + 1]) / 255.0
                let b = Float(rgba[p * 4 + 2]) / 255.0
                let a = Float(rgba[p * 4 + 3]) / 255.0
                writeFloatChannels(format: format, r: r, g: g, b: b, a: a, into: &floats, at: p * channels)
            }
            return floats.withUnsafeBytes { Array($0) }

        case (_, WebGLConstants.halfFloat), (_, WebGLConstants.halfFloatOES):
            let channels = channelCount(for: format)
            guard channels > 0 else { return nil }
            var halves = [UInt16](repeating: 0, count: pixelCount * channels)
            for p in 0..<pixelCount {
                let r = floatToHalf(Float(rgba[p * 4]) / 255.0)
                let g = floatToHalf(Float(rgba[p * 4 + 1]) / 255.0)
                let b = floatToHalf(Float(rgba[p * 4 + 2]) / 255.0)
                let a = floatToHalf(Float(rgba[p * 4 + 3]) / 255.0)
                writeHalfChannels(format: format, r: r, g: g, b: b, a: a, into: &halves, at: p * channels)
            }
            return halves.withUnsafeBytes { Array($0) }

        default:
            return nil
        }
    }

    // MARK: - TypedArray Pixel Transformations

    /// Transforms client-supplied TypedArray pixel bytes when `UNPACK_FLIP_Y_WEBGL`
    /// or `UNPACK_PREMULTIPLY_ALPHA_WEBGL` is enabled. Returns tightly packed bytes
    /// (alignment = 1, skip = 0, rowLength = 0).
    func transformTypedArrayPixels(
        _ source: UnsafeRawBufferPointer,
        width: Int,
        height: Int,
        depth: Int,
        format: UInt32,
        type: UInt32,
        isWebGL2: Bool
    ) -> [UInt8]? {
        guard let bpp = Self.bytesPerPixel(format: format, type: type), width > 0, height > 0, depth > 0
        else {
            return nil
        }

        let rowPixels = (isWebGL2 && unpackRowLength > 0) ? Int(unpackRowLength) : width
        let unalignedRowBytes = rowPixels * bpp
        let align = max(1, Int(unpackAlignment))
        let srcRowStride = ((unalignedRowBytes + align - 1) / align) * align
        let imageRows = (isWebGL2 && unpackImageHeight > 0) ? Int(unpackImageHeight) : height
        let srcSliceStride = srcRowStride * imageRows
        let skipPixels = isWebGL2 ? Int(unpackSkipPixels) : 0
        let skipRows = isWebGL2 ? Int(unpackSkipRows) : 0
        let skipImages = isWebGL2 ? Int(unpackSkipImages) : 0

        let dstRowBytes = width * bpp
        let dstSliceBytes = dstRowBytes * height
        var output = [UInt8](repeating: 0, count: dstSliceBytes * depth)
        let srcBase = source.baseAddress

        let copied: Bool = output.withUnsafeMutableBytes { dstRaw in
            guard let dstBase = dstRaw.baseAddress else { return false }
            for z in 0..<depth {
                let srcSliceBase = (z + skipImages) * srcSliceStride
                let dstSliceBase = z * dstSliceBytes
                for y in 0..<height {
                    let srcY = unpackFlipY ? (height - 1 - y) : y
                    let srcOffset = srcSliceBase + (srcY + skipRows) * srcRowStride + skipPixels * bpp
                    let dstOffset = dstSliceBase + y * dstRowBytes
                    guard srcOffset >= 0, srcOffset + dstRowBytes <= source.count else {
                        return false
                    }
                    if let srcBase, dstRowBytes > 0 {
                        memcpy(dstBase.advanced(by: dstOffset), srcBase.advanced(by: srcOffset), dstRowBytes)
                    }
                }
            }
            return true
        }
        guard copied else { return nil }

        if unpackPremultiplyAlpha {
            Self.premultiplyPacked(&output, format: format, type: type)
        }

        return output
    }

    private static func premultiplyPacked(_ bytes: inout [UInt8], format: UInt32, type: UInt32) {
        switch (format, type) {
        case (WebGLConstants.rgba, WebGLConstants.unsignedByte):
            premultiplyRGBA8(&bytes)
        case (WebGLConstants.luminanceAlpha, WebGLConstants.unsignedByte):
            for i in stride(from: 0, to: bytes.count, by: 2) {
                let a = Int(bytes[i + 1])
                bytes[i] = UInt8((Int(bytes[i]) * a + 127) / 255)
            }
        case (WebGLConstants.rgba, WebGLConstants.float):
            bytes.withUnsafeMutableBytes { raw in
                let floats = raw.bindMemory(to: Float.self)
                for i in stride(from: 0, to: floats.count, by: 4) {
                    let a = floats[i + 3]
                    floats[i] *= a
                    floats[i + 1] *= a
                    floats[i + 2] *= a
                }
            }
        default:
            break
        }
    }

    // MARK: - Format Sizing & Helpers

    static func channelCount(for format: UInt32) -> Int {
        switch format {
        case WebGLConstants.alpha, WebGLConstants.luminance, WebGLConstants.red,
            WebGLConstants.redInteger, WebGLConstants.depthComponent:
            1
        case WebGLConstants.luminanceAlpha, WebGLConstants.rg, WebGLConstants.rgInteger:
            2
        case WebGLConstants.rgb, WebGLConstants.rgbInteger, WebGLConstants.srgb:
            3
        case WebGLConstants.rgba, WebGLConstants.rgbaInteger, WebGLConstants.srgb8Alpha8:
            4
        default:
            0
        }
    }

    static func bytesPerPixel(format: UInt32, type: UInt32) -> Int? {
        switch type {
        case WebGLConstants.unsignedShort4444,
            WebGLConstants.unsignedShort5551,
            WebGLConstants.unsignedShort565:
            return 2
        case WebGLConstants.unsignedInt2101010Rev,
            WebGLConstants.unsignedInt10f11f11fRev,
            WebGLConstants.unsignedInt5999Rev,
            WebGLConstants.unsignedInt248:
            return 4
        case WebGLConstants.float32UnsignedInt248Rev:
            return 8
        default:
            break
        }

        let componentSize: Int
        switch type {
        case WebGLConstants.byte, WebGLConstants.unsignedByte: componentSize = 1
        case WebGLConstants.short, WebGLConstants.unsignedShort,
            WebGLConstants.halfFloat, WebGLConstants.halfFloatOES:
            componentSize = 2
        case WebGLConstants.int, WebGLConstants.unsignedInt, WebGLConstants.float:
            componentSize = 4
        default:
            return nil
        }
        let channels = channelCount(for: format)
        guard channels > 0 else { return nil }
        return channels * componentSize
    }

    /// Computes minimum byte count required for `readPixels` given current pack parameters.
    func readPixelsByteSize(width: Int, height: Int, format: UInt32, type: UInt32, isWebGL2: Bool) -> Int? {
        guard width > 0, height > 0, let bpp = Self.bytesPerPixel(format: format, type: type) else {
            return nil
        }
        let rowPixels = (isWebGL2 && packRowLength > 0) ? Int(packRowLength) : width
        let align = max(1, Int(packAlignment))
        let rowStride = ((rowPixels * bpp + align - 1) / align) * align
        let skipRows = isWebGL2 ? Int(packSkipRows) : 0
        let skipPixels = isWebGL2 ? Int(packSkipPixels) : 0
        let lastRowBytes = (skipPixels + width) * bpp
        if height == 1 && skipRows == 0 {
            return lastRowBytes
        }
        return (skipRows + height - 1) * rowStride + lastRowBytes
    }

    private static func writeFloatChannels(
        format: UInt32,
        r: Float,
        g: Float,
        b: Float,
        a: Float,
        into out: inout [Float],
        at index: Int
    ) {
        switch format {
        case WebGLConstants.alpha:
            out[index] = a
        case WebGLConstants.luminance, WebGLConstants.red:
            out[index] = r
        case WebGLConstants.luminanceAlpha:
            out[index] = r
            out[index + 1] = a
        case WebGLConstants.rg:
            out[index] = r
            out[index + 1] = g
        case WebGLConstants.rgb:
            out[index] = r
            out[index + 1] = g
            out[index + 2] = b
        case WebGLConstants.rgba:
            out[index] = r
            out[index + 1] = g
            out[index + 2] = b
            out[index + 3] = a
        default:
            break
        }
    }

    private static func writeHalfChannels(
        format: UInt32,
        r: UInt16,
        g: UInt16,
        b: UInt16,
        a: UInt16,
        into out: inout [UInt16],
        at index: Int
    ) {
        switch format {
        case WebGLConstants.alpha:
            out[index] = a
        case WebGLConstants.luminance, WebGLConstants.red:
            out[index] = r
        case WebGLConstants.luminanceAlpha:
            out[index] = r
            out[index + 1] = a
        case WebGLConstants.rg:
            out[index] = r
            out[index + 1] = g
        case WebGLConstants.rgb:
            out[index] = r
            out[index + 1] = g
            out[index + 2] = b
        case WebGLConstants.rgba:
            out[index] = r
            out[index + 1] = g
            out[index + 2] = b
            out[index + 3] = a
        default:
            break
        }
    }

    private static func floatToHalf(_ value: Float) -> UInt16 {
        let f = value.bitPattern
        let sign = UInt16((f >> 16) & 0x8000)
        let exp = Int((f >> 23) & 0xFF)
        let mant = f & 0x007F_FFFF
        if exp == 0xFF {
            return sign | (mant != 0 ? 0x7E00 : 0x7C00)
        }
        let newExp = exp - 127 + 15
        if newExp >= 31 {
            return sign | 0x7C00
        }
        if newExp <= 0 {
            if newExp < -10 { return sign }
            let fullMant = mant | 0x0080_0000
            let shift = UInt32(14 - newExp)
            return sign | UInt16(fullMant >> shift)
        }
        return sign | UInt16(newExp << 10) | UInt16(mant >> 13)
    }
}
