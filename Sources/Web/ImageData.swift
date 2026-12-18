import Graphics
import JavaScript

final class ImageData: JSHostCloneSource {
    private final class Metadata: JSHostCloneMetadata {
        let width: Int
        let height: Int
        var structuredCloneByteCount: Int { 2 * MemoryLayout<UInt32>.size }

        init(_ image: ImageData) {
            width = image.width
            height = image.height
        }

        func restore(references: [JSValue], in context: JSContext) throws -> AnyObject {
            guard references.count == 1, let view = references.first, view.typedArrayKind == .uint8Clamped,
                try context.bufferView(view).byteLength == width * height * 4
            else { throw JSStructuredCloneError.invalidGraph }
            return ImageData(data: view, width: width, height: height)
        }
    }

    var structuredCloneReferences: [JSValue] { [data] }
    var structuredCloneMetadata: any JSHostCloneMetadata { Metadata(self) }

    static func install(in context: JSContext) -> JSObject {
        let image = context.installHostInterface("ImageData", length: 2) {
            [weak context] object, arguments in
            guard let context else { return }
            object.hostState = try ImageData.construct(arguments, in: context)
        }
        image.getter("width") { .number(Double(try ImageData.from($0).width)) }
        image.getter("height") { .number(Double(try ImageData.from($0).height)) }
        image.getter("data") { try ImageData.from($0).data }
        image.getter("colorSpace") {
            _ = try ImageData.from($0)
            return .string("srgb")
        }
        image.getter("pixelFormat") {
            _ = try ImageData.from($0)
            return .string("rgba-unorm8")
        }
        let prototype = image.prototype
        context.registerClonePrototype(for: Metadata.self) { _ in prototype }
        return prototype
    }

    let width: Int
    let height: Int
    let data: JSValue

    init(width: Int, height: Int, context: JSContext, bitmap: CanvasBitmap? = nil, x: Int = 0, y: Int = 0)
        throws
    {
        guard width != 0, height != 0 else {
            throw JSHostException("IndexSizeError", "ImageData dimensions must be nonzero")
        }
        guard width <= context.maximumBufferSourceByteLength / 4 / height else {
            throw JSError.range("ImageData exceeds the supported buffer limit")
        }
        // The backing surface and its pixel coordinates use signed long dimensions.
        guard width <= Int32.max, height <= Int32.max else {
            throw JSHostException("IndexSizeError", "ImageData dimension cannot be represented")
        }
        self.width = width
        self.height = height
        var bytes = try context.allocateBufferBytes(width * height * 4)
        bitmap?.read(x: x, y: y, width: width, height: height, into: &bytes)
        data = try context.makeUint8ClampedArray(copying: bytes)
    }

    private init(data: JSValue, width: Int, height: Int) {
        self.width = width
        self.height = height
        self.data = data
    }

    static func construct(_ arguments: [JSValue], in context: JSContext) throws -> ImageData {
        guard arguments.count >= 2 else { throw JSError.type("Missing ImageData arguments") }
        func dimension(_ value: JSValue) throws -> Int {
            Int(UInt32(bitPattern: try context.int32(value)))
        }
        let first = arguments[0]
        if let kind = first.typedArrayKind, kind == .uint8Clamped || kind == .float16 {
            let width = try dimension(arguments[1])
            let height: Int?
            switch arguments.dropFirst(2).first {
            case nil, .undefined: height = nil
            case .some(let value): height = try dimension(value)
            }
            try validateSettings(arguments.dropFirst(3).first, in: context)
            // Numeric and dictionary conversions may transfer the supplied buffer.
            guard kind == .uint8Clamped, let view = try? context.bufferView(first) else {
                throw JSHostException("InvalidStateError", "Detached or incompatible ImageData buffer")
            }
            guard view.byteLength > 0, view.byteLength.isMultiple(of: 4) else {
                throw JSHostException("InvalidStateError", "Expected complete RGBA pixels")
            }
            let count = view.byteLength / 4
            guard width > 0, count.isMultiple(of: width), height == nil || height == count / width else {
                throw JSHostException("IndexSizeError", "ImageData dimensions do not match the array")
            }
            return ImageData(data: first, width: width, height: count / width)
        }
        let width = try dimension(first)
        let height = try dimension(arguments[1])
        try validateSettings(arguments.dropFirst(2).first, in: context)
        return try ImageData(width: width, height: height, context: context)
    }

    static func validateSettings(_ settings: JSValue?, in context: JSContext) throws {
        guard let settings else { return }
        switch settings {
        case .undefined, .null: return
        case .object: break
        default: throw JSError.type("Expected ImageDataSettings")
        }
        for (name, supported, other) in [
            ("colorSpace", "srgb", "display-p3"), ("pixelFormat", "rgba-unorm8", "rgba-float16"),
        ] {
            let field = try context.property(name, of: settings)
            if case .undefined = field { continue }
            let value = try context.string(field)
            if value == other { throw JSHostException("NotSupportedError", "Unsupported ImageData format") }
            guard value == supported else { throw JSError.type("Invalid ImageData setting") }
        }
    }

    static func from(_ receiver: JSValue) throws -> ImageData {
        guard case .object(let object) = receiver, let state = object.hostState as? ImageData else {
            throw JSError.type("Expected an ImageData")
        }
        return state
    }
}
