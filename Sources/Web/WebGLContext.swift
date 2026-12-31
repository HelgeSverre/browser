import CoreGraphics
import Graphics
import JavaScript

/// Backing state for a WebGL 1.0 or WebGL 2.0 `<canvas>` rendering context.
final class WebGLContext: CanvasBackingContext {
    let surface: any CanvasSurface
    private weak var realm: CanvasRealm?

    private(set) var backend: WebGLBackend
    let isWebGL2: Bool
    let attributes: WebGLAttributes
    var originClean = true

    // Context loss state
    private(set) var isContextLost = false
    private var contextLostErrorPending = false
    private var canRestoreContext = false

    // Synthetic WebGL error queue (drained before underlying GL errors)
    private var errorQueue: [UInt32] = []

    // Pixel store & extensions
    var pixelStore = WebGLPixelStore()
    let extensions = WebGLExtensionRegistry()

    // Active JS bindings tracked so `getParameter`, `getVertexAttrib`, and
    // `getFramebufferAttachmentParameter` return exact JS wrapper identity.
    var activeTextureUnit: UInt32 = 0
    var currentProgram: JSObject? {
        didSet {
            currentProgramState = currentProgram?.hostState as? WebGLProgramState
        }
    }
    private(set) var currentProgramState: WebGLProgramState?
    var boundDrawFramebuffer: JSObject?
    var boundReadFramebuffer: JSObject?
    var boundRenderbuffer: JSObject?
    var boundVertexArray: JSObject?
    var boundTransformFeedback: JSObject?
    var boundBuffers: [UInt32: JSObject] = [:]
    var vaoElementArrayBuffers: [UInt32: JSObject] = [:]
    var vaoAttribBuffers: [UInt32: [UInt32: JSObject]] = [:]
    var boundTextures: [UInt32: [UInt32: JSObject]] = [:]
    var boundSamplers: [UInt32: JSObject] = [:]
    var indexedBuffers: [UInt32: [UInt32: JSObject]] = [:]
    var activeQueries: [UInt32: JSObject] = [:]
    var framebufferAttachments: [UInt32: [UInt32: JSObject]] = [:]

    var drawingBufferWidth: Int { isContextLost ? 0 : backend.drawingBufferWidth }
    var drawingBufferHeight: Int { isContextLost ? 0 : backend.drawingBufferHeight }

    init?(
        surface: any CanvasSurface,
        realm: CanvasRealm,
        attributes: WebGLAttributes,
        isWebGL2: Bool
    ) {
        let size = surface.dimensions
        guard
            let backend = WebGLBackend(
                width: size.width,
                height: size.height,
                attributes: attributes,
                isWebGL2: isWebGL2
            )
        else {
            return nil
        }
        self.surface = surface
        self.realm = realm
        self.backend = backend
        self.attributes = attributes
        self.isWebGL2 = isWebGL2
    }

    // MARK: - CanvasBackingContext

    // Presentation can clear the script-visible drawing buffer. Keep its
    // last image for page repaints until the canvas itself changes.
    private var displayImage: CGImage?

    func imageForDisplay() -> CGImage? {
        if let displayImage { return displayImage }
        displayImage = snapshotImage()
        return displayImage
    }

    func snapshotImage() -> CGImage? {
        guard !isContextLost else { return nil }
        return backend.snapshotCGImage()
    }

    func discardImage() { didPresentFrame() }

    func didPresentFrame() {
        guard !isContextLost else { return }
        backend.markPresented()
    }

    func close() {
        displayImage = nil
        surface.close()
        clearBindings()
        extensions.reset()
        backend.close()
    }

    func visitReferences(contextObject: JSObject, in graph: inout JSReferenceGraph) {
        func visit(_ object: JSObject?) {
            if let object { graph.visitCached(object, alongside: contextObject) }
        }
        visit(currentProgram)
        visit(boundDrawFramebuffer)
        visit(boundReadFramebuffer)
        visit(boundRenderbuffer)
        visit(boundVertexArray)
        visit(boundTransformFeedback)
        for obj in boundBuffers.values { visit(obj) }
        for obj in vaoElementArrayBuffers.values { visit(obj) }
        for map in vaoAttribBuffers.values { for obj in map.values { visit(obj) } }
        for map in boundTextures.values { for obj in map.values { visit(obj) } }
        for obj in boundSamplers.values { visit(obj) }
        for map in indexedBuffers.values { for obj in map.values { visit(obj) } }
        for obj in activeQueries.values { visit(obj) }
        for map in framebufferAttachments.values { for obj in map.values { visit(obj) } }
        extensions.visitCached(alongside: contextObject, in: &graph)
    }

    func canvasDidResize() {
        guard !isContextLost else { return }
        let size = surface.dimensions
        displayImage = nil
        backend.resize(width: size.width, height: size.height)
        surface.didPaint()
    }

    // MARK: - Error Queue

    func recordError(_ code: UInt32) {
        guard code != WebGLConstants.noError else { return }
        if !errorQueue.contains(code) {
            errorQueue.append(code)
        }
    }

    func popError() -> UInt32 {
        if isContextLost {
            if contextLostErrorPending {
                contextLostErrorPending = false
                return WebGLConstants.contextLostWebGL
            }
            return WebGLConstants.noError
        }
        if !errorQueue.isEmpty {
            return errorQueue.removeFirst()
        }
        return backend.getError()
    }

    // MARK: - Context Loss & Restore

    func loseContext() throws {
        guard !isContextLost else {
            recordError(WebGLConstants.invalidOperation)
            return
        }
        displayImage = nil
        isContextLost = true
        contextLostErrorPending = true
        canRestoreContext = false
        clearBindings()
        backend.close()
        surface.didPaint()

        if let realm, case .object(let canvasObj) = surface.object {
            let notCanceled = try realm.events.dispatchWebGLContextEvent(
                "webglcontextlost",
                on: canvasObj,
                statusMessage: "",
                cancelable: true
            )
            canRestoreContext = !notCanceled
        }
    }

    func restoreContext() throws {
        guard isContextLost else {
            recordError(WebGLConstants.invalidOperation)
            return
        }
        guard canRestoreContext, let realm else {
            recordError(WebGLConstants.invalidOperation)
            return
        }
        let size = surface.dimensions
        guard
            let recreated = WebGLBackend(
                width: size.width,
                height: size.height,
                attributes: attributes,
                isWebGL2: isWebGL2
            )
        else {
            recordError(WebGLConstants.outOfMemory)
            return
        }
        backend = recreated
        pixelStore = WebGLPixelStore()
        errorQueue.removeAll()
        clearBindings()
        isContextLost = false
        contextLostErrorPending = false
        canRestoreContext = false
        surface.didPaint()

        if case .object(let canvasObj) = surface.object {
            try realm.events.dispatchWebGLContextEvent(
                "webglcontextrestored",
                on: canvasObj,
                statusMessage: "",
                cancelable: false
            )
        }
    }

    // MARK: - Binding & Draw State Helpers

    var boundVertexArrayHandle: UInt32 {
        (boundVertexArray?.hostState as? WebGLVertexArrayObjectState)?.handle ?? 0
    }

    var boundDrawFramebufferHandle: UInt32 {
        (boundDrawFramebuffer?.hostState as? WebGLFramebufferState)?.handle ?? 0
    }

    var boundReadFramebufferHandle: UInt32 {
        (boundReadFramebuffer?.hostState as? WebGLFramebufferState)?.handle ?? 0
    }

    var isDefaultDrawFramebufferBound: Bool {
        boundDrawFramebuffer == nil
    }

    func didMutateDrawFramebuffer() {
        if isDefaultDrawFramebufferBound {
            displayImage = nil
            surface.didPaint()
        }
    }

    func boundBuffer(for target: UInt32) -> JSObject? {
        if target == WebGLConstants.elementArrayBuffer {
            return vaoElementArrayBuffers[boundVertexArrayHandle]
        }
        return boundBuffers[target]
    }

    func setBoundBuffer(_ object: JSObject?, for target: UInt32) {
        if target == WebGLConstants.elementArrayBuffer {
            vaoElementArrayBuffers[boundVertexArrayHandle] = object
        } else {
            boundBuffers[target] = object
        }
    }

    func boundTexture(for target: UInt32) -> JSObject? {
        boundTextures[activeTextureUnit]?[target]
    }

    func setBoundTexture(_ object: JSObject?, for target: UInt32) {
        var unitMap = boundTextures[activeTextureUnit] ?? [:]
        unitMap[target] = object
        boundTextures[activeTextureUnit] = unitMap
    }

    func setVertexAttribBuffer(_ object: JSObject?, for index: UInt32) {
        let vao = boundVertexArrayHandle
        var map = vaoAttribBuffers[vao] ?? [:]
        map[index] = object
        vaoAttribBuffers[vao] = map
    }

    func vertexAttribBuffer(for index: UInt32) -> JSObject? {
        vaoAttribBuffers[boundVertexArrayHandle]?[index]
    }

    // MARK: - Shared VAO Helpers (used by WebGL 2 & OES_vertex_array_object)

    func createVertexArrayObject(in realm: CanvasRealm) -> JSValue {
        let handle = backend.createVertexArray()
        guard handle != 0 else { return .null }
        let obj = realm.context.makeHostObject(prototype: realm.webgl.types.vertexArrayObject)
        obj.hostState = WebGLVertexArrayObjectState(handle: handle, context: self)
        return .object(obj)
    }

    func deleteVertexArrayObject(_ value: JSValue?) {
        guard let value else { return }
        switch value {
        case .null, .undefined: return
        case .object(let obj):
            guard let state = obj.hostState as? WebGLVertexArrayObjectState, state.context === self else {
                recordError(WebGLConstants.invalidOperation)
                return
            }
            guard !state.deleted else { return }
            state.deleted = true
            if boundVertexArray === obj {
                boundVertexArray = nil
            }
            vaoElementArrayBuffers.removeValue(forKey: state.handle)
            vaoAttribBuffers.removeValue(forKey: state.handle)
            backend.deleteVertexArray(state.handle)
        default:
            recordError(WebGLConstants.invalidOperation)
        }
    }

    func isVertexArrayObject(_ value: JSValue?) -> Bool {
        guard let value, case .object(let obj) = value,
            let state = obj.hostState as? WebGLVertexArrayObjectState,
            state.context === self, !state.deleted, state.everBound
        else { return false }
        return backend.isVertexArray(state.handle)
    }

    func bindVertexArrayObject(_ value: JSValue?) {
        guard let value else {
            boundVertexArray = nil
            backend.bindVertexArray(0)
            return
        }
        switch value {
        case .null, .undefined:
            boundVertexArray = nil
            backend.bindVertexArray(0)
        case .object(let obj):
            guard let state = obj.hostState as? WebGLVertexArrayObjectState, state.context === self,
                !state.deleted
            else {
                recordError(WebGLConstants.invalidOperation)
                return
            }
            state.everBound = true
            boundVertexArray = obj
            backend.bindVertexArray(state.handle)
        default:
            recordError(WebGLConstants.invalidOperation)
        }
    }

    // MARK: - Helpers

    func clearBindings() {
        activeTextureUnit = 0
        currentProgram = nil
        boundDrawFramebuffer = nil
        boundReadFramebuffer = nil
        boundRenderbuffer = nil
        boundVertexArray = nil
        boundTransformFeedback = nil
        boundBuffers.removeAll()
        vaoElementArrayBuffers.removeAll()
        vaoAttribBuffers.removeAll()
        boundTextures.removeAll()
        boundSamplers.removeAll()
        indexedBuffers.removeAll()
        activeQueries.removeAll()
        framebufferAttachments.removeAll()
    }

    static func from(_ receiver: JSValue) throws -> WebGLContext {
        guard case .object(let object) = receiver, let state = object.hostState as? WebGLContext else {
            throw JSError.type("Expected a WebGLRenderingContext")
        }
        return state
    }

    static func fromWebGL2(_ receiver: JSValue) throws -> WebGLContext {
        guard case .object(let object) = receiver,
            let state = object.hostState as? WebGLContext,
            state.isWebGL2
        else {
            throw JSError.type("Expected a WebGL2RenderingContext")
        }
        return state
    }
}
