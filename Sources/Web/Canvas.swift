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
    private weak var registration: DOMMutationRegistration?
    var bitmap: CanvasBitmap?
    var originClean = true

    init(node: Node) {
        self.node = node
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
        bitmap = nil
        originClean = true
    }

    func registerTransientMutationNode(_ node: Node) {}

    static func from(_ receiver: JSValue) throws -> CanvasContext {
        guard case .object(let object) = receiver, let state = object.hostState as? CanvasContext else {
            throw JSError.type("Expected a CanvasRenderingContext2D")
        }
        return state
    }
}

final class CanvasBindings {
    private unowned let bridge: ScriptBridge
    private let contextPrototype: JSObject
    private let imagePrototype: JSObject
    private var contexts: [ObjectIdentifier: JSObject] = [:]

    init(_ bridge: ScriptBridge) {
        self.bridge = bridge
        imagePrototype = ImageData.install(in: bridge.context)
        contextPrototype = bridge.context.installHostInterface("CanvasRenderingContext2D") { context in
            context.getter("canvas") { [weak bridge] receiver in
                try bridge?.wrap(CanvasContext.from(receiver).node) ?? .null
            }
            context.method("createImageData", length: 1) { [weak bridge] receiver, arguments in
                _ = try CanvasContext.from(receiver)
                return try bridge?.canvases.createImageData(arguments) ?? .undefined
            }
            context.method("drawImage", length: 3) { [weak bridge] receiver, arguments in
                let target = try CanvasContext.from(receiver)
                try bridge?.canvases.drawImage(arguments, into: target)
                return .undefined
            }
            context.method("getImageData", length: 4) { [weak bridge] receiver, arguments in
                let target = try CanvasContext.from(receiver)
                return try bridge?.canvases.getImageData(arguments, from: target) ?? .undefined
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
                object.hostState = CanvasContext(node: node)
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

    func visitCachedContext(for node: Node, alongside owner: JSObject, in graph: inout JSReferenceGraph) {
        if let context = contexts[ObjectIdentifier(node)] { graph.visitCached(context, alongside: owner) }
    }

    func forget(_ node: Node) {
        (contexts.removeValue(forKey: ObjectIdentifier(node))?.hostState as? CanvasContext)?.close()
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
            try ImageData.validateSettings(arguments.dropFirst(2).first, in: context)
        }
        let object = context.makeHostObject(prototype: imagePrototype)
        object.hostState = try ImageData(width: width, height: height, context: context)
        return .object(object)
    }

    private func getImageData(_ arguments: [JSValue], from target: CanvasContext) throws -> JSValue {
        guard arguments.count >= 4 else { throw JSError.type("Missing source rectangle") }
        let x = try coordinate(arguments[0])
        let y = try coordinate(arguments[1])
        let width = try coordinate(arguments[2])
        let height = try coordinate(arguments[3])
        let context = bridge.context
        try ImageData.validateSettings(arguments.dropFirst(4).first, in: context)
        guard width != 0, height != 0 else {
            throw JSHostException("IndexSizeError", "ImageData dimensions must be nonzero")
        }
        guard target.originClean else {
            throw JSHostException("SecurityError", "Canvas bitmap is not origin-clean")
        }
        let object = context.makeHostObject(prototype: imagePrototype)
        object.hostState = try ImageData(
            width: abs(width),
            height: abs(height),
            context: context,
            bitmap: target.bitmap,
            x: x + min(0, width),
            y: y + min(0, height)
        )
        return .object(object)
    }

    private func drawImage(_ arguments: [JSValue], into target: CanvasContext) throws {
        guard arguments.count == 3 || arguments.count == 5 || arguments.count >= 9 else {
            throw JSError.type("Expected an image and destination, optionally a source rectangle")
        }
        let node = try bridge.wrappedElement(from: arguments[0])
        guard node.namespace == .html, node.tag == "img" || node.tag == "canvas" else {
            throw JSError.type("Expected an image or canvas")
        }
        let values = try arguments.dropFirst().prefix(8).map { try bridge.context.number($0) }
        guard values.allSatisfy(\.isFinite), let canvas = target.node else { return }

        let image: CGImage?
        let natural: CGSize
        let clean: Bool
        if node.tag == "canvas" {
            natural = CanvasDimensions(node).size
            guard natural.width > 0, natural.height > 0 else {
                throw JSHostException("InvalidStateError", "Empty source canvas")
            }
            guard let source = contexts[ObjectIdentifier(node)]?.hostState as? CanvasContext else { return }
            clean = source.originClean
            image = source.bitmap?.image
        } else {
            guard let selection = bridge.imageRequests.selection(for: node) else { return }
            if selection.state == .broken {
                throw JSHostException("InvalidStateError", "Broken source image")
            }
            guard selection.state == .available, let source = selection.image else { return }
            image = source.bitmap
            natural = source.naturalSize
            clean = source.originClean
        }

        let source =
            values.count == 8
            ? CGRect(x: values[0], y: values[1], width: values[2], height: values[3]).standardized
            : CGRect(origin: .zero, size: natural)
        let i = values.count == 8 ? 4 : 0
        let destination = CGRect(
            x: values[i],
            y: values[i + 1],
            width: values.count == 2 ? natural.width : values[i + 2],
            height: values.count == 2 ? natural.height : values[i + 3]
        ).standardized
        guard !source.isEmpty, !destination.isEmpty else { return }
        let scaleX = destination.width / source.width
        let scaleY = destination.height / source.height
        let full = CGRect(
            x: destination.minX - source.minX * scaleX,
            y: destination.minY - source.minY * scaleY,
            width: natural.width * scaleX,
            height: natural.height * scaleY
        )
        guard full.minX.isFinite, full.minY.isFinite, full.maxX.isFinite, full.maxY.isFinite,
            full.intersects(destination)
        else { return }
        if !clean { target.originClean = false }
        guard let image else { return }
        let size = CanvasDimensions(canvas)
        guard let bitmap = target.bitmap ?? CanvasBitmap(width: size.width, height: size.height),
            bitmap.draw(image, in: full, clippedTo: destination)
        else { return }
        target.bitmap = bitmap
        bridge.needsLayout = true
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
            let bitmap = target.bitmap ?? CanvasBitmap(width: size.width, height: size.height),
            bitmap.replace(bytes, width: source.width, height: source.height, at: origin, dirty: dirty)
        else { return }
        target.bitmap = bitmap
        bridge.needsLayout = true
    }
}
