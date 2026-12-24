import CoreGraphics
import DOM
import Foundation
import Graphics
import ImageIO
import JavaScript
import Layout

/// Backing state for HTML's `ImageBitmap` interface (§9.10).
/// Exposes `cgImage` and `originClean` for Canvas 2D and WebGL consumers.
package final class ImageBitmapState: JSHostCloneableTransferable {
    final class Snapshot: JSHostCloneMetadata, @unchecked Sendable {
        let cgImage: CGImage
        let originClean: Bool

        init(cgImage: CGImage, originClean: Bool) {
            self.cgImage = cgImage
            self.originClean = originClean
        }

        var structuredCloneByteCount: Int {
            cgImage.width * cgImage.height * 4
        }

        func restore(references: [JSValue], in context: JSContext) throws -> AnyObject {
            ImageBitmapState(cgImage: cgImage, originClean: originClean)
        }
    }

    package private(set) var cgImage: CGImage?
    package let originClean: Bool
    package private(set) var closed = false

    package var width: Int { closed ? 0 : (cgImage?.width ?? 0) }
    package var height: Int { closed ? 0 : (cgImage?.height ?? 0) }

    package init(cgImage: CGImage, originClean: Bool) {
        self.cgImage = cgImage
        self.originClean = originClean
    }

    package func close() {
        cgImage = nil
        closed = true
    }

    package func prepareStructuredClone(transferring: Bool) throws -> any JSImmutableClone {
        guard !closed, let image = cgImage, originClean else {
            throw JSStructuredCloneError.unsupportedValue
        }
        return Snapshot(cgImage: image, originClean: originClean)
    }

    package func commitTransfer() {
        close()
    }

    package static func from(_ value: JSValue) throws -> ImageBitmapState {
        guard case .object(let object) = value, let state = object.hostState as? ImageBitmapState else {
            throw JSError.type("Expected an ImageBitmap")
        }
        return state
    }
}

/// HTML §9.10 `ImageBitmap` and `createImageBitmap()`.
enum ImageBitmap {
    private static let prototypeSlot = JSHostSlot("ImageBitmap prototype")

    private enum Orientation {
        case fromImage
        case none
        case flipY
    }

    private enum PremultiplyAlpha {
        case `default`
        case none
        case premultiply
    }

    private enum ResizeQuality {
        case low
        case medium
        case high
        case pixelated

        var cgQuality: CGInterpolationQuality {
            switch self {
            case .low: .low
            case .medium: .medium
            case .high: .high
            case .pixelated: .none
            }
        }
    }

    private struct Options {
        var orientation: Orientation = .fromImage
        var premultiplyAlpha: PremultiplyAlpha = .default
        var resizeWidth: Int?
        var resizeHeight: Int?
        var resizeQuality: ResizeQuality = .low

        init(_ value: JSValue?, in context: JSContext) throws {
            guard let value else { return }
            switch value {
            case .undefined, .null:
                return
            case .object:
                break
            default:
                throw JSError.type("Expected ImageBitmapOptions dictionary")
            }

            if let text = try Self.optionalString("imageOrientation", in: value, context: context) {
                switch text {
                case "from-image": orientation = .fromImage
                case "none": orientation = .none
                case "flipY": orientation = .flipY
                default: throw JSError.type("Invalid imageOrientation value")
                }
            }
            if let text = try Self.optionalString("premultiplyAlpha", in: value, context: context) {
                switch text {
                case "default": premultiplyAlpha = .default
                case "none": premultiplyAlpha = .none
                case "premultiply": premultiplyAlpha = .premultiply
                default: throw JSError.type("Invalid premultiplyAlpha value")
                }
            }
            if let text = try Self.optionalString("colorSpaceConversion", in: value, context: context) {
                switch text {
                case "default", "none": break
                default: throw JSError.type("Invalid colorSpaceConversion value")
                }
            }
            if let width = try Self.optionalEnforceRangeUnsignedLong(
                "resizeWidth",
                in: value,
                context: context
            ) {
                guard width > 0 else {
                    throw JSHostException("InvalidStateError", "resizeWidth must be greater than 0")
                }
                resizeWidth = width
            }
            if let height = try Self.optionalEnforceRangeUnsignedLong(
                "resizeHeight",
                in: value,
                context: context
            ) {
                guard height > 0 else {
                    throw JSHostException("InvalidStateError", "resizeHeight must be greater than 0")
                }
                resizeHeight = height
            }
            if let text = try Self.optionalString("resizeQuality", in: value, context: context) {
                switch text {
                case "low": resizeQuality = .low
                case "medium": resizeQuality = .medium
                case "high": resizeQuality = .high
                case "pixelated": resizeQuality = .pixelated
                default: throw JSError.type("Invalid resizeQuality value")
                }
            }
        }

        private static func optionalString(
            _ key: String,
            in object: JSValue,
            context: JSContext
        ) throws -> String? {
            let field = try context.property(key, of: object)
            if case .undefined = field { return nil }
            return try context.string(field)
        }

        private static func optionalEnforceRangeUnsignedLong(
            _ key: String,
            in object: JSValue,
            context: JSContext
        ) throws -> Int? {
            let field = try context.property(key, of: object)
            if case .undefined = field { return nil }
            let raw = try context.number(field).rounded(.towardZero)
            guard raw.isFinite, let value = UInt32(exactly: raw) else {
                throw JSError.type("Invalid \(key) dimension")
            }
            return Int(value)
        }
    }

    private struct CropRect {
        let x: Int
        let y: Int
        let width: Int
        let height: Int
    }

    private static let premultipliedFormat = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    )
    private static let straightFormat = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.last.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    )

    @discardableResult
    static func install(in context: JSContext) -> JSObject {
        let prototype = context.installHostInterface("ImageBitmap") { api in
            api.getter("width") { .number(Double(try ImageBitmapState.from($0).width)) }
            api.getter("height") { .number(Double(try ImageBitmapState.from($0).height)) }
            api.method("close", length: 0) { receiver, _ in
                try ImageBitmapState.from(receiver).close()
                return .undefined
            }
        }
        prototypeSlot[context.globalObject] = .object(prototype)
        context.registerClonePrototype(for: ImageBitmapState.Snapshot.self) { _ in prototype }

        let create = context.makeHostFunction("createImageBitmap", length: 1) { [weak context] arguments in
            guard let context else { return .undefined }
            let promise = try context.makePromise()
            do {
                let state = try createBitmap(arguments: arguments, in: context)
                try context.resolve(promise, with: .object(try make(state, in: context)))
            } catch {
                try context.reject(promise, because: error)
            }
            return promise.value
        }
        context.globalObject["createImageBitmap"] = .object(create)
        return prototype
    }

    static func make(_ state: ImageBitmapState, in context: JSContext) throws -> JSObject {
        guard case .object(let prototype)? = prototypeSlot[context.globalObject] else {
            throw JSError.host("ImageBitmap is not installed")
        }
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = state
        return object
    }

    private static func createBitmap(arguments: [JSValue], in context: JSContext) throws -> ImageBitmapState {
        guard let sourceValue = arguments.first else {
            throw JSError.type("createImageBitmap requires an image source")
        }
        let crop: CropRect?
        let optionsValue: JSValue?
        switch arguments.count {
        case 1:
            crop = nil
            optionsValue = nil
        case 2:
            crop = nil
            optionsValue = arguments[1]
        case 5...:
            let sx = Int(try context.int32(arguments[1]))
            let sy = Int(try context.int32(arguments[2]))
            let sw = Int(try context.int32(arguments[3]))
            let sh = Int(try context.int32(arguments[4]))
            guard sw != 0, sh != 0 else {
                throw JSError.range("Source rectangle width and height must be non-zero")
            }
            crop = CropRect(
                x: sw < 0 ? sx + sw : sx,
                y: sh < 0 ? sy + sh : sy,
                width: abs(sw),
                height: abs(sh)
            )
            optionsValue = arguments.count >= 6 ? arguments[5] : nil
        default:
            throw JSError.type("Invalid number of arguments to createImageBitmap")
        }

        let options = try Options(optionsValue, in: context)
        let (sourceImage, originClean) = try decodeSource(sourceValue, options: options, in: context)
        let output = try process(sourceImage, crop: crop, options: options)
        return ImageBitmapState(cgImage: output, originClean: originClean)
    }

    private static func decodeSource(
        _ value: JSValue,
        options: Options,
        in context: JSContext
    ) throws -> (CGImage, Bool) {
        guard case .object(let object) = value else {
            throw JSError.type("Unsupported ImageBitmap source")
        }
        if let blob = object.resolvingView.hostState as? ScriptBlob {
            let image = try decodeBlob(blob, applyEXIF: options.orientation != .none)
            return (image, true)
        }
        if let imageData = object.hostState as? ImageData {
            let bytes: [UInt8]
            do {
                bytes = try context.uint8ClampedArrayBytes(imageData.data, operation: "createImageBitmap")
            } catch JSError.type {
                throw JSHostException("InvalidStateError", "The ImageData buffer is detached")
            }
            guard
                let image = makeCGImage(straightRGBA: bytes, width: imageData.width, height: imageData.height)
            else {
                throw JSHostException("InvalidStateError", "Could not create image from ImageData")
            }
            return (image, true)
        }
        if let bitmap = object.hostState as? ImageBitmapState {
            guard !bitmap.closed, let image = bitmap.cgImage else {
                throw JSHostException("InvalidStateError", "The source ImageBitmap is closed")
            }
            return (image, bitmap.originClean)
        }
        if let canvas = object.hostState as? OffscreenCanvas {
            guard let snapshot = canvas.snapshot() else {
                throw JSHostException("InvalidStateError", "The OffscreenCanvas has no pixels")
            }
            return snapshot
        }
        if let node = object.hostState as? Node, node.namespace == .html,
            let bridge = context.hostObjectCache as? ScriptBridge
        {
            if node.tag == "img" {
                guard let selection = bridge.imageRequests.selection(for: node),
                    selection.state == .available,
                    let decoded = selection.image,
                    decoded.bitmap.width > 0,
                    decoded.bitmap.height > 0
                else {
                    throw JSHostException("InvalidStateError", "The HTMLImageElement is not usable")
                }
                return (decoded.bitmap, decoded.originClean)
            }
            if node.tag == "canvas" {
                guard let snapshot = bridge.canvases.snapshot(for: node) else {
                    throw JSHostException("InvalidStateError", "The HTMLCanvasElement has zero size")
                }
                return snapshot
            }
        }
        throw JSError.type("Unsupported ImageBitmap source")
    }

    private static func decodeBlob(_ blob: ScriptBlob, applyEXIF: Bool) throws -> CGImage {
        let data = blob.bytes
        guard !data.isEmpty else {
            throw JSHostException("InvalidStateError", "Cannot decode empty image data")
        }
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
            CGImageSourceGetCount(source) > 0,
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int,
            DecodedImage.canRepresentRGBA(width: width, height: height)
        {
            let orientation = (properties[kCGImagePropertyOrientation] as? Int) ?? 1
            let maximumSide = DecodedImage.maximumTextureDimension
            let needsThumbnail = max(width, height) > maximumSide || (applyEXIF && orientation != 1)
            if needsThumbnail {
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: min(max(width, height), maximumSide),
                    kCGImageSourceCreateThumbnailWithTransform: applyEXIF,
                    kCGImageSourceShouldCacheImmediately: true,
                ]
                if let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                    return image
                }
            }
            if let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                return image
            }
        }
        if blob.type == "image/svg+xml" || looksLikeSVG(data),
            let root = SVGImage.parse(data),
            let decoded = SVGImage.standalone(root)
        {
            return decoded.bitmap
        }
        throw JSHostException("InvalidStateError", "The source image could not be decoded")
    }

    private static func looksLikeSVG(_ data: Data) -> Bool {
        let trimmed = data.drop { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }
        return trimmed.starts(with: "<svg".utf8) || trimmed.starts(with: "<?xml".utf8)
    }

    private static func makeCGImage(straightRGBA bytes: [UInt8], width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, bytes.count >= width * height * 4,
            let space = CGColorSpace(name: CGColorSpace.sRGB),
            let provider = CGDataProvider(data: Data(bytes) as CFData)
        else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: straightFormat,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private static func process(
        _ source: CGImage,
        crop: CropRect?,
        options: Options
    ) throws -> CGImage {
        let srcW = source.width
        let srcH = source.height
        let rect = crop ?? CropRect(x: 0, y: 0, width: srcW, height: srcH)
        let dstW: Int
        let dstH: Int
        switch (options.resizeWidth, options.resizeHeight) {
        case (let w?, let h?):
            dstW = w
            dstH = h
        case (let w?, nil):
            dstW = w
            dstH = max(1, Int((Double(rect.height) * Double(w) / Double(rect.width)).rounded()))
        case (nil, let h?):
            dstH = h
            dstW = max(1, Int((Double(rect.width) * Double(h) / Double(rect.height)).rounded()))
        case (nil, nil):
            dstW = rect.width
            dstH = rect.height
        }
        guard DecodedImage.canRepresentRGBA(width: dstW, height: dstH),
            dstW <= DecodedImage.maximumTextureDimension,
            dstH <= DecodedImage.maximumTextureDimension
        else {
            throw JSHostException("InvalidStateError", "ImageBitmap dimensions exceed supported limits")
        }

        let isIdentityCrop = rect.x == 0 && rect.y == 0 && rect.width == srcW && rect.height == srcH
        let isIdentitySize = dstW == srcW && dstH == srcH
        let flipY = options.orientation == .flipY
        if isIdentityCrop, isIdentitySize, !flipY {
            switch options.premultiplyAlpha {
            case .default:
                return source
            case .none
            where source.alphaInfo == .last || source.alphaInfo == .first || source.alphaInfo == .none
                || source.alphaInfo == .noneSkipLast || source.alphaInfo == .noneSkipFirst:
                return source
            case .premultiply
            where source.alphaInfo == .premultipliedLast || source.alphaInfo == .premultipliedFirst:
                return source
            case .none, .premultiply:
                break
            }
        }

        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw JSHostException("InvalidStateError", "Could not allocate sRGB color space")
        }
        var buffer = Data(count: dstW * dstH * 4)
        let rendered = buffer.withUnsafeMutableBytes { raw -> CGImage? in
            guard
                let cg = CGContext(
                    data: raw.baseAddress,
                    width: dstW,
                    height: dstH,
                    bitsPerComponent: 8,
                    bytesPerRow: dstW * 4,
                    space: space,
                    bitmapInfo: premultipliedFormat.rawValue
                )
            else { return nil }
            cg.interpolationQuality = options.resizeQuality.cgQuality
            if flipY {
                cg.translateBy(x: 0, y: CGFloat(dstH))
                cg.scaleBy(x: 1, y: -1)
            }
            let scaleX = Double(dstW) / Double(rect.width)
            let scaleY = Double(dstH) / Double(rect.height)
            let drawRect = CGRect(
                x: -Double(rect.x) * scaleX,
                y: Double(dstH) + Double(rect.y - srcH) * scaleY,
                width: Double(srcW) * scaleX,
                height: Double(srcH) * scaleY
            )
            cg.draw(source, in: drawRect)
            return cg.makeImage()
        }

        guard let rendered else {
            throw JSHostException("InvalidStateError", "Could not render ImageBitmap")
        }
        guard options.premultiplyAlpha == .none else { return rendered }

        buffer.withUnsafeMutableBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for offset in stride(from: 0, to: bytes.count, by: 4) {
                let alpha = Int(bytes[offset + 3])
                if alpha == 0 || alpha == 255 { continue }
                for channel in offset..<(offset + 3) {
                    bytes[channel] = UInt8(clamping: (Int(bytes[channel]) * 255 + alpha / 2) / alpha)
                }
            }
        }
        guard let provider = CGDataProvider(data: buffer as CFData),
            let unpremultiplied = CGImage(
                width: dstW,
                height: dstH,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: dstW * 4,
                space: space,
                bitmapInfo: straightFormat,
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        else {
            throw JSHostException("InvalidStateError", "Could not build unpremultiplied ImageBitmap")
        }
        return unpremultiplied
    }
}
