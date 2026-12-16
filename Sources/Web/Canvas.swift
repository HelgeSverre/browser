import CoreGraphics
import DOM
import Foundation
import Graphics
import JavaScript

/// The bitmap's natural dimensions are independent of CSS sizing. HTML's
/// non-negative integer parser accepts a leading plus and ignores trailing text.
struct CanvasDimensions {
    let width: Int
    let height: Int
    var size: CGSize { CGSize(width: width, height: height) }

    init(_ node: Node) {
        width = Self.dimension(node["width"]) ?? 300
        height = Self.dimension(node["height"]) ?? 150
    }

    private static func dimension(_ value: String?) -> Int? {
        guard let value else { return nil }
        var bytes = value.utf8.drop { [9, 10, 12, 13, 32].contains($0) }
        if bytes.first == 43 { bytes = bytes.dropFirst() }
        let digits = bytes.prefix { (48...57).contains($0) }
        guard let result = Int32(String(decoding: digits, as: UTF8.self)) else { return nil }
        return Int(result)
    }
}

/// A dimension assignment resets the backing store synchronously, including
/// assignments of the current value and changes made with setAttribute.
private final class CanvasContext: DOMMutationObserver {
    weak var node: Node?
    weak var owner: CanvasBindings?
    private weak var registration: DOMMutationRegistration?
    var bitmap: CanvasBitmap?

    init(node: Node, owner: CanvasBindings) {
        self.node = node
        self.owner = owner
        registration =
            node.observeMutations(
                self,
                options: .init(attributes: true, attributeFilter: ["width", "height"])
            ).registration
    }

    func close() {
        if let registration { node?.removeMutationRegistration(registration) }
    }

    func enqueueMutation(_ mutation: DOMMutation) {
        owner?.availableBytes += bitmap?.byteCount ?? 0
        bitmap = nil
    }

    func registerTransientMutationNode(_ node: Node) {}

    static func from(_ receiver: JSValue) throws -> CanvasContext {
        guard case .object(let object) = receiver, let state = object.hostState as? CanvasContext else {
            throw JSError.type("Expected a CanvasRenderingContext2D")
        }
        return state
    }
}

private final class ImageData {
    let width: Int
    let height: Int
    let data: JSValue

    init(width: Int, height: Int, context: JSContext) throws {
        guard width != 0, height != 0 else {
            throw JSHostException("IndexSizeError", "ImageData dimensions must be nonzero")
        }
        guard width <= context.maximumBufferSourceByteLength / 4 / height else {
            throw JSError.range("ImageData exceeds the supported buffer limit")
        }
        self.width = width
        self.height = height
        data = try context.makeUint8ClampedArray(copying: [UInt8](repeating: 0, count: width * height * 4))
    }

    static func from(_ receiver: JSValue) throws -> ImageData {
        guard case .object(let object) = receiver, let state = object.hostState as? ImageData else {
            throw JSError.type("Expected an ImageData")
        }
        return state
    }
}

final class CanvasBindings {
    private unowned let bridge: ScriptBridge
    private let contextPrototype: JSObject
    private let imagePrototype: JSObject
    private var contexts: [ObjectIdentifier: JSObject] = [:]
    // All canvases in the document share one native bitmap budget.
    fileprivate var availableBytes: Int

    init(_ bridge: ScriptBridge) {
        self.bridge = bridge
        availableBytes = bridge.context.maximumBufferSourceByteLength
        imagePrototype = bridge.context.installHostInterface("ImageData") { image in
            image.getter("width") { .number(Double(try ImageData.from($0).width)) }
            image.getter("height") { .number(Double(try ImageData.from($0).height)) }
            image.getter("data") { try ImageData.from($0).data }
        }
        contextPrototype = bridge.context.installHostInterface("CanvasRenderingContext2D") { context in
            context.getter("canvas") { [weak bridge] receiver in
                try bridge?.wrap(CanvasContext.from(receiver).node) ?? .null
            }
            context.method("createImageData", length: 1) { [weak bridge] receiver, arguments in
                _ = try CanvasContext.from(receiver)
                return try bridge?.canvases.createImageData(arguments) ?? .undefined
            }
            context.method("putImageData", length: 3) { [weak bridge] receiver, arguments in
                let target = try CanvasContext.from(receiver)
                try bridge?.canvases.putImageData(arguments, into: target)
                return .undefined
            }
        }
    }

    func installElement(inheriting html: JSObject) -> JSObject {
        bridge.context.installHostInterface("HTMLCanvasElement", inheriting: html) { element in
            for attribute in ["width", "height"] {
                element.accessor(
                    attribute,
                    get: { [weak self] receiver in
                        guard let self else { return .undefined }
                        let dimensions = CanvasDimensions(try canvas(receiver))
                        return .number(Double(attribute == "width" ? dimensions.width : dimensions.height))
                    },
                    set: { [weak self] receiver, value in
                        guard let self else { return }
                        let node = try canvas(receiver)
                        let size = try bridge.context.int32(value)
                        node.setAttribute(attribute, value: String(UInt32(bitPattern: size)))
                        bridge.needsLayout = true
                    }
                )
            }
            element.method("getContext", length: 1) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let node = try canvas(receiver)
                guard let type = arguments.first else { throw JSError.type("Missing context type") }
                guard try bridge.context.string(type) == "2d" else { return .null }
                let id = ObjectIdentifier(node)
                if let existing = contexts[id] { return .object(existing) }
                let object = bridge.context.makeHostObject(prototype: contextPrototype)
                object.hostState = CanvasContext(node: node, owner: self)
                contexts[id] = object
                return .object(object)
            }
        }
    }

    private func canvas(_ receiver: JSValue) throws -> Node {
        let node = try bridge.wrappedElement(from: receiver)
        guard node.namespace == .html, node.tag == "canvas" else {
            throw JSError.type("Expected an HTMLCanvasElement")
        }
        return node
    }

    func image(for node: Node) -> CGImage? {
        (contexts[ObjectIdentifier(node)]?.hostState as? CanvasContext)?.bitmap?.image
    }

    func close() {
        for context in contexts.values { (context.hostState as? CanvasContext)?.close() }
        contexts.removeAll()
    }

    /// Canvas pixel operations use Web IDL [EnforceRange] long, so out-of-range
    /// values must be rejected before computing rectangle bounds.
    private func coordinate(_ value: JSValue) throws -> Int {
        let number = try bridge.context.number(value).rounded(.towardZero)
        guard let result = Int32(exactly: number) else { throw JSError.type("Invalid pixel coordinate") }
        return Int(result)
    }

    private func createImageData(_ arguments: [JSValue]) throws -> JSValue {
        let context = bridge.context
        let width: Int
        let height: Int
        if arguments.count == 1 {
            let source = try ImageData.from(arguments[0])
            width = source.width
            height = source.height
        } else {
            guard arguments.count >= 2 else { throw JSError.type("Missing ImageData dimensions") }
            width = abs(try coordinate(arguments[0]))
            height = abs(try coordinate(arguments[1]))
        }
        let object = context.makeHostObject(prototype: imagePrototype)
        object.hostState = try ImageData(width: width, height: height, context: context)
        return .object(object)
    }

    private func putImageData(_ arguments: [JSValue], into target: CanvasContext) throws {
        guard arguments.count == 3 || arguments.count >= 7 else {
            throw JSError.type("Expected an image, destination and optional dirty rectangle")
        }
        let source = try ImageData.from(arguments[0])
        let origin = try CGPoint(x: coordinate(arguments[1]), y: coordinate(arguments[2]))
        let dirty =
            arguments.count == 3
            ? CGRect(x: 0, y: 0, width: source.width, height: source.height)
            : try CGRect(
                x: coordinate(arguments[3]),
                y: coordinate(arguments[4]),
                width: coordinate(arguments[5]),
                height: coordinate(arguments[6])
            )
        let bytes: [UInt8]
        do {
            bytes = try bridge.context.uint8ClampedArrayBytes(source.data, operation: "putImageData")
        } catch JSError.type {
            throw JSHostException("InvalidStateError", "The ImageData buffer is detached")
        }
        guard let node = target.node else { return }
        let size = CanvasDimensions(node)
        guard
            let bitmap = target.bitmap
                ?? CanvasBitmap(
                    width: size.width,
                    height: size.height,
                    availableBytes: availableBytes
                ), bitmap.replace(bytes, width: source.width, height: source.height, at: origin, dirty: dirty)
        else { return }
        if target.bitmap == nil {
            target.bitmap = bitmap
            availableBytes -= bitmap.byteCount
        }
        bridge.needsLayout = true
    }
}
