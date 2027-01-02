import CoreGraphics
import DOM
import Foundation
import Graphics
import JavaScript
import Synchronization

/// A canvas without an element. It works in documents and workers, and can supply
/// the pixels of a placeholder `<canvas>` in another realm.
final class OffscreenCanvas: ScriptEventTarget, JSHostTransferable {
    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    private weak var object: JSObject?
    private weak var realm: CanvasRealm?
    private(set) var dimensions: CanvasDimensions
    private var detached = false
    private var context: JSObject?
    private let frames: CanvasFrames?
    private var inheritedDirection: String?

    private var backing: (any CanvasBackingContext)? {
        context?.hostState as? any CanvasBackingContext
    }

    /// The size of the pixels, which a transferred bitmap can determine.
    var bitmapDimensions: CanvasDimensions { backing?.bitmapSize ?? dimensions }

    private init(
        dimensions: CanvasDimensions,
        textDirection: String? = nil,
        frames: CanvasFrames? = nil,
        in realm: CanvasRealm
    ) {
        self.dimensions = dimensions
        self.realm = realm
        self.frames = frames
        inheritedDirection = textDirection
        listeners = realm.events.listeners.forSingleTarget()
    }

    static func make(
        dimensions: CanvasDimensions,
        textDirection: String?,
        frames: CanvasFrames?,
        in realm: CanvasRealm
    ) -> JSObject {
        let object = realm.context.makeHostObject(prototype: realm.offscreenPrototype)
        object.hostState = OffscreenCanvas(
            dimensions: dimensions,
            textDirection: textDirection,
            frames: frames,
            in: realm
        )
        return object
    }

    /// Without an element, a document's root element supplies the direction. It is
    /// resolved on first use because most canvases never draw text.
    var textDirection: String {
        if let inheritedDirection { return inheritedDirection }
        let bridge = realm?.context.hostObjectCache as? ScriptBridge
        let direction = bridge?.document.firstElementChild.flatMap { bridge?.textDirection(of: $0) } ?? "ltr"
        inheritedDirection = direction
        return direction
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
        // The canvas owns its context, and the context keeps the canvas for its `canvas` attribute.
        guard let context, let object else { return }
        graph.visitCached(context, alongside: object)
        graph.visitCached(object, alongside: context)
        backing?.visitReferences(contextObject: context, in: &graph)
    }

    // MARK: - Drawing

    func didPaint() {
        if frames != nil { realm?.didPaint(self) }
    }

    func sendFrame() {
        frames?.send(
            .init(
                image: backing?.snapshotImage(),
                size: bitmapDimensions,
                originClean: backing?.originClean ?? true
            )
        )
        backing?.didPresentFrame()
    }

    func snapshot() -> (image: CGImage, originClean: Bool)? {
        canvasSnapshot(backing, size: bitmapDimensions)
    }

    private func resize(to size: CanvasDimensions) {
        guard !detached else { return }
        dimensions = size
        backing?.canvasDidResize()
        didPaint()
    }

    private func requireAttached() throws {
        if detached { throw JSHostException("InvalidStateError", "The OffscreenCanvas is detached") }
    }

    private func getContext(_ type: String, options: JSValue?, on object: JSObject) throws -> JSObject? {
        try requireAttached()
        let result = try realm?.context(type, existing: context, options: options) {
            OffscreenSurface(object, state: self)
        }
        if context == nil {
            context = result
            self.object = object
        }
        return result
    }

    private func transferToImageBitmap() throws -> ImageBitmapState {
        try requireAttached()
        guard let backing else {
            throw JSHostException("InvalidStateError", "The OffscreenCanvas has no context")
        }
        guard let (image, originClean) = snapshot() else {
            throw JSHostException("InvalidStateError", "The OffscreenCanvas has no pixels")
        }
        backing.discardImage()
        didPaint()
        return ImageBitmapState(cgImage: image, originClean: originClean)
    }

    private func encode(_ options: JSValue?, in context: JSContext) throws -> ScriptBlob {
        var type = "image/png"
        var quality: Double?
        if let options {
            switch options {
            case .undefined, .null: break
            case .object:
                let qualityField = try context.property("quality", of: options)
                if case .undefined = qualityField {} else { quality = try context.number(qualityField) }
                let typeField = try context.property("type", of: options)
                if case .undefined = typeField {} else { type = try context.string(typeField) }
            default: throw JSError.type("Expected an ImageEncodeOptions dictionary")
            }
        }
        try requireAttached()
        guard backing?.originClean ?? true else {
            throw JSHostException("SecurityError", "Canvas bitmap is not origin-clean")
        }
        guard !bitmapDimensions.isEmpty else {
            throw JSHostException("IndexSizeError", "The OffscreenCanvas has no pixels")
        }
        guard let image = snapshot()?.image,
            let encoded = CanvasBitmap.encode(
                image,
                mimeType: type,
                quality: quality.flatMap { (0...1).contains($0) ? $0 : nil }
            )
        else { throw JSHostException("EncodingError", "The canvas could not be encoded") }
        return .restored(bytes: encoded.data, type: encoded.mimeType, name: nil, lastModified: nil)
    }

    // MARK: - Transfer

    /// What crosses realms. The receiver creates its own canvas and bitmap.
    final class Transfer: Sendable {
        let dimensions: CanvasDimensions
        let textDirection: String
        let frames: CanvasFrames?

        fileprivate init(dimensions: CanvasDimensions, textDirection: String, frames: CanvasFrames?) {
            self.dimensions = dimensions
            self.textDirection = textDirection
            self.frames = frames
        }
    }

    func prepareTransfer() throws -> JSHostTransfer {
        guard !detached else { throw JSStructuredCloneError.unsupportedValue }
        guard context == nil else {
            throw JSHostException(
                "InvalidStateError",
                "An OffscreenCanvas with a context cannot be transferred"
            )
        }
        return JSHostTransfer(
            Transfer(dimensions: dimensions, textDirection: textDirection, frames: frames)
        )
    }

    func commitTransfer() {
        detached = true
        dimensions = CanvasDimensions(width: 0, height: 0)
    }

    // MARK: - Interface

    static func require(_ value: JSValue) throws -> OffscreenCanvas {
        guard case .object(let object) = value, let canvas = object.hostState as? OffscreenCanvas else {
            throw JSError.type("Expected an OffscreenCanvas")
        }
        return canvas
    }

    /// Web IDL's [EnforceRange] unsigned long long.
    private static func dimension(_ value: JSValue, in context: JSContext) throws -> Int {
        let number = try context.number(value).rounded(.towardZero)
        guard number >= 0, number < 0x1p53 else { throw JSError.type("Invalid OffscreenCanvas dimension") }
        return Int(number)
    }

    static func install(in realm: CanvasRealm) -> JSObject {
        let context = realm.context
        let api = context.installHostInterface(
            "OffscreenCanvas",
            length: 2,
            inheriting: realm.events.targetPrototype
        ) { [weak realm] object, arguments in
            guard let realm else { throw JSError.host("Context closed") }
            guard arguments.count >= 2 else {
                throw JSError.type("OffscreenCanvas requires a width and height")
            }
            object.hostState = OffscreenCanvas(
                dimensions: CanvasDimensions(
                    width: try dimension(arguments[0], in: realm.context),
                    height: try dimension(arguments[1], in: realm.context)
                ),
                in: realm
            )
        }
        api.accessor(
            "width",
            get: { .number(Double(try require($0).dimensions.width)) },
            set: { [weak context] receiver, value in
                guard let context else { return }
                let canvas = try require(receiver)
                let width = try dimension(value, in: context)
                canvas.resize(to: CanvasDimensions(width: width, height: canvas.dimensions.height))
            }
        )
        api.accessor(
            "height",
            get: { .number(Double(try require($0).dimensions.height)) },
            set: { [weak context] receiver, value in
                guard let context else { return }
                let canvas = try require(receiver)
                let height = try dimension(value, in: context)
                canvas.resize(to: CanvasDimensions(width: canvas.dimensions.width, height: height))
            }
        )
        api.method("getContext", length: 1) { [weak context] receiver, arguments in
            let canvas = try require(receiver)
            guard let context, case .object(let object) = receiver else { return .null }
            guard let first = arguments.first else { throw JSError.type("Missing context type") }
            let type = try context.string(first)
            guard ["2d", "bitmaprenderer", "webgl", "webgl2", "webgpu"].contains(type) else {
                throw JSError.type("Invalid OffscreenRenderingContextId: \(type)")
            }
            let result = try canvas.getContext(type, options: arguments.dropFirst().first, on: object)
            return result.map(JSValue.object) ?? .null
        }
        api.method("transferToImageBitmap", length: 0) { [weak context] receiver, _ in
            let canvas = try require(receiver)
            guard let context else { return .undefined }
            return .object(try ImageBitmap.make(canvas.transferToImageBitmap(), in: context))
        }
        api.method("convertToBlob", length: 0) { [weak realm] receiver, arguments in
            guard let realm else { return .undefined }
            let promise = try realm.context.makePromise()
            do {
                let blob = try require(receiver).encode(arguments.first, in: realm.context)
                let object = realm.context.makeHostObject(prototype: realm.blobPrototype)
                object.hostState = blob
                try realm.context.resolve(promise, with: .object(object))
            } catch {
                try realm.context.reject(promise, because: error)
            }
            return promise.value
        }
        for type in ["contextlost", "contextrestored"] {
            api.accessor(
                "on" + type,
                get: { receiver in
                    let canvas = try require(receiver)
                    return canvas.listeners.handler(type, on: canvas.target)
                },
                set: { receiver, value in
                    let canvas = try require(receiver)
                    canvas.listeners.setHandler(type, on: canvas.target, to: value)
                }
            )
        }
        return api.prototype
    }
}

extension CanvasRealm {
    func receive(_ transfer: OffscreenCanvas.Transfer) -> JSObject {
        OffscreenCanvas.make(
            dimensions: transfer.dimensions,
            textDirection: transfer.textDirection,
            frames: transfer.frames,
            in: self
        )
    }
}

/// Carries frames from an offscreen canvas to its placeholder element, which can be
/// on another thread. Only the newest frame is kept.
final class CanvasFrames: Sendable {
    struct Frame: @unchecked Sendable {
        let image: CGImage?
        let size: CanvasDimensions
        let originClean: Bool
    }

    private struct State {
        var pending: Frame?
        var wake: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())

    func send(_ frame: Frame) {
        let wake = state.withLock { state in
            state.pending = frame
            return state.wake
        }
        wake?()
    }

    func take() -> Frame? {
        state.withLock { state in
            defer { state.pending = nil }
            return state.pending
        }
    }

    var hasPending: Bool { state.withLock { $0.pending != nil } }

    func observe(_ wake: @escaping @Sendable () -> Void) {
        state.withLock { $0.wake = wake }
    }
}

/// The state of a `<canvas>` whose pixels come from an offscreen canvas.
final class PlaceholderCanvas: CanvasBackingContext {
    let frames: CanvasFrames
    private var frame: CanvasFrames.Frame

    init(size: CanvasDimensions, frames: CanvasFrames) {
        self.frames = frames
        frame = .init(image: nil, size: size, originClean: true)
    }

    var bitmapSize: CanvasDimensions? { frame.size }
    var originClean: Bool { frame.originClean }

    func takeFrame() {
        if let next = frames.take() { frame = next }
    }

    func snapshotImage() -> CGImage? { frame.image }
    func discardImage() {}
    func canvasDidResize() {}
    func didPresentFrame() {}
    func close() {}
    func visitReferences(contextObject: JSObject, in graph: inout JSReferenceGraph) {}
}

/// Draws to an element. Its size attributes resize the bitmap.
final class ElementSurface: CanvasSurface, DOMMutationObserver {
    weak var backing: (any CanvasBackingContext)?
    private weak var node: Node?
    private weak var bridge: ScriptBridge?
    private weak var registration: DOMMutationRegistration?

    init(node: Node, bridge: ScriptBridge) {
        self.node = node
        self.bridge = bridge
        registration =
            node.observeMutations(
                self,
                options: .init(attributes: true, attributeFilter: ["width", "height"])
            ).registration
    }

    var dimensions: CanvasDimensions {
        node.map { CanvasDimensions($0) } ?? CanvasDimensions(width: 0, height: 0)
    }
    var object: JSValue { bridge?.wrap(node) ?? .null }
    var textDirection: String { node.flatMap { bridge?.textDirection(of: $0) } ?? "ltr" }
    var fontStyleSource: CanvasFontStyleSource {
        guard let node, let bridge else { return CanvasFontStyleSource() }
        return CanvasFontStyleSource(node, in: bridge)
    }

    func didPaint(sizeChanged: Bool) {
        guard let bridge else { return }
        // Transferred bitmaps can change the intrinsic size without an
        // attribute write. Ordinary draws must preserve pending style edits.
        if sizeChanged {
            bridge.needsLayout = true
        } else {
            bridge.needsPaint = true
            if bridge.loadedCanvases?.hasCaptures == true {
                bridge.clientGeometry?.needsObserverSample = true
            }
        }
    }

    func enqueueMutation(_ mutation: DOMMutation) { backing?.canvasDidResize() }

    func registerTransientMutationNode(_ node: Node) {}

    func close() {
        if let registration { node?.removeMutationRegistration(registration) }
        registration = nil
    }
}

final class OffscreenSurface: CanvasSurface {
    weak var backing: (any CanvasBackingContext)?
    let canvas: JSObject
    private weak var state: OffscreenCanvas?

    init(_ canvas: JSObject, state: OffscreenCanvas) {
        self.canvas = canvas
        self.state = state
    }

    var dimensions: CanvasDimensions { state?.dimensions ?? CanvasDimensions(width: 0, height: 0) }
    var object: JSValue { .object(canvas) }
    var textDirection: String { state?.textDirection ?? "ltr" }
    var fontStyleSource: CanvasFontStyleSource { CanvasFontStyleSource() }
    func didPaint(sizeChanged: Bool) { state?.didPaint() }
    func close() {}
}

extension ScriptBridge {
    func textDirection(of element: Node) -> String {
        computedStyle(element, nil)["direction"] == "rtl" ? "rtl" : "ltr"
    }
}
