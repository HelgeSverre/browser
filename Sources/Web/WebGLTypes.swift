import Graphics
import JavaScript

/// Base protocol for WebGL handle-backed host objects belonging to a specific context.
protocol WebGLOwnedObject: AnyObject {
    var context: WebGLContext? { get }
    var deleted: Bool { get set }
}

final class WebGLBufferState: WebGLOwnedObject {
    let handle: UInt32
    weak var context: WebGLContext?
    var deleted = false
    var everBound = false

    init(handle: UInt32, context: WebGLContext) {
        self.handle = handle
        self.context = context
    }
}

final class WebGLFramebufferState: WebGLOwnedObject {
    let handle: UInt32
    weak var context: WebGLContext?
    var deleted = false
    var everBound = false

    init(handle: UInt32, context: WebGLContext) {
        self.handle = handle
        self.context = context
    }
}

final class WebGLProgramState: WebGLOwnedObject {
    let handle: UInt32
    weak var context: WebGLContext?
    var deleted = false
    var linkGeneration: UInt64 = 0
    var attachedShaders: [JSObject] = []
    var linkErrorLog: String?

    init(handle: UInt32, context: WebGLContext) {
        self.handle = handle
        self.context = context
    }
}

final class WebGLRenderbufferState: WebGLOwnedObject {
    let handle: UInt32
    weak var context: WebGLContext?
    var deleted = false
    var everBound = false

    init(handle: UInt32, context: WebGLContext) {
        self.handle = handle
        self.context = context
    }
}

final class WebGLShaderState: WebGLOwnedObject {
    let handle: UInt32
    let type: UInt32
    weak var context: WebGLContext?
    var deleted = false
    var source: String = ""
    var translatedSource: String?
    var translationError: String?
    var compiled = false

    init(handle: UInt32, type: UInt32, context: WebGLContext) {
        self.handle = handle
        self.type = type
        self.context = context
    }
}

final class WebGLTextureState: WebGLOwnedObject {
    let handle: UInt32
    weak var context: WebGLContext?
    var deleted = false
    var everBound = false

    init(handle: UInt32, context: WebGLContext) {
        self.handle = handle
        self.context = context
    }
}

final class WebGLUniformLocationState {
    let location: Int32
    weak var program: WebGLProgramState?
    let linkGeneration: UInt64

    init(location: Int32, program: WebGLProgramState) {
        self.location = location
        self.program = program
        self.linkGeneration = program.linkGeneration
    }

    func isValid(for program: WebGLProgramState) -> Bool {
        self.program === program && self.linkGeneration == program.linkGeneration
    }
}

final class WebGLActiveInfoState {
    let info: WebGLActiveInfo

    init(_ info: WebGLActiveInfo) {
        self.info = info
    }

    static func from(_ receiver: JSValue) throws -> WebGLActiveInfoState {
        guard case .object(let object) = receiver, let state = object.hostState as? WebGLActiveInfoState
        else {
            throw JSError.type("Expected a WebGLActiveInfo")
        }
        return state
    }
}

final class WebGLShaderPrecisionFormatState {
    let format: WebGLShaderPrecisionFormat

    init(_ format: WebGLShaderPrecisionFormat) {
        self.format = format
    }

    static func from(_ receiver: JSValue) throws -> WebGLShaderPrecisionFormatState {
        guard case .object(let object) = receiver,
            let state = object.hostState as? WebGLShaderPrecisionFormatState
        else {
            throw JSError.type("Expected a WebGLShaderPrecisionFormat")
        }
        return state
    }
}

final class WebGLVertexArrayObjectState: WebGLOwnedObject {
    let handle: UInt32
    weak var context: WebGLContext?
    var deleted = false
    var everBound = false

    init(handle: UInt32, context: WebGLContext) {
        self.handle = handle
        self.context = context
    }
}

final class WebGLQueryState: WebGLOwnedObject {
    let handle: UInt32
    weak var context: WebGLContext?
    var deleted = false
    var everBound = false

    init(handle: UInt32, context: WebGLContext) {
        self.handle = handle
        self.context = context
    }
}

final class WebGLSamplerState: WebGLOwnedObject {
    let handle: UInt32
    weak var context: WebGLContext?
    var deleted = false

    init(handle: UInt32, context: WebGLContext) {
        self.handle = handle
        self.context = context
    }
}

final class WebGLSyncState: WebGLOwnedObject {
    let handle: UInt64
    weak var context: WebGLContext?
    var deleted = false

    init(handle: UInt64, context: WebGLContext) {
        self.handle = handle
        self.context = context
    }
}

final class WebGLTransformFeedbackState: WebGLOwnedObject {
    let handle: UInt32
    weak var context: WebGLContext?
    var deleted = false
    var everBound = false

    init(handle: UInt32, context: WebGLContext) {
        self.handle = handle
        self.context = context
    }
}

/// Intrinsic prototypes for all WebGL 1 and WebGL 2 wrapper object interfaces.
struct WebGLTypePrototypes {
    let buffer: JSObject
    let framebuffer: JSObject
    let program: JSObject
    let renderbuffer: JSObject
    let shader: JSObject
    let texture: JSObject
    let uniformLocation: JSObject
    let activeInfo: JSObject
    let shaderPrecisionFormat: JSObject
    let vertexArrayObject: JSObject
    let query: JSObject
    let sampler: JSObject
    let sync: JSObject
    let transformFeedback: JSObject

    init(in context: JSContext) {
        let object = context.installHostInterface("WebGLObject")
        buffer = context.installHostInterface("WebGLBuffer", inheriting: object)
        framebuffer = context.installHostInterface("WebGLFramebuffer", inheriting: object)
        program = context.installHostInterface("WebGLProgram", inheriting: object)
        renderbuffer = context.installHostInterface("WebGLRenderbuffer", inheriting: object)
        shader = context.installHostInterface("WebGLShader", inheriting: object)
        texture = context.installHostInterface("WebGLTexture", inheriting: object)
        uniformLocation = context.installHostInterface("WebGLUniformLocation")
        activeInfo = context.installHostInterface("WebGLActiveInfo") { info in
            info.getter("name") { .string(try WebGLActiveInfoState.from($0).info.name) }
            info.getter("size") { .number(Double(try WebGLActiveInfoState.from($0).info.size)) }
            info.getter("type") { .number(Double(try WebGLActiveInfoState.from($0).info.type)) }
        }
        shaderPrecisionFormat = context.installHostInterface("WebGLShaderPrecisionFormat") { format in
            format.getter("rangeMin") {
                .number(Double(try WebGLShaderPrecisionFormatState.from($0).format.rangeMin))
            }
            format.getter("rangeMax") {
                .number(Double(try WebGLShaderPrecisionFormatState.from($0).format.rangeMax))
            }
            format.getter("precision") {
                .number(Double(try WebGLShaderPrecisionFormatState.from($0).format.precision))
            }
        }
        vertexArrayObject = context.installHostInterface("WebGLVertexArrayObject", inheriting: object)
        query = context.installHostInterface("WebGLQuery", inheriting: object)
        sampler = context.installHostInterface("WebGLSampler", inheriting: object)
        sync = context.installHostInterface("WebGLSync", inheriting: object)
        transformFeedback = context.installHostInterface("WebGLTransformFeedback", inheriting: object)
    }
}
