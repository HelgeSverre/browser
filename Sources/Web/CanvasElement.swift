import CoreGraphics
import DOM
import Foundation
import Graphics
import JavaScript

/// `<canvas>` elements of one document: their contexts, placeholders and capture streams.
final class CanvasBindings {
    private static let placeholderError = JSHostException(
        "InvalidStateError",
        "An offscreen canvas controls this element"
    )

    private unowned let bridge: ScriptBridge
    let realm: CanvasRealm
    private var captureTrackPrototype: JSObject?
    /// The context of each canvas, or the state of one that an offscreen canvas controls.
    private var contexts: [ObjectIdentifier: JSObject] = [:]
    private var captures: [UUID: CanvasCaptureSource] = [:]
    var hasCaptures: Bool { !captures.isEmpty }

    init(_ bridge: ScriptBridge) {
        self.bridge = bridge
        realm = CanvasRealm(
            in: bridge.context,
            events: bridge.events,
            matrixPrototype: { [weak bridge] in
                guard let bridge else { preconditionFailure("Bridge closed during DOMMatrix access") }
                return bridge.matrixPrototype
            },
            blobPrototype: bridge.fetches.bodyPrototypes!.blob,
            isWindow: true
        )
    }

    /// Installs the Web IDL subtype eagerly, so feature detection is stable
    /// before a page creates its first canvas capture stream.
    @discardableResult
    func installCaptureTrack(inheriting trackPrototype: JSObject) -> JSObject {
        if let captureTrackPrototype { return captureTrackPrototype }
        let prototype = bridge.context.installHostInterface(
            "CanvasCaptureMediaStreamTrack",
            inheriting: trackPrototype
        ) { interface in
            interface.getter("canvas") { receiver in
                let (object, track) = try ScriptMediaTrack.require(receiver)
                guard track.kind == .video,
                    let canvas = ScriptMedia.canvasCaptureElementSlot[object]
                else {
                    throw JSError.type("Expected a CanvasCaptureMediaStreamTrack receiver")
                }
                return canvas
            }
            interface.method("requestFrame", length: 0) { receiver, _ in
                let (_, track) = try ScriptMediaTrack.require(receiver)
                guard let source = track.captureSource as? CanvasCaptureSource else {
                    throw JSHostException("InvalidStateError", "The canvas capture track has ended")
                }
                try source.requestFrame()
                return .undefined
            }
        }
        captureTrackPrototype = prototype
        return prototype
    }

    func installElement(inheriting html: JSObject, staged: Bool = false) -> JSObject {
        let configure: (JSHostInterface) -> Void = { element in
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
                        if contexts[ObjectIdentifier(node)]?.hostState is PlaceholderCanvas {
                            throw Self.placeholderError
                        }
                        node.setAttribute(
                            attribute,
                            value: String(size < 0 ? (attribute == "width" ? 300 : 150) : size)
                        )
                        bridge.needsLayout = true
                    }
                )
            }
            element.method("getContext", length: 1) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let node = try canvas(receiver)
                guard let typeArg = arguments.first else { throw JSError.type("Missing context type") }
                let type = try bridge.context.string(typeArg)
                let id = ObjectIdentifier(node)
                let existing = contexts[id]
                if existing?.hostState is PlaceholderCanvas { throw Self.placeholderError }
                guard
                    let object = try realm.context(
                        type,
                        existing: existing,
                        options: arguments.dropFirst().first,
                        surface: { ElementSurface(node: node, bridge: self.bridge) }
                    )
                else { return .null }
                contexts[id] = object
                return .object(object)
            }
            element.method("transferControlToOffscreen", length: 0) { [weak self] receiver, _ in
                guard let self else { return .undefined }
                let node = try canvas(receiver)
                let id = ObjectIdentifier(node)
                guard contexts[id] == nil else {
                    throw JSHostException("InvalidStateError", "The canvas already has a context")
                }
                let size = CanvasDimensions(node)
                let frames = CanvasFrames()
                let placeholder = try bridge.context.makeObject()
                placeholder.hostState = PlaceholderCanvas(size: size, frames: frames)
                contexts[id] = placeholder
                return .object(
                    OffscreenCanvas.make(
                        dimensions: size,
                        textDirection: bridge.textDirection(of: node),
                        frames: frames,
                        in: realm
                    )
                )
            }
            element.method("captureStream", length: 0) { [weak self] receiver, arguments in
                guard let self else { throw JSError.host("Document closed") }
                let node = try self.canvas(receiver)
                let frameRequestRate: Double?
                if let argument = arguments.first, case .undefined = argument {
                    frameRequestRate = nil
                } else if let argument = arguments.first {
                    let rate = try bridge.context.number(argument)
                    guard rate.isFinite, rate >= 0 else {
                        throw JSHostException(
                            "NotSupportedError",
                            "Canvas capture frame rate must be non-negative"
                        )
                    }
                    frameRequestRate = rate
                } else {
                    frameRequestRate = nil
                }
                let backing = backing(of: node)
                if backing?.originClean == false {
                    throw JSHostException("SecurityError", "Canvas bitmap is not origin-clean")
                }
                guard let trackPrototype = self.bridge.ensureCanvasCaptureTrack() else {
                    throw JSError.host("CanvasCaptureMediaStreamTrack is unavailable")
                }
                let captureID = UUID()
                let source = CanvasCaptureSource(
                    identifier: captureID,
                    canvas: node,
                    frameRequestRate: frameRequestRate,
                    onStop: { [weak self] identifier in self?.captures.removeValue(forKey: identifier) }
                )
                self.captures[captureID] = source
                let stream = try ScriptMedia.makeLocalStream(
                    kind: .video,
                    source: source,
                    in: bridge,
                    trackPrototype: trackPrototype
                )
                guard let streamState = stream.hostState as? ScriptMediaStream,
                    let track = streamState.tracks.first
                else { throw JSError.host("Canvas capture stream initialization failed") }
                ScriptMedia.canvasCaptureElementSlot[track] = receiver
                return .object(stream)
            }
            element.method("toBlob", length: 1) { [weak self] receiver, arguments in
                try self?.toBlob(receiver, arguments)
                return .undefined
            }
            element.method("toDataURL", length: 0) { [weak self] receiver, arguments in
                guard let self else { return .string("data:,") }
                let node = try canvas(receiver)
                try requireOriginClean(node)
                guard !dimensions(of: node).isEmpty else { return .string("data:,") }
                let format = try EncodingFormat(arguments[...], in: bridge.context)
                let encoded = encodableImage(of: node).flatMap(format.encode)
                guard let encoded else { return .string("data:,") }
                return .string("data:\(encoded.mimeType);base64,\(encoded.data.base64EncodedString())")
            }
        }
        if staged {
            return bridge.context.makeLazyHostInterface(
                "HTMLCanvasElement",
                inheriting: html,
                configure: configure
            )
        }
        return bridge.context.installHostInterface(
            "HTMLCanvasElement",
            inheriting: html,
            configure: configure
        )
    }

    /// The type and quality arguments of the two encoding methods.
    private struct EncodingFormat {
        private var type = "image/png"
        private var quality: Double?

        init(_ arguments: ArraySlice<JSValue>, in context: JSContext) throws {
            switch arguments.first {
            case nil, .undefined: break
            case .some(let value): type = try context.string(value)
            }
            if case .number(let value)? = arguments.dropFirst().first, (0...1).contains(value) {
                quality = value
            }
        }

        func encode(_ image: CGImage) -> (mimeType: String, data: Data)? {
            CanvasBitmap.encode(image, mimeType: type, quality: quality)
        }
    }

    private func requireOriginClean(_ node: Node) throws {
        guard backing(of: node)?.originClean ?? true else {
            throw JSHostException("SecurityError", "Canvas bitmap is not origin-clean")
        }
    }

    /// Nil for a canvas without pixels, or one larger than any context can draw.
    private func encodableImage(of node: Node) -> CGImage? {
        let size = dimensions(of: node)
        guard max(size.width, size.height) <= DecodedImage.maximumTextureDimension else { return nil }
        return snapshot(for: node)?.image
    }

    private func toBlob(_ receiver: JSValue, _ arguments: [JSValue]) throws {
        let node = try canvas(receiver)
        guard let first = arguments.first else { throw JSError.type("toBlob requires a callback") }
        let callback = try bridge.context.callback(from: first)
        let format = try EncodingFormat(arguments.dropFirst(), in: bridge.context)
        try requireOriginClean(node)
        // Later drawing does not change the blob.
        let image = encodableImage(of: node)
        guard case .object(let canvas) = receiver else { return }
        // The queue holds its owner weakly, so the task keeps the canvas until it runs.
        bridge.timers.queueTask(for: canvas) { [canvas, prototype = realm.blobPrototype] context in
            let blob = image.flatMap(format.encode).map {
                ScriptBlob.value(bytes: $0.data, type: $0.mimeType, prototype: prototype, in: context)
            }
            try withExtendedLifetime(canvas) {
                _ = try context.invoke(callback, arguments: [blob ?? .null])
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
        if let context = contexts[ObjectIdentifier(node)] {
            graph.visitCached(context, alongside: owner)
            if let state = context.hostState as? any CanvasBackingContext {
                state.visitReferences(contextObject: context, in: &graph)
            }
        }
    }

    func forget(_ node: Node) {
        (contexts.removeValue(forKey: ObjectIdentifier(node))?.hostState as? any CanvasBackingContext)?
            .close()
    }

    func image(for node: Node) -> CGImage? {
        let context = backing(of: node)
        if let webGL = context as? WebGLContext { return webGL.imageForDisplay() }
        return context?.snapshotImage()
    }

    func didPresentFrame() {
        // Read WebGL buffers before presentation schedules their implicit clear.
        for source in captures.values {
            guard let node = source.canvas else { continue }
            let backing = backing(of: node)
            source.canvasDidPaint(node, originClean: backing?.originClean ?? true, in: bridge)
        }
        for context in contexts.values {
            (context.hostState as? any CanvasBackingContext)?.didPresentFrame()
        }
    }

    func snapshot(for node: Node) -> (image: CGImage, originClean: Bool)? {
        canvasSnapshot(backing(of: node), size: dimensions(of: node))
    }

    func backing(of node: Node) -> (any CanvasBackingContext)? {
        contexts[ObjectIdentifier(node)]?.hostState as? any CanvasBackingContext
    }

    /// A placeholder has the size of the last frame it received, and a bitmap renderer that
    /// of its bitmap, whatever the attributes say.
    func dimensions(of node: Node) -> CanvasDimensions {
        backing(of: node)?.bitmapSize ?? CanvasDimensions(node)
    }

    private var placeholders: some Sequence<PlaceholderCanvas> {
        contexts.values.lazy.compactMap { $0.hostState as? PlaceholderCanvas }
    }

    var hasFrames: Bool { placeholders.contains { $0.frames.hasPending } }

    /// Shows the newest frames that offscreen canvases have sent.
    func takeFrames() {
        for placeholder in placeholders { placeholder.takeFrame() }
        bridge.needsLayout = true
    }

    func observe(_ wake: @escaping @Sendable () -> Void) {
        for placeholder in placeholders { placeholder.frames.observe(wake) }
    }

    func close() {
        for context in contexts.values {
            (context.hostState as? any CanvasBackingContext)?.close()
        }
        contexts.removeAll()
        let activeCaptures = captures.values
        captures.removeAll()
        for source in activeCaptures { source.stop() }
    }
}
