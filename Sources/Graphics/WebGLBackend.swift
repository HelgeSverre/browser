import COpenGL
import CoreGraphics
import Foundation
import Synchronization

/// Thread-safe macOS OpenGL 4.1 Core Profile backend implementing WebGL 1 and WebGL 2 operations
/// over an offscreen drawing buffer.
package final class WebGLBackend: @unchecked Sendable {
    // WebGL legacy/extension constants absent from OpenGL 4.1 Core headers.
    private static let glAlpha: UInt32 = 0x1906
    private static let glLuminance: UInt32 = 0x1909
    private static let glLuminanceAlpha: UInt32 = 0x190A
    private static let glHalfFloatOES: UInt32 = 0x8D61

    private static let glRedBits: UInt32 = 0x0D52
    private static let glGreenBits: UInt32 = 0x0D53
    private static let glBlueBits: UInt32 = 0x0D54
    private static let glAlphaBits: UInt32 = 0x0D55
    private static let glDepthBits: UInt32 = 0x0D56
    private static let glStencilBits: UInt32 = 0x0D57

    private static let glUnpackFlipYWebGL: UInt32 = 0x9240
    private static let glUnpackPremultiplyAlphaWebGL: UInt32 = 0x9241
    private static let glUnpackColorspaceConversionWebGL: UInt32 = 0x9243

    private static let glLowFloat: UInt32 = 0x8DF0
    private static let glMediumFloat: UInt32 = 0x8DF1
    private static let glHighFloat: UInt32 = 0x8DF2
    private static let glLowInt: UInt32 = 0x8DF3
    private static let glMediumInt: UInt32 = 0x8DF4
    private static let glHighInt: UInt32 = 0x8DF5

    private static let glDepth: UInt32 = 0x1801
    private static let glStencil: UInt32 = 0x1802

    private final class State: @unchecked Sendable {
        var context: CGLContextObj?
        let contextID: UInt64
        var isClosed = false
        let drawingBuffer: WebGLDrawingBuffer
        var defaultVAO: GLuint = 0
        var boundVertexArray: UInt32 = 0
        var boundDrawFramebuffer: UInt32 = 0
        var boundReadFramebuffer: UInt32 = 0
        var userColorMask: (red: Bool, green: Bool, blue: Bool, alpha: Bool) = (true, true, true, true)
        var supportedGLExtensions: Set<String> = []
        var supportsTextureStorage = false
        var nextSyncHandle: UInt64 = 1
        var syncObjects: [UInt64: GLsync] = [:]

        init(context: CGLContextObj, contextID: UInt64, attributes: WebGLAttributes) {
            self.context = context
            self.contextID = contextID
            self.drawingBuffer = WebGLDrawingBuffer(attributes: attributes)
        }
    }

    package let attributes: WebGLAttributes
    package let isWebGL2: Bool
    private let mutex: Mutex<State>

    package init?(
        width: Int,
        height: Int,
        attributes: WebGLAttributes = WebGLAttributes(),
        isWebGL2: Bool = true
    ) {
        guard let context = copengl_create_core_context() else {
            return nil
        }

        self.attributes = attributes
        self.isWebGL2 = isWebGL2
        let contextID = copengl_next_context_id()
        let state = State(context: context, contextID: contextID, attributes: attributes)

        copengl_make_current_context(context, contextID)

        // Core Profile bootstrap: mandatory default VAO, programmable point size, seamless cubemaps.
        var defaultVAO: GLuint = 0
        copengl_glGenVertexArrays(1, &defaultVAO)
        copengl_glBindVertexArray(defaultVAO)
        state.defaultVAO = defaultVAO

        copengl_glEnable(GLenum(GL_PROGRAM_POINT_SIZE))
        copengl_glEnable(GLenum(GL_TEXTURE_CUBE_MAP_SEAMLESS))

        // Query GL 4.1 Core extensions via glGetStringi.
        var extensionCount: GLint = 0
        copengl_glGetIntegerv(GLenum(GL_NUM_EXTENSIONS), &extensionCount)
        var extensions = Set<String>()
        if extensionCount > 0 {
            extensions.reserveCapacity(Int(extensionCount))
            for i in 0..<GLuint(extensionCount) {
                if let ptr = copengl_glGetStringi(GLenum(GL_EXTENSIONS), i) {
                    extensions.insert(String(cString: ptr))
                }
            }
        }
        state.supportedGLExtensions = extensions
        state.supportsTextureStorage = extensions.contains("GL_ARB_texture_storage")

        // Allocate offscreen drawing buffer and bind it as default draw/read FBO.
        state.drawingBuffer.allocate(width: width, height: height)
        copengl_glBindFramebuffer(GLenum(GL_DRAW_FRAMEBUFFER), state.drawingBuffer.drawFramebuffer)
        copengl_glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), state.drawingBuffer.readFramebuffer)
        copengl_glViewport(
            0,
            0,
            GLsizei(state.drawingBuffer.width),
            GLsizei(state.drawingBuffer.height)
        )
        copengl_glScissor(
            0,
            0,
            GLsizei(state.drawingBuffer.width),
            GLsizei(state.drawingBuffer.height)
        )

        if !attributes.alpha {
            copengl_glColorMask(
                GLboolean(GL_TRUE),
                GLboolean(GL_TRUE),
                GLboolean(GL_TRUE),
                GLboolean(GL_FALSE)
            )
        }

        self.mutex = Mutex(state)
    }

    deinit {
        close()
    }

    // MARK: - Context Lifecycle & Drawing Buffer

    package var drawingBufferWidth: Int {
        mutex.withLock { $0.drawingBuffer.width }
    }

    package var drawingBufferHeight: Int {
        mutex.withLock { $0.drawingBuffer.height }
    }

    package var isClosed: Bool {
        mutex.withLock { $0.isClosed }
    }

    package var sampleCount: Int32 {
        mutex.withLock { Int32($0.drawingBuffer.sampleCount) }
    }

    package func resize(width: Int, height: Int) {
        withContext { state in
            state.drawingBuffer.allocate(width: width, height: height)
            if state.boundDrawFramebuffer == 0 {
                copengl_glBindFramebuffer(GLenum(GL_DRAW_FRAMEBUFFER), state.drawingBuffer.drawFramebuffer)
                applyEffectiveColorMask(state)
            }
            if state.boundReadFramebuffer == 0 {
                copengl_glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), state.drawingBuffer.readFramebuffer)
            }
            copengl_glViewport(
                0,
                0,
                GLsizei(state.drawingBuffer.width),
                GLsizei(state.drawingBuffer.height)
            )
        }
    }

    /// Marks the current drawing buffer as presented to the compositor.
    /// When `preserveDrawingBuffer` is `false`, schedules a lazy clear before the next default FBO access.
    package func markPresented() {
        mutex.withLock { state in
            guard !state.isClosed, !attributes.preserveDrawingBuffer else { return }
            state.drawingBuffer.needsClearBeforeUse = true
            state.drawingBuffer.cachedSnapshot = nil
        }
    }

    package func snapshotCGImage() -> CGImage? {
        withContext { state in
            state.drawingBuffer.snapshotCGImage(boundReadFramebuffer: state.boundReadFramebuffer)
        } ?? nil
    }

    package func close() {
        mutex.withLock { state in
            guard !state.isClosed else { return }
            state.isClosed = true
            guard let context = state.context else { return }
            state.context = nil

            copengl_make_current_context(context, state.contextID)
            state.drawingBuffer.destroy()
            if state.defaultVAO != 0 {
                var vao = state.defaultVAO
                copengl_glDeleteVertexArrays(1, &vao)
                state.defaultVAO = 0
            }
            for sync in state.syncObjects.values {
                copengl_glDeleteSync(sync)
            }
            state.syncObjects.removeAll()
            copengl_clear_current_context(context)
            copengl_release_context(context)
        }
    }

    // MARK: - Internal Helpers

    @discardableResult
    private func withContext<T>(_ body: (State) -> T) -> T? {
        mutex.withLock { state in
            guard !state.isClosed, let context = state.context else { return nil }
            copengl_make_current_context(context, state.contextID)
            return body(state)
        }
    }

    private func applyEffectiveColorMask(_ state: State) {
        let effectiveAlpha =
            (state.boundDrawFramebuffer == 0 && !attributes.alpha)
            ? false
            : state.userColorMask.alpha
        copengl_glColorMask(
            state.userColorMask.red ? GLboolean(GL_TRUE) : GLboolean(GL_FALSE),
            state.userColorMask.green ? GLboolean(GL_TRUE) : GLboolean(GL_FALSE),
            state.userColorMask.blue ? GLboolean(GL_TRUE) : GLboolean(GL_FALSE),
            effectiveAlpha ? GLboolean(GL_TRUE) : GLboolean(GL_FALSE)
        )
    }

    /// Returns `false` if the target is the zero-sized default framebuffer and the operation should be skipped.
    private func prepareDefaultFramebufferForWrite(_ state: State) -> Bool {
        guard state.boundDrawFramebuffer == 0 else { return true }
        if state.drawingBuffer.isZeroSized { return false }
        if state.drawingBuffer.needsClearBeforeUse {
            state.drawingBuffer.clearToInitialState()
        }
        return true
    }

    private func markDefaultFramebufferMutated(_ state: State) {
        guard state.boundDrawFramebuffer == 0 else { return }
        state.drawingBuffer.cachedSnapshot = nil
        if state.drawingBuffer.isMultisampled {
            state.drawingBuffer.needsResolve = true
        }
    }

    /// Returns `false` if the source is the zero-sized default framebuffer and the read should be skipped.
    private func prepareDefaultFramebufferForRead(_ state: State) -> Bool {
        guard state.boundReadFramebuffer == 0 else { return true }
        if state.drawingBuffer.isZeroSized { return false }
        if state.drawingBuffer.needsClearBeforeUse {
            state.drawingBuffer.clearToInitialState()
        }
        state.drawingBuffer.resolveIfNeeded()
        return true
    }

    private func framebufferAttachmentBitDepth(
        _ state: State,
        defaultValue: Int32,
        attachment: GLenum,
        pname: GLenum
    ) -> Int32 {
        if state.boundDrawFramebuffer == 0 {
            return state.drawingBuffer.isZeroSized ? 0 : defaultValue
        }
        var objectType: GLint = 0
        copengl_glGetFramebufferAttachmentParameteriv(
            GLenum(GL_DRAW_FRAMEBUFFER),
            attachment,
            GLenum(GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE),
            &objectType
        )
        guard objectType != GL_NONE else { return 0 }
        var bits: GLint = 0
        copengl_glGetFramebufferAttachmentParameteriv(
            GLenum(GL_DRAW_FRAMEBUFFER),
            attachment,
            pname,
            &bits
        )
        return bits
    }

    private func configurePrimitiveRestart(for type: UInt32) {
        guard isWebGL2 else { return }
        switch type {
        case UInt32(GL_UNSIGNED_BYTE):
            copengl_glEnable(GLenum(GL_PRIMITIVE_RESTART))
            copengl_glPrimitiveRestartIndex(0xFF)
        case UInt32(GL_UNSIGNED_SHORT):
            copengl_glEnable(GLenum(GL_PRIMITIVE_RESTART))
            copengl_glPrimitiveRestartIndex(0xFFFF)
        case UInt32(GL_UNSIGNED_INT):
            copengl_glEnable(GLenum(GL_PRIMITIVE_RESTART))
            copengl_glPrimitiveRestartIndex(0xFFFF_FFFF)
        default:
            copengl_glDisable(GLenum(GL_PRIMITIVE_RESTART))
        }
    }

    private struct RemappedTextureFormat {
        let internalFormat: GLint
        let format: GLenum
        let type: GLenum
        let swizzle: (GLint, GLint, GLint, GLint)?
    }

    private static func remapPixelType(_ type: UInt32) -> GLenum {
        type == glHalfFloatOES ? GLenum(GL_HALF_FLOAT) : GLenum(type)
    }

    private static func remapPixelFormat(_ format: UInt32) -> GLenum {
        switch format {
        case glLuminance, glAlpha:
            return GLenum(GL_RED)
        case glLuminanceAlpha:
            return GLenum(GL_RG)
        default:
            return GLenum(format)
        }
    }

    private static func remapTextureFormat(
        internalFormat: UInt32,
        format: UInt32,
        type: UInt32
    ) -> RemappedTextureFormat {
        let mappedType = remapPixelType(type)

        if format == glLuminance || internalFormat == glLuminance {
            let sized: GLint
            switch mappedType {
            case GLenum(GL_FLOAT): sized = GL_R32F
            case GLenum(GL_HALF_FLOAT): sized = GL_R16F
            default: sized = GL_R8
            }
            return RemappedTextureFormat(
                internalFormat: sized,
                format: GLenum(GL_RED),
                type: mappedType,
                swizzle: (GL_RED, GL_RED, GL_RED, GL_ONE)
            )
        }

        if format == glAlpha || internalFormat == glAlpha {
            let sized: GLint
            switch mappedType {
            case GLenum(GL_FLOAT): sized = GL_R32F
            case GLenum(GL_HALF_FLOAT): sized = GL_R16F
            default: sized = GL_R8
            }
            return RemappedTextureFormat(
                internalFormat: sized,
                format: GLenum(GL_RED),
                type: mappedType,
                swizzle: (GL_ZERO, GL_ZERO, GL_ZERO, GL_RED)
            )
        }

        if format == glLuminanceAlpha || internalFormat == glLuminanceAlpha {
            let sized: GLint
            switch mappedType {
            case GLenum(GL_FLOAT): sized = GL_RG32F
            case GLenum(GL_HALF_FLOAT): sized = GL_RG16F
            default: sized = GL_RG8
            }
            return RemappedTextureFormat(
                internalFormat: sized,
                format: GLenum(GL_RG),
                type: mappedType,
                swizzle: (GL_RED, GL_RED, GL_RED, GL_GREEN)
            )
        }

        let mappedInternal: GLint
        switch internalFormat {
        case UInt32(GL_RGBA):
            switch mappedType {
            case GLenum(GL_FLOAT): mappedInternal = GL_RGBA32F
            case GLenum(GL_HALF_FLOAT): mappedInternal = GL_RGBA16F
            case GLenum(GL_UNSIGNED_SHORT_4_4_4_4): mappedInternal = GL_RGBA4
            case GLenum(GL_UNSIGNED_SHORT_5_5_5_1): mappedInternal = GL_RGB5_A1
            default: mappedInternal = GL_RGBA8
            }
        case UInt32(GL_RGB):
            switch mappedType {
            case GLenum(GL_FLOAT): mappedInternal = GL_RGB32F
            case GLenum(GL_HALF_FLOAT): mappedInternal = GL_RGB16F
            case GLenum(GL_UNSIGNED_SHORT_5_6_5): mappedInternal = GL_RGB565
            default: mappedInternal = GL_RGB8
            }
        case UInt32(GL_SRGB):
            mappedInternal = GL_SRGB8
        case UInt32(GL_SRGB_ALPHA):
            mappedInternal = GL_SRGB8_ALPHA8
        case UInt32(GL_DEPTH_COMPONENT):
            switch mappedType {
            case GLenum(GL_FLOAT): mappedInternal = GL_DEPTH_COMPONENT32F
            case GLenum(GL_UNSIGNED_SHORT): mappedInternal = GL_DEPTH_COMPONENT16
            default: mappedInternal = GL_DEPTH_COMPONENT24
            }
        case UInt32(GL_DEPTH_STENCIL):
            mappedInternal = GL_DEPTH24_STENCIL8
        default:
            mappedInternal = GLint(bitPattern: internalFormat)
        }

        return RemappedTextureFormat(
            internalFormat: mappedInternal,
            format: remapPixelFormat(format),
            type: mappedType,
            swizzle: nil
        )
    }

    private static func textureParameterTarget(for target: UInt32) -> GLenum? {
        switch target {
        case UInt32(GL_TEXTURE_CUBE_MAP_POSITIVE_X)...UInt32(GL_TEXTURE_CUBE_MAP_NEGATIVE_Z):
            return GLenum(GL_TEXTURE_CUBE_MAP)
        case UInt32(GL_TEXTURE_2D),
            UInt32(GL_TEXTURE_3D),
            UInt32(GL_TEXTURE_2D_ARRAY),
            UInt32(GL_TEXTURE_CUBE_MAP):
            return GLenum(target)
        default:
            return nil
        }
    }

    private static func applyTextureSwizzle(target: UInt32, swizzle: (GLint, GLint, GLint, GLint)?) {
        guard let paramTarget = textureParameterTarget(for: target) else { return }
        var values: [GLint]
        if let swizzle {
            values = [swizzle.0, swizzle.1, swizzle.2, swizzle.3]
        } else {
            values = [GL_RED, GL_GREEN, GL_BLUE, GL_ALPHA]
        }
        copengl_glTexParameteriv(paramTarget, GLenum(GL_TEXTURE_SWIZZLE_RGBA), &values)
    }

    private static func remapRenderbufferInternalFormat(_ internalFormat: UInt32) -> GLenum {
        switch internalFormat {
        case UInt32(GL_DEPTH_STENCIL):
            return GLenum(GL_DEPTH24_STENCIL8)
        case UInt32(GL_DEPTH_COMPONENT):
            return GLenum(GL_DEPTH_COMPONENT24)
        case UInt32(GL_RGBA):
            return GLenum(GL_RGBA8)
        case UInt32(GL_RGB):
            return GLenum(GL_RGB8)
        default:
            return GLenum(internalFormat)
        }
    }

    private static func baseFormatAndType(forSizedInternalFormat internalFormat: UInt32) -> (GLenum, GLenum) {
        switch internalFormat {
        case UInt32(GL_R8): return (GLenum(GL_RED), GLenum(GL_UNSIGNED_BYTE))
        case UInt32(GL_R8_SNORM): return (GLenum(GL_RED), GLenum(GL_BYTE))
        case UInt32(GL_R16F): return (GLenum(GL_RED), GLenum(GL_HALF_FLOAT))
        case UInt32(GL_R32F): return (GLenum(GL_RED), GLenum(GL_FLOAT))
        case UInt32(GL_R8I): return (GLenum(GL_RED_INTEGER), GLenum(GL_BYTE))
        case UInt32(GL_R8UI): return (GLenum(GL_RED_INTEGER), GLenum(GL_UNSIGNED_BYTE))
        case UInt32(GL_R16I): return (GLenum(GL_RED_INTEGER), GLenum(GL_SHORT))
        case UInt32(GL_R16UI): return (GLenum(GL_RED_INTEGER), GLenum(GL_UNSIGNED_SHORT))
        case UInt32(GL_R32I): return (GLenum(GL_RED_INTEGER), GLenum(GL_INT))
        case UInt32(GL_R32UI): return (GLenum(GL_RED_INTEGER), GLenum(GL_UNSIGNED_INT))

        case UInt32(GL_RG8): return (GLenum(GL_RG), GLenum(GL_UNSIGNED_BYTE))
        case UInt32(GL_RG8_SNORM): return (GLenum(GL_RG), GLenum(GL_BYTE))
        case UInt32(GL_RG16F): return (GLenum(GL_RG), GLenum(GL_HALF_FLOAT))
        case UInt32(GL_RG32F): return (GLenum(GL_RG), GLenum(GL_FLOAT))
        case UInt32(GL_RG8I): return (GLenum(GL_RG_INTEGER), GLenum(GL_BYTE))
        case UInt32(GL_RG8UI): return (GLenum(GL_RG_INTEGER), GLenum(GL_UNSIGNED_BYTE))
        case UInt32(GL_RG16I): return (GLenum(GL_RG_INTEGER), GLenum(GL_SHORT))
        case UInt32(GL_RG16UI): return (GLenum(GL_RG_INTEGER), GLenum(GL_UNSIGNED_SHORT))
        case UInt32(GL_RG32I): return (GLenum(GL_RG_INTEGER), GLenum(GL_INT))
        case UInt32(GL_RG32UI): return (GLenum(GL_RG_INTEGER), GLenum(GL_UNSIGNED_INT))

        case UInt32(GL_RGB8), UInt32(GL_SRGB8): return (GLenum(GL_RGB), GLenum(GL_UNSIGNED_BYTE))
        case UInt32(GL_RGB8_SNORM): return (GLenum(GL_RGB), GLenum(GL_BYTE))
        case UInt32(GL_RGB565): return (GLenum(GL_RGB), GLenum(GL_UNSIGNED_SHORT_5_6_5))
        case UInt32(GL_R11F_G11F_B10F): return (GLenum(GL_RGB), GLenum(GL_UNSIGNED_INT_10F_11F_11F_REV))
        case UInt32(GL_RGB9_E5): return (GLenum(GL_RGB), GLenum(GL_UNSIGNED_INT_5_9_9_9_REV))
        case UInt32(GL_RGB16F): return (GLenum(GL_RGB), GLenum(GL_HALF_FLOAT))
        case UInt32(GL_RGB32F): return (GLenum(GL_RGB), GLenum(GL_FLOAT))
        case UInt32(GL_RGB8I): return (GLenum(GL_RGB_INTEGER), GLenum(GL_BYTE))
        case UInt32(GL_RGB8UI): return (GLenum(GL_RGB_INTEGER), GLenum(GL_UNSIGNED_BYTE))
        case UInt32(GL_RGB16I): return (GLenum(GL_RGB_INTEGER), GLenum(GL_SHORT))
        case UInt32(GL_RGB16UI): return (GLenum(GL_RGB_INTEGER), GLenum(GL_UNSIGNED_SHORT))
        case UInt32(GL_RGB32I): return (GLenum(GL_RGB_INTEGER), GLenum(GL_INT))
        case UInt32(GL_RGB32UI): return (GLenum(GL_RGB_INTEGER), GLenum(GL_UNSIGNED_INT))

        case UInt32(GL_RGBA8), UInt32(GL_SRGB8_ALPHA8): return (GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE))
        case UInt32(GL_RGBA8_SNORM): return (GLenum(GL_RGBA), GLenum(GL_BYTE))
        case UInt32(GL_RGB5_A1): return (GLenum(GL_RGBA), GLenum(GL_UNSIGNED_SHORT_5_5_5_1))
        case UInt32(GL_RGBA4): return (GLenum(GL_RGBA), GLenum(GL_UNSIGNED_SHORT_4_4_4_4))
        case UInt32(GL_RGB10_A2): return (GLenum(GL_RGBA), GLenum(GL_UNSIGNED_INT_2_10_10_10_REV))
        case UInt32(GL_RGB10_A2UI): return (GLenum(GL_RGBA_INTEGER), GLenum(GL_UNSIGNED_INT_2_10_10_10_REV))
        case UInt32(GL_RGBA16F): return (GLenum(GL_RGBA), GLenum(GL_HALF_FLOAT))
        case UInt32(GL_RGBA32F): return (GLenum(GL_RGBA), GLenum(GL_FLOAT))
        case UInt32(GL_RGBA8I): return (GLenum(GL_RGBA_INTEGER), GLenum(GL_BYTE))
        case UInt32(GL_RGBA8UI): return (GLenum(GL_RGBA_INTEGER), GLenum(GL_UNSIGNED_BYTE))
        case UInt32(GL_RGBA16I): return (GLenum(GL_RGBA_INTEGER), GLenum(GL_SHORT))
        case UInt32(GL_RGBA16UI): return (GLenum(GL_RGBA_INTEGER), GLenum(GL_UNSIGNED_SHORT))
        case UInt32(GL_RGBA32I): return (GLenum(GL_RGBA_INTEGER), GLenum(GL_INT))
        case UInt32(GL_RGBA32UI): return (GLenum(GL_RGBA_INTEGER), GLenum(GL_UNSIGNED_INT))

        case UInt32(GL_DEPTH_COMPONENT16): return (GLenum(GL_DEPTH_COMPONENT), GLenum(GL_UNSIGNED_SHORT))
        case UInt32(GL_DEPTH_COMPONENT24): return (GLenum(GL_DEPTH_COMPONENT), GLenum(GL_UNSIGNED_INT))
        case UInt32(GL_DEPTH_COMPONENT32F): return (GLenum(GL_DEPTH_COMPONENT), GLenum(GL_FLOAT))
        case UInt32(GL_DEPTH24_STENCIL8): return (GLenum(GL_DEPTH_STENCIL), GLenum(GL_UNSIGNED_INT_24_8))
        case UInt32(GL_DEPTH32F_STENCIL8):
            return (GLenum(GL_DEPTH_STENCIL), GLenum(GL_FLOAT_32_UNSIGNED_INT_24_8_REV))
        default:
            return (GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE))
        }
    }

    // MARK: - Shaders & Programs

    package func createShader(_ type: UInt32) -> UInt32 {
        withContext { _ in copengl_glCreateShader(GLenum(type)) } ?? 0
    }

    package func shaderSource(_ shader: UInt32, _ source: String) {
        withContext { _ in
            source.withCString { cString in
                var ptr: UnsafePointer<GLchar>? = cString
                var length = GLint(source.utf8.count)
                copengl_glShaderSource(shader, 1, &ptr, &length)
            }
        }
    }

    package func compileShader(_ shader: UInt32) {
        withContext { _ in copengl_glCompileShader(shader) }
    }

    package func getShaderParameter(_ shader: UInt32, pname: UInt32) -> Int32 {
        withContext { _ in
            var value: GLint = 0
            copengl_glGetShaderiv(shader, GLenum(pname), &value)
            return value
        } ?? 0
    }

    package func getShaderInfoLog(_ shader: UInt32) -> String {
        withContext { _ in
            var length: GLint = 0
            copengl_glGetShaderiv(shader, GLenum(GL_INFO_LOG_LENGTH), &length)
            guard length > 0 else { return "" }
            var buffer = [GLchar](repeating: 0, count: Int(length))
            var written: GLsizei = 0
            copengl_glGetShaderInfoLog(shader, GLsizei(length), &written, &buffer)
            return String(decoding: buffer.prefix(Int(written)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        } ?? ""
    }

    package func deleteShader(_ shader: UInt32) {
        withContext { _ in copengl_glDeleteShader(shader) }
    }

    package func isShader(_ shader: UInt32) -> Bool {
        withContext { _ in copengl_glIsShader(shader) != 0 } ?? false
    }

    package func createProgram() -> UInt32 {
        withContext { _ in copengl_glCreateProgram() } ?? 0
    }

    package func attachShader(_ program: UInt32, _ shader: UInt32) {
        withContext { _ in copengl_glAttachShader(program, shader) }
    }

    package func detachShader(_ program: UInt32, _ shader: UInt32) {
        withContext { _ in copengl_glDetachShader(program, shader) }
    }

    package func linkProgram(_ program: UInt32) {
        withContext { _ in copengl_glLinkProgram(program) }
    }

    package func validateProgram(_ program: UInt32) {
        withContext { _ in copengl_glValidateProgram(program) }
    }

    package func useProgram(_ program: UInt32) {
        withContext { _ in copengl_glUseProgram(program) }
    }

    package func getProgramParameter(_ program: UInt32, pname: UInt32) -> Int32 {
        withContext { _ in
            var value: GLint = 0
            copengl_glGetProgramiv(program, GLenum(pname), &value)
            return value
        } ?? 0
    }

    package func getProgramInfoLog(_ program: UInt32) -> String {
        withContext { _ in
            var length: GLint = 0
            copengl_glGetProgramiv(program, GLenum(GL_INFO_LOG_LENGTH), &length)
            guard length > 0 else { return "" }
            var buffer = [GLchar](repeating: 0, count: Int(length))
            var written: GLsizei = 0
            copengl_glGetProgramInfoLog(program, GLsizei(length), &written, &buffer)
            return String(decoding: buffer.prefix(Int(written)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        } ?? ""
    }

    package func deleteProgram(_ program: UInt32) {
        withContext { _ in copengl_glDeleteProgram(program) }
    }

    package func isProgram(_ program: UInt32) -> Bool {
        withContext { _ in copengl_glIsProgram(program) != 0 } ?? false
    }

    package func getAttachedShaders(_ program: UInt32) -> [UInt32] {
        withContext { _ in
            var count: GLint = 0
            copengl_glGetProgramiv(program, GLenum(GL_ATTACHED_SHADERS), &count)
            guard count > 0 else { return [] }
            var shaders = [GLuint](repeating: 0, count: Int(count))
            var written: GLsizei = 0
            copengl_glGetAttachedShaders(program, GLsizei(count), &written, &shaders)
            return Array(shaders.prefix(Int(written)))
        } ?? []
    }

    package func bindAttribLocation(_ program: UInt32, index: UInt32, name: String) {
        withContext { _ in
            name.withCString { cString in
                copengl_glBindAttribLocation(program, index, cString)
            }
        }
    }

    package func getAttribLocation(_ program: UInt32, name: String) -> Int32 {
        withContext { _ in
            name.withCString { cString in
                copengl_glGetAttribLocation(program, cString)
            }
        } ?? -1
    }

    package func getActiveAttrib(_ program: UInt32, index: UInt32) -> WebGLActiveInfo? {
        withContext { _ in
            var maxLength: GLint = 0
            copengl_glGetProgramiv(program, GLenum(GL_ACTIVE_ATTRIBUTE_MAX_LENGTH), &maxLength)
            let bufSize = max(1, Int(maxLength))
            var nameBuffer = [GLchar](repeating: 0, count: bufSize)
            var length: GLsizei = 0
            var size: GLint = 0
            var type: GLenum = 0
            copengl_glGetActiveAttrib(program, index, GLsizei(bufSize), &length, &size, &type, &nameBuffer)
            guard length > 0 || size > 0 else { return nil }
            let name = String(
                decoding: nameBuffer.prefix(Int(length)).map { UInt8(bitPattern: $0) },
                as: UTF8.self
            )
            return WebGLActiveInfo(name: name, size: size, type: type)
        } ?? nil
    }

    package func getActiveUniform(_ program: UInt32, index: UInt32) -> WebGLActiveInfo? {
        withContext { _ in
            var maxLength: GLint = 0
            copengl_glGetProgramiv(program, GLenum(GL_ACTIVE_UNIFORM_MAX_LENGTH), &maxLength)
            let bufSize = max(1, Int(maxLength))
            var nameBuffer = [GLchar](repeating: 0, count: bufSize)
            var length: GLsizei = 0
            var size: GLint = 0
            var type: GLenum = 0
            copengl_glGetActiveUniform(program, index, GLsizei(bufSize), &length, &size, &type, &nameBuffer)
            guard length > 0 || size > 0 else { return nil }
            let name = String(
                decoding: nameBuffer.prefix(Int(length)).map { UInt8(bitPattern: $0) },
                as: UTF8.self
            )
            return WebGLActiveInfo(name: name, size: size, type: type)
        } ?? nil
    }

    package func getUniformLocation(_ program: UInt32, name: String) -> Int32 {
        withContext { _ in
            name.withCString { cString in
                copengl_glGetUniformLocation(program, cString)
            }
        } ?? -1
    }

    package func getUniformBlockIndex(_ program: UInt32, name: String) -> UInt32 {
        withContext { _ in
            name.withCString { cString in
                copengl_glGetUniformBlockIndex(program, cString)
            }
        } ?? GL_INVALID_INDEX
    }

    package func uniformBlockBinding(_ program: UInt32, blockIndex: UInt32, binding: UInt32) {
        withContext { _ in
            copengl_glUniformBlockBinding(program, blockIndex, binding)
        }
    }

    package func getActiveUniformBlockParameter(
        _ program: UInt32,
        blockIndex: UInt32,
        pname: UInt32
    ) -> [Int32] {
        withContext { _ in
            if pname == UInt32(GL_UNIFORM_BLOCK_ACTIVE_UNIFORM_INDICES) {
                var count: GLint = 0
                copengl_glGetActiveUniformBlockiv(
                    program,
                    blockIndex,
                    GLenum(GL_UNIFORM_BLOCK_ACTIVE_UNIFORMS),
                    &count
                )
                guard count > 0 else { return [] }
                var values = [GLint](repeating: 0, count: Int(count))
                copengl_glGetActiveUniformBlockiv(program, blockIndex, GLenum(pname), &values)
                return values
            }
            var value: GLint = 0
            copengl_glGetActiveUniformBlockiv(program, blockIndex, GLenum(pname), &value)
            return [value]
        } ?? []
    }

    package func getActiveUniformBlockName(_ program: UInt32, blockIndex: UInt32) -> String? {
        withContext { _ in
            var maxLength: GLint = 0
            copengl_glGetActiveUniformBlockiv(
                program,
                blockIndex,
                GLenum(GL_UNIFORM_BLOCK_NAME_LENGTH),
                &maxLength
            )
            guard maxLength > 0 else { return nil }
            var buffer = [GLchar](repeating: 0, count: Int(maxLength))
            var written: GLsizei = 0
            copengl_glGetActiveUniformBlockName(program, blockIndex, GLsizei(maxLength), &written, &buffer)
            return String(decoding: buffer.prefix(Int(written)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        } ?? nil
    }

    package func getUniformIndices(_ program: UInt32, names: [String]) -> [UInt32] {
        guard !names.isEmpty else { return [] }
        return withContext { _ in
            let cStrings = names.map { strdup($0) }
            defer { for ptr in cStrings { free(ptr) } }
            let constPtrs: [UnsafePointer<GLchar>?] = cStrings.map { UnsafePointer($0) }
            var indices = [GLuint](repeating: GL_INVALID_INDEX, count: names.count)
            constPtrs.withUnsafeBufferPointer { nameBuf in
                guard let base = nameBuf.baseAddress else { return }
                copengl_glGetUniformIndices(program, GLsizei(names.count), base, &indices)
            }
            return indices
        } ?? []
    }

    package func getActiveUniforms(_ program: UInt32, indices: [UInt32], pname: UInt32) -> [Int32] {
        guard !indices.isEmpty else { return [] }
        return withContext { _ in
            var result = [GLint](repeating: 0, count: indices.count)
            indices.withUnsafeBufferPointer { idxBuf in
                guard let base = idxBuf.baseAddress else { return }
                copengl_glGetActiveUniformsiv(program, GLsizei(indices.count), base, GLenum(pname), &result)
            }
            return result
        } ?? []
    }

    package func transformFeedbackVaryings(_ program: UInt32, varyings: [String], bufferMode: UInt32) {
        withContext { _ in
            let cStrings = varyings.map { strdup($0) }
            defer { for ptr in cStrings { free(ptr) } }
            let constPtrs: [UnsafePointer<GLchar>?] = cStrings.map { UnsafePointer($0) }
            constPtrs.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    copengl_glTransformFeedbackVaryings(
                        program,
                        GLsizei(varyings.count),
                        base,
                        GLenum(bufferMode)
                    )
                } else {
                    var empty: UnsafePointer<GLchar>? = nil
                    copengl_glTransformFeedbackVaryings(program, 0, &empty, GLenum(bufferMode))
                }
            }
        }
    }

    package func getTransformFeedbackVarying(_ program: UInt32, index: UInt32) -> WebGLActiveInfo? {
        withContext { _ in
            var maxLength: GLint = 0
            copengl_glGetProgramiv(program, GLenum(GL_TRANSFORM_FEEDBACK_VARYING_MAX_LENGTH), &maxLength)
            let bufSize = max(1, Int(maxLength))
            var nameBuffer = [GLchar](repeating: 0, count: bufSize)
            var length: GLsizei = 0
            var size: GLsizei = 0
            var type: GLenum = 0
            copengl_glGetTransformFeedbackVarying(
                program,
                index,
                GLsizei(bufSize),
                &length,
                &size,
                &type,
                &nameBuffer
            )
            guard length > 0 || size > 0 else { return nil }
            let name = String(
                decoding: nameBuffer.prefix(Int(length)).map { UInt8(bitPattern: $0) },
                as: UTF8.self
            )
            return WebGLActiveInfo(name: name, size: size, type: type)
        } ?? nil
    }

    package func getFragDataLocation(_ program: UInt32, name: String) -> Int32 {
        withContext { _ in
            name.withCString { copengl_glGetFragDataLocation(program, $0) }
        } ?? -1
    }

    package func getUniformfv(_ program: UInt32, location: Int32, count: Int) -> [Float] {
        guard count > 0 else { return [] }
        return withContext { _ in
            var values = [GLfloat](repeating: 0, count: count)
            copengl_glGetUniformfv(program, location, &values)
            return values
        } ?? []
    }

    package func getUniformiv(_ program: UInt32, location: Int32, count: Int) -> [Int32] {
        guard count > 0 else { return [] }
        return withContext { _ in
            var values = [GLint](repeating: 0, count: count)
            copengl_glGetUniformiv(program, location, &values)
            return values
        } ?? []
    }

    package func getUniformuiv(_ program: UInt32, location: Int32, count: Int) -> [UInt32] {
        guard count > 0 else { return [] }
        return withContext { _ in
            var values = [GLuint](repeating: 0, count: count)
            copengl_glGetUniformuiv(program, location, &values)
            return values
        } ?? []
    }

    // MARK: - Uniforms

    package func uniform1f(_ location: Int32, _ v0: Float) {
        withContext { _ in copengl_glUniform1f(location, v0) }
    }

    package func uniform2f(_ location: Int32, _ v0: Float, _ v1: Float) {
        withContext { _ in copengl_glUniform2f(location, v0, v1) }
    }

    package func uniform3f(_ location: Int32, _ v0: Float, _ v1: Float, _ v2: Float) {
        withContext { _ in copengl_glUniform3f(location, v0, v1, v2) }
    }

    package func uniform4f(_ location: Int32, _ v0: Float, _ v1: Float, _ v2: Float, _ v3: Float) {
        withContext { _ in copengl_glUniform4f(location, v0, v1, v2, v3) }
    }

    package func uniform1i(_ location: Int32, _ v0: Int32) {
        withContext { _ in copengl_glUniform1i(location, v0) }
    }

    package func uniform2i(_ location: Int32, _ v0: Int32, _ v1: Int32) {
        withContext { _ in copengl_glUniform2i(location, v0, v1) }
    }

    package func uniform3i(_ location: Int32, _ v0: Int32, _ v1: Int32, _ v2: Int32) {
        withContext { _ in copengl_glUniform3i(location, v0, v1, v2) }
    }

    package func uniform4i(_ location: Int32, _ v0: Int32, _ v1: Int32, _ v2: Int32, _ v3: Int32) {
        withContext { _ in copengl_glUniform4i(location, v0, v1, v2, v3) }
    }

    package func uniform1ui(_ location: Int32, _ v0: UInt32) {
        withContext { _ in copengl_glUniform1ui(location, v0) }
    }

    package func uniform2ui(_ location: Int32, _ v0: UInt32, _ v1: UInt32) {
        withContext { _ in copengl_glUniform2ui(location, v0, v1) }
    }

    package func uniform3ui(_ location: Int32, _ v0: UInt32, _ v1: UInt32, _ v2: UInt32) {
        withContext { _ in copengl_glUniform3ui(location, v0, v1, v2) }
    }

    package func uniform4ui(_ location: Int32, _ v0: UInt32, _ v1: UInt32, _ v2: UInt32, _ v3: UInt32) {
        withContext { _ in copengl_glUniform4ui(location, v0, v1, v2, v3) }
    }

    package func uniform1fv(_ location: Int32, _ values: UnsafeBufferPointer<Float>) {
        guard !values.isEmpty, let base = values.baseAddress else { return }
        withContext { _ in copengl_glUniform1fv(location, GLsizei(values.count), base) }
    }

    package func uniform1fv(_ location: Int32, _ values: [Float]) {
        values.withUnsafeBufferPointer { uniform1fv(location, $0) }
    }

    package func uniform2fv(_ location: Int32, _ values: UnsafeBufferPointer<Float>) {
        let count = values.count / 2
        guard count > 0, let base = values.baseAddress else { return }
        withContext { _ in copengl_glUniform2fv(location, GLsizei(count), base) }
    }

    package func uniform2fv(_ location: Int32, _ values: [Float]) {
        values.withUnsafeBufferPointer { uniform2fv(location, $0) }
    }

    package func uniform3fv(_ location: Int32, _ values: UnsafeBufferPointer<Float>) {
        let count = values.count / 3
        guard count > 0, let base = values.baseAddress else { return }
        withContext { _ in copengl_glUniform3fv(location, GLsizei(count), base) }
    }

    package func uniform3fv(_ location: Int32, _ values: [Float]) {
        values.withUnsafeBufferPointer { uniform3fv(location, $0) }
    }

    package func uniform4fv(_ location: Int32, _ values: UnsafeBufferPointer<Float>) {
        let count = values.count / 4
        guard count > 0, let base = values.baseAddress else { return }
        withContext { _ in copengl_glUniform4fv(location, GLsizei(count), base) }
    }

    package func uniform4fv(_ location: Int32, _ values: [Float]) {
        values.withUnsafeBufferPointer { uniform4fv(location, $0) }
    }

    package func uniform1iv(_ location: Int32, _ values: UnsafeBufferPointer<Int32>) {
        guard !values.isEmpty, let base = values.baseAddress else { return }
        withContext { _ in copengl_glUniform1iv(location, GLsizei(values.count), base) }
    }

    package func uniform1iv(_ location: Int32, _ values: [Int32]) {
        values.withUnsafeBufferPointer { uniform1iv(location, $0) }
    }

    package func uniform2iv(_ location: Int32, _ values: UnsafeBufferPointer<Int32>) {
        let count = values.count / 2
        guard count > 0, let base = values.baseAddress else { return }
        withContext { _ in copengl_glUniform2iv(location, GLsizei(count), base) }
    }

    package func uniform2iv(_ location: Int32, _ values: [Int32]) {
        values.withUnsafeBufferPointer { uniform2iv(location, $0) }
    }

    package func uniform3iv(_ location: Int32, _ values: UnsafeBufferPointer<Int32>) {
        let count = values.count / 3
        guard count > 0, let base = values.baseAddress else { return }
        withContext { _ in copengl_glUniform3iv(location, GLsizei(count), base) }
    }

    package func uniform3iv(_ location: Int32, _ values: [Int32]) {
        values.withUnsafeBufferPointer { uniform3iv(location, $0) }
    }

    package func uniform4iv(_ location: Int32, _ values: UnsafeBufferPointer<Int32>) {
        let count = values.count / 4
        guard count > 0, let base = values.baseAddress else { return }
        withContext { _ in copengl_glUniform4iv(location, GLsizei(count), base) }
    }

    package func uniform4iv(_ location: Int32, _ values: [Int32]) {
        values.withUnsafeBufferPointer { uniform4iv(location, $0) }
    }

    package func uniform1uiv(_ location: Int32, _ values: UnsafeBufferPointer<UInt32>) {
        guard !values.isEmpty, let base = values.baseAddress else { return }
        withContext { _ in copengl_glUniform1uiv(location, GLsizei(values.count), base) }
    }

    package func uniform1uiv(_ location: Int32, _ values: [UInt32]) {
        values.withUnsafeBufferPointer { uniform1uiv(location, $0) }
    }

    package func uniform2uiv(_ location: Int32, _ values: UnsafeBufferPointer<UInt32>) {
        let count = values.count / 2
        guard count > 0, let base = values.baseAddress else { return }
        withContext { _ in copengl_glUniform2uiv(location, GLsizei(count), base) }
    }

    package func uniform2uiv(_ location: Int32, _ values: [UInt32]) {
        values.withUnsafeBufferPointer { uniform2uiv(location, $0) }
    }

    package func uniform3uiv(_ location: Int32, _ values: UnsafeBufferPointer<UInt32>) {
        let count = values.count / 3
        guard count > 0, let base = values.baseAddress else { return }
        withContext { _ in copengl_glUniform3uiv(location, GLsizei(count), base) }
    }

    package func uniform3uiv(_ location: Int32, _ values: [UInt32]) {
        values.withUnsafeBufferPointer { uniform3uiv(location, $0) }
    }

    package func uniform4uiv(_ location: Int32, _ values: UnsafeBufferPointer<UInt32>) {
        let count = values.count / 4
        guard count > 0, let base = values.baseAddress else { return }
        withContext { _ in copengl_glUniform4uiv(location, GLsizei(count), base) }
    }

    package func uniform4uiv(_ location: Int32, _ values: [UInt32]) {
        values.withUnsafeBufferPointer { uniform4uiv(location, $0) }
    }

    package func uniformMatrix2fv(
        _ location: Int32,
        transpose: Bool,
        values: UnsafeBufferPointer<Float>
    ) {
        let count = values.count / 4
        guard count > 0, let base = values.baseAddress else { return }
        withContext { _ in
            copengl_glUniformMatrix2fv(
                location,
                GLsizei(count),
                transpose ? GLboolean(GL_TRUE) : GLboolean(GL_FALSE),
                base
            )
        }
    }

    package func uniformMatrix2fv(_ location: Int32, transpose: Bool, values: [Float]) {
        values.withUnsafeBufferPointer { uniformMatrix2fv(location, transpose: transpose, values: $0) }
    }

    package func uniformMatrix3fv(
        _ location: Int32,
        transpose: Bool,
        values: UnsafeBufferPointer<Float>
    ) {
        let count = values.count / 9
        guard count > 0, let base = values.baseAddress else { return }
        withContext { _ in
            copengl_glUniformMatrix3fv(
                location,
                GLsizei(count),
                transpose ? GLboolean(GL_TRUE) : GLboolean(GL_FALSE),
                base
            )
        }
    }

    package func uniformMatrix3fv(_ location: Int32, transpose: Bool, values: [Float]) {
        values.withUnsafeBufferPointer { uniformMatrix3fv(location, transpose: transpose, values: $0) }
    }

    package func uniformMatrix4fv(
        _ location: Int32,
        transpose: Bool,
        values: UnsafeBufferPointer<Float>
    ) {
        let count = values.count / 16
        guard count > 0, let base = values.baseAddress else { return }
        withContext { _ in
            copengl_glUniformMatrix4fv(
                location,
                GLsizei(count),
                transpose ? GLboolean(GL_TRUE) : GLboolean(GL_FALSE),
                base
            )
        }
    }

    package func uniformMatrix4fv(_ location: Int32, transpose: Bool, values: [Float]) {
        values.withUnsafeBufferPointer { uniformMatrix4fv(location, transpose: transpose, values: $0) }
    }

    package func uniformMatrix2x3fv(
        _ location: Int32,
        transpose: Bool,
        values: UnsafeBufferPointer<Float>
    ) {
        let count = values.count / 6
        guard count > 0, let base = values.baseAddress else { return }
        withContext { _ in
            copengl_glUniformMatrix2x3fv(
                location,
                GLsizei(count),
                transpose ? GLboolean(GL_TRUE) : GLboolean(GL_FALSE),
                base
            )
        }
    }

    package func uniformMatrix2x3fv(_ location: Int32, transpose: Bool, values: [Float]) {
        values.withUnsafeBufferPointer { uniformMatrix2x3fv(location, transpose: transpose, values: $0) }
    }

    package func uniformMatrix3x2fv(
        _ location: Int32,
        transpose: Bool,
        values: UnsafeBufferPointer<Float>
    ) {
        let count = values.count / 6
        guard count > 0, let base = values.baseAddress else { return }
        withContext { _ in
            copengl_glUniformMatrix3x2fv(
                location,
                GLsizei(count),
                transpose ? GLboolean(GL_TRUE) : GLboolean(GL_FALSE),
                base
            )
        }
    }

    package func uniformMatrix3x2fv(_ location: Int32, transpose: Bool, values: [Float]) {
        values.withUnsafeBufferPointer { uniformMatrix3x2fv(location, transpose: transpose, values: $0) }
    }

    package func uniformMatrix2x4fv(
        _ location: Int32,
        transpose: Bool,
        values: UnsafeBufferPointer<Float>
    ) {
        let count = values.count / 8
        guard count > 0, let base = values.baseAddress else { return }
        withContext { _ in
            copengl_glUniformMatrix2x4fv(
                location,
                GLsizei(count),
                transpose ? GLboolean(GL_TRUE) : GLboolean(GL_FALSE),
                base
            )
        }
    }

    package func uniformMatrix2x4fv(_ location: Int32, transpose: Bool, values: [Float]) {
        values.withUnsafeBufferPointer { uniformMatrix2x4fv(location, transpose: transpose, values: $0) }
    }

    package func uniformMatrix4x2fv(
        _ location: Int32,
        transpose: Bool,
        values: UnsafeBufferPointer<Float>
    ) {
        let count = values.count / 8
        guard count > 0, let base = values.baseAddress else { return }
        withContext { _ in
            copengl_glUniformMatrix4x2fv(
                location,
                GLsizei(count),
                transpose ? GLboolean(GL_TRUE) : GLboolean(GL_FALSE),
                base
            )
        }
    }

    package func uniformMatrix4x2fv(_ location: Int32, transpose: Bool, values: [Float]) {
        values.withUnsafeBufferPointer { uniformMatrix4x2fv(location, transpose: transpose, values: $0) }
    }

    package func uniformMatrix3x4fv(
        _ location: Int32,
        transpose: Bool,
        values: UnsafeBufferPointer<Float>
    ) {
        let count = values.count / 12
        guard count > 0, let base = values.baseAddress else { return }
        withContext { _ in
            copengl_glUniformMatrix3x4fv(
                location,
                GLsizei(count),
                transpose ? GLboolean(GL_TRUE) : GLboolean(GL_FALSE),
                base
            )
        }
    }

    package func uniformMatrix3x4fv(_ location: Int32, transpose: Bool, values: [Float]) {
        values.withUnsafeBufferPointer { uniformMatrix3x4fv(location, transpose: transpose, values: $0) }
    }

    package func uniformMatrix4x3fv(
        _ location: Int32,
        transpose: Bool,
        values: UnsafeBufferPointer<Float>
    ) {
        let count = values.count / 12
        guard count > 0, let base = values.baseAddress else { return }
        withContext { _ in
            copengl_glUniformMatrix4x3fv(
                location,
                GLsizei(count),
                transpose ? GLboolean(GL_TRUE) : GLboolean(GL_FALSE),
                base
            )
        }
    }

    package func uniformMatrix4x3fv(_ location: Int32, transpose: Bool, values: [Float]) {
        values.withUnsafeBufferPointer { uniformMatrix4x3fv(location, transpose: transpose, values: $0) }
    }

    // MARK: - Buffers & Vertex Arrays

    package func createBuffer() -> UInt32 {
        withContext { _ in
            var id: GLuint = 0
            copengl_glGenBuffers(1, &id)
            return id
        } ?? 0
    }

    package func deleteBuffer(_ buffer: UInt32) {
        guard buffer != 0 else { return }
        withContext { state in
            if state.drawingBuffer.boundPixelPackBuffer == buffer {
                state.drawingBuffer.boundPixelPackBuffer = 0
            }
            var id = buffer
            copengl_glDeleteBuffers(1, &id)
        }
    }

    package func isBuffer(_ buffer: UInt32) -> Bool {
        withContext { _ in copengl_glIsBuffer(buffer) != 0 } ?? false
    }

    package func bindBuffer(_ target: UInt32, _ buffer: UInt32) {
        withContext { state in
            if target == UInt32(GL_PIXEL_PACK_BUFFER) {
                state.drawingBuffer.boundPixelPackBuffer = buffer
            }
            copengl_glBindBuffer(GLenum(target), buffer)
        }
    }

    package func bindBufferBase(_ target: UInt32, index: UInt32, buffer: UInt32) {
        withContext { state in
            if target == UInt32(GL_PIXEL_PACK_BUFFER) {
                state.drawingBuffer.boundPixelPackBuffer = buffer
            }
            copengl_glBindBufferBase(GLenum(target), index, buffer)
        }
    }

    package func bindBufferRange(_ target: UInt32, index: UInt32, buffer: UInt32, offset: Int, size: Int) {
        withContext { state in
            if target == UInt32(GL_PIXEL_PACK_BUFFER) {
                state.drawingBuffer.boundPixelPackBuffer = buffer
            }
            copengl_glBindBufferRange(
                GLenum(target),
                index,
                buffer,
                GLintptr(offset),
                GLsizeiptr(size)
            )
        }
    }

    package func bufferData(_ target: UInt32, size: Int, usage: UInt32) {
        guard size >= 0 else { return }
        withContext { _ in
            if size == 0 {
                copengl_glBufferData(GLenum(target), 0, nil, GLenum(usage))
            } else {
                // Zero-initialize buffer storage per WebGL specification.
                let zeros = Data(count: size)
                zeros.withUnsafeBytes { raw in
                    copengl_glBufferData(GLenum(target), GLsizeiptr(size), raw.baseAddress, GLenum(usage))
                }
            }
        }
    }

    package func bufferData(_ target: UInt32, data: UnsafeRawBufferPointer, usage: UInt32) {
        withContext { _ in
            copengl_glBufferData(
                GLenum(target),
                GLsizeiptr(data.count),
                data.baseAddress,
                GLenum(usage)
            )
        }
    }

    package func bufferData(_ target: UInt32, data: Data, usage: UInt32) {
        data.withUnsafeBytes { raw in
            bufferData(target, data: raw, usage: usage)
        }
    }

    package func bufferSubData(_ target: UInt32, offset: Int, data: UnsafeRawBufferPointer) {
        guard !data.isEmpty, let base = data.baseAddress else { return }
        withContext { _ in
            copengl_glBufferSubData(GLenum(target), GLintptr(offset), GLsizeiptr(data.count), base)
        }
    }

    package func bufferSubData(_ target: UInt32, offset: Int, data: Data) {
        data.withUnsafeBytes { raw in
            bufferSubData(target, offset: offset, data: raw)
        }
    }

    package func copyBufferSubData(
        readTarget: UInt32,
        writeTarget: UInt32,
        readOffset: Int,
        writeOffset: Int,
        size: Int
    ) {
        withContext { _ in
            copengl_glCopyBufferSubData(
                GLenum(readTarget),
                GLenum(writeTarget),
                GLintptr(readOffset),
                GLintptr(writeOffset),
                GLsizeiptr(size)
            )
        }
    }

    package func getBufferSubData(
        _ target: UInt32,
        offset: Int,
        into destination: UnsafeMutableRawBufferPointer
    ) {
        guard !destination.isEmpty, let base = destination.baseAddress else { return }
        withContext { _ in
            copengl_glGetBufferSubData(
                GLenum(target),
                GLintptr(offset),
                GLsizeiptr(destination.count),
                base
            )
        }
    }

    package func getBufferSubData(_ target: UInt32, offset: Int, size: Int) -> Data {
        guard size > 0 else { return Data() }
        var data = Data(count: size)
        data.withUnsafeMutableBytes { raw in
            getBufferSubData(target, offset: offset, into: raw)
        }
        return data
    }

    package func getBufferParameter(_ target: UInt32, pname: UInt32) -> Int64 {
        withContext { _ in
            var value: GLint64 = 0
            copengl_glGetBufferParameteri64v(GLenum(target), GLenum(pname), &value)
            return value
        } ?? 0
    }

    package func createVertexArray() -> UInt32 {
        withContext { _ in
            var id: GLuint = 0
            copengl_glGenVertexArrays(1, &id)
            return id
        } ?? 0
    }

    package func deleteVertexArray(_ array: UInt32) {
        guard array != 0 else { return }
        withContext { state in
            guard array != state.defaultVAO else { return }
            if state.boundVertexArray == array {
                state.boundVertexArray = 0
                copengl_glBindVertexArray(state.defaultVAO)
            }
            var id = array
            copengl_glDeleteVertexArrays(1, &id)
        }
    }

    package func isVertexArray(_ array: UInt32) -> Bool {
        withContext { state in
            guard array != 0, array != state.defaultVAO else { return false }
            return copengl_glIsVertexArray(array) != 0
        } ?? false
    }

    package func bindVertexArray(_ array: UInt32) {
        withContext { state in
            state.boundVertexArray = array
            copengl_glBindVertexArray(array == 0 ? state.defaultVAO : array)
        }
    }

    package func enableVertexAttribArray(_ index: UInt32) {
        withContext { _ in copengl_glEnableVertexAttribArray(index) }
    }

    package func disableVertexAttribArray(_ index: UInt32) {
        withContext { _ in copengl_glDisableVertexAttribArray(index) }
    }

    package func vertexAttribPointer(
        index: UInt32,
        size: Int32,
        type: UInt32,
        normalized: Bool,
        stride: Int32,
        offset: Int
    ) {
        guard offset >= 0 else { return }
        withContext { _ in
            copengl_glVertexAttribPointer(
                index,
                size,
                Self.remapPixelType(type),
                normalized ? GLboolean(GL_TRUE) : GLboolean(GL_FALSE),
                stride,
                UInt(offset)
            )
        }
    }

    package func vertexAttribIPointer(
        index: UInt32,
        size: Int32,
        type: UInt32,
        stride: Int32,
        offset: Int
    ) {
        guard offset >= 0 else { return }
        withContext { _ in
            copengl_glVertexAttribIPointer(index, size, GLenum(type), stride, UInt(offset))
        }
    }

    package func vertexAttribDivisor(index: UInt32, divisor: UInt32) {
        withContext { _ in copengl_glVertexAttribDivisor(index, divisor) }
    }

    package func vertexAttrib1f(_ index: UInt32, _ x: Float) {
        withContext { _ in copengl_glVertexAttrib1f(index, x) }
    }

    package func vertexAttrib2f(_ index: UInt32, _ x: Float, _ y: Float) {
        withContext { _ in copengl_glVertexAttrib2f(index, x, y) }
    }

    package func vertexAttrib3f(_ index: UInt32, _ x: Float, _ y: Float, _ z: Float) {
        withContext { _ in copengl_glVertexAttrib3f(index, x, y, z) }
    }

    package func vertexAttrib4f(_ index: UInt32, _ x: Float, _ y: Float, _ z: Float, _ w: Float) {
        withContext { _ in copengl_glVertexAttrib4f(index, x, y, z, w) }
    }

    package func vertexAttribI4i(_ index: UInt32, _ x: Int32, _ y: Int32, _ z: Int32, _ w: Int32) {
        withContext { _ in copengl_glVertexAttribI4i(index, x, y, z, w) }
    }

    package func vertexAttribI4ui(_ index: UInt32, _ x: UInt32, _ y: UInt32, _ z: UInt32, _ w: UInt32) {
        withContext { _ in copengl_glVertexAttribI4ui(index, x, y, z, w) }
    }

    package func getVertexAttribInt(index: UInt32, pname: UInt32) -> Int32 {
        withContext { _ in
            var value: GLint = 0
            copengl_glGetVertexAttribiv(index, GLenum(pname), &value)
            return value
        } ?? 0
    }

    package func getVertexAttribFloats(index: UInt32, pname: UInt32) -> [Float] {
        withContext { _ in
            var values: [GLfloat] = [0, 0, 0, 0]
            copengl_glGetVertexAttribfv(index, GLenum(pname), &values)
            return values
        } ?? [0, 0, 0, 0]
    }

    package func getVertexAttribOffset(index: UInt32) -> Int {
        withContext { _ in
            Int(bitPattern: copengl_glGetVertexAttribOffset(index))
        } ?? 0
    }

    // MARK: - Textures & Samplers

    package func createTexture() -> UInt32 {
        withContext { _ in
            var id: GLuint = 0
            copengl_glGenTextures(1, &id)
            return id
        } ?? 0
    }

    package func deleteTexture(_ texture: UInt32) {
        guard texture != 0 else { return }
        withContext { _ in
            var id = texture
            copengl_glDeleteTextures(1, &id)
        }
    }

    package func isTexture(_ texture: UInt32) -> Bool {
        withContext { _ in copengl_glIsTexture(texture) != 0 } ?? false
    }

    package func activeTexture(_ texture: UInt32) {
        withContext { _ in copengl_glActiveTexture(GLenum(texture)) }
    }

    package func bindTexture(_ target: UInt32, _ texture: UInt32) {
        withContext { _ in copengl_glBindTexture(GLenum(target), texture) }
    }

    package func texImage2D(
        target: UInt32,
        level: Int32,
        internalFormat: UInt32,
        width: Int32,
        height: Int32,
        border: Int32,
        format: UInt32,
        type: UInt32,
        data: UnsafeRawBufferPointer?
    ) {
        withContext { _ in
            let remapped = Self.remapTextureFormat(
                internalFormat: internalFormat,
                format: format,
                type: type
            )
            copengl_glTexImage2D(
                GLenum(target),
                level,
                remapped.internalFormat,
                width,
                height,
                border,
                remapped.format,
                remapped.type,
                data?.baseAddress
            )
            Self.applyTextureSwizzle(target: target, swizzle: remapped.swizzle)
        }
    }

    package func texImage2DPBO(
        target: UInt32,
        level: Int32,
        internalFormat: UInt32,
        width: Int32,
        height: Int32,
        border: Int32,
        format: UInt32,
        type: UInt32,
        offset: Int
    ) {
        withContext { _ in
            let remapped = Self.remapTextureFormat(
                internalFormat: internalFormat,
                format: format,
                type: type
            )
            copengl_glTexImage2D(
                GLenum(target),
                level,
                remapped.internalFormat,
                width,
                height,
                border,
                remapped.format,
                remapped.type,
                UnsafeRawPointer(bitPattern: offset)
            )
            Self.applyTextureSwizzle(target: target, swizzle: remapped.swizzle)
        }
    }

    package func texSubImage2D(
        target: UInt32,
        level: Int32,
        xoffset: Int32,
        yoffset: Int32,
        width: Int32,
        height: Int32,
        format: UInt32,
        type: UInt32,
        data: UnsafeRawBufferPointer?
    ) {
        withContext { _ in
            copengl_glTexSubImage2D(
                GLenum(target),
                level,
                xoffset,
                yoffset,
                width,
                height,
                Self.remapPixelFormat(format),
                Self.remapPixelType(type),
                data?.baseAddress
            )
        }
    }

    package func texSubImage2DPBO(
        target: UInt32,
        level: Int32,
        xoffset: Int32,
        yoffset: Int32,
        width: Int32,
        height: Int32,
        format: UInt32,
        type: UInt32,
        offset: Int
    ) {
        withContext { _ in
            copengl_glTexSubImage2D(
                GLenum(target),
                level,
                xoffset,
                yoffset,
                width,
                height,
                Self.remapPixelFormat(format),
                Self.remapPixelType(type),
                UnsafeRawPointer(bitPattern: offset)
            )
        }
    }

    package func texImage3D(
        target: UInt32,
        level: Int32,
        internalFormat: UInt32,
        width: Int32,
        height: Int32,
        depth: Int32,
        border: Int32,
        format: UInt32,
        type: UInt32,
        data: UnsafeRawBufferPointer?
    ) {
        withContext { _ in
            let remapped = Self.remapTextureFormat(
                internalFormat: internalFormat,
                format: format,
                type: type
            )
            copengl_glTexImage3D(
                GLenum(target),
                level,
                remapped.internalFormat,
                width,
                height,
                depth,
                border,
                remapped.format,
                remapped.type,
                data?.baseAddress
            )
            Self.applyTextureSwizzle(target: target, swizzle: remapped.swizzle)
        }
    }

    package func texImage3DPBO(
        target: UInt32,
        level: Int32,
        internalFormat: UInt32,
        width: Int32,
        height: Int32,
        depth: Int32,
        border: Int32,
        format: UInt32,
        type: UInt32,
        offset: Int
    ) {
        withContext { _ in
            let remapped = Self.remapTextureFormat(
                internalFormat: internalFormat,
                format: format,
                type: type
            )
            copengl_glTexImage3D(
                GLenum(target),
                level,
                remapped.internalFormat,
                width,
                height,
                depth,
                border,
                remapped.format,
                remapped.type,
                UnsafeRawPointer(bitPattern: offset)
            )
            Self.applyTextureSwizzle(target: target, swizzle: remapped.swizzle)
        }
    }

    package func texSubImage3D(
        target: UInt32,
        level: Int32,
        xoffset: Int32,
        yoffset: Int32,
        zoffset: Int32,
        width: Int32,
        height: Int32,
        depth: Int32,
        format: UInt32,
        type: UInt32,
        data: UnsafeRawBufferPointer?
    ) {
        withContext { _ in
            copengl_glTexSubImage3D(
                GLenum(target),
                level,
                xoffset,
                yoffset,
                zoffset,
                width,
                height,
                depth,
                Self.remapPixelFormat(format),
                Self.remapPixelType(type),
                data?.baseAddress
            )
        }
    }

    package func texSubImage3DPBO(
        target: UInt32,
        level: Int32,
        xoffset: Int32,
        yoffset: Int32,
        zoffset: Int32,
        width: Int32,
        height: Int32,
        depth: Int32,
        format: UInt32,
        type: UInt32,
        offset: Int
    ) {
        withContext { _ in
            copengl_glTexSubImage3D(
                GLenum(target),
                level,
                xoffset,
                yoffset,
                zoffset,
                width,
                height,
                depth,
                Self.remapPixelFormat(format),
                Self.remapPixelType(type),
                UnsafeRawPointer(bitPattern: offset)
            )
        }
    }

    package func texStorage2D(
        target: UInt32,
        levels: Int32,
        internalFormat: UInt32,
        width: Int32,
        height: Int32
    ) {
        withContext { state in
            guard levels > 0, width > 0, height > 0 else { return }
            let mappedInternal = Self.remapRenderbufferInternalFormat(internalFormat)
            if state.supportsTextureStorage {
                copengl_glTexStorage2D(GLenum(target), levels, mappedInternal, width, height)
                Self.applyTextureSwizzle(target: target, swizzle: nil)
                return
            }

            // Fallback for OpenGL 4.1 drivers without GL_ARB_texture_storage.
            let (baseFormat, baseType) = Self.baseFormatAndType(forSizedInternalFormat: mappedInternal)
            var prevUnpackBuffer: GLint = 0
            copengl_glGetIntegerv(GLenum(GL_PIXEL_UNPACK_BUFFER_BINDING), &prevUnpackBuffer)
            if prevUnpackBuffer != 0 { copengl_glBindBuffer(GLenum(GL_PIXEL_UNPACK_BUFFER), 0) }
            defer {
                if prevUnpackBuffer != 0 {
                    copengl_glBindBuffer(GLenum(GL_PIXEL_UNPACK_BUFFER), GLuint(prevUnpackBuffer))
                }
            }

            var w = width
            var h = height
            for level in 0..<levels {
                if target == UInt32(GL_TEXTURE_CUBE_MAP) {
                    for face in UInt32(
                        GL_TEXTURE_CUBE_MAP_POSITIVE_X
                    )...UInt32(
                        GL_TEXTURE_CUBE_MAP_NEGATIVE_Z
                    ) {
                        copengl_glTexImage2D(
                            GLenum(face),
                            level,
                            GLint(bitPattern: mappedInternal),
                            w,
                            h,
                            0,
                            baseFormat,
                            baseType,
                            nil
                        )
                    }
                } else {
                    copengl_glTexImage2D(
                        GLenum(target),
                        level,
                        GLint(bitPattern: mappedInternal),
                        w,
                        h,
                        0,
                        baseFormat,
                        baseType,
                        nil
                    )
                }
                w = max(1, w >> 1)
                h = max(1, h >> 1)
            }
            copengl_glTexParameteri(GLenum(target), GLenum(GL_TEXTURE_BASE_LEVEL), 0)
            copengl_glTexParameteri(GLenum(target), GLenum(GL_TEXTURE_MAX_LEVEL), levels - 1)
            Self.applyTextureSwizzle(target: target, swizzle: nil)
        }
    }

    package func texStorage3D(
        target: UInt32,
        levels: Int32,
        internalFormat: UInt32,
        width: Int32,
        height: Int32,
        depth: Int32
    ) {
        withContext { state in
            guard levels > 0, width > 0, height > 0, depth > 0 else { return }
            let mappedInternal = Self.remapRenderbufferInternalFormat(internalFormat)
            if state.supportsTextureStorage {
                copengl_glTexStorage3D(GLenum(target), levels, mappedInternal, width, height, depth)
                Self.applyTextureSwizzle(target: target, swizzle: nil)
                return
            }

            let (baseFormat, baseType) = Self.baseFormatAndType(forSizedInternalFormat: mappedInternal)
            var prevUnpackBuffer: GLint = 0
            copengl_glGetIntegerv(GLenum(GL_PIXEL_UNPACK_BUFFER_BINDING), &prevUnpackBuffer)
            if prevUnpackBuffer != 0 { copengl_glBindBuffer(GLenum(GL_PIXEL_UNPACK_BUFFER), 0) }
            defer {
                if prevUnpackBuffer != 0 {
                    copengl_glBindBuffer(GLenum(GL_PIXEL_UNPACK_BUFFER), GLuint(prevUnpackBuffer))
                }
            }

            let shrinkDepth = target == UInt32(GL_TEXTURE_3D)
            var w = width
            var h = height
            var d = depth
            for level in 0..<levels {
                copengl_glTexImage3D(
                    GLenum(target),
                    level,
                    GLint(bitPattern: mappedInternal),
                    w,
                    h,
                    d,
                    0,
                    baseFormat,
                    baseType,
                    nil
                )
                w = max(1, w >> 1)
                h = max(1, h >> 1)
                if shrinkDepth { d = max(1, d >> 1) }
            }
            copengl_glTexParameteri(GLenum(target), GLenum(GL_TEXTURE_BASE_LEVEL), 0)
            copengl_glTexParameteri(GLenum(target), GLenum(GL_TEXTURE_MAX_LEVEL), levels - 1)
            Self.applyTextureSwizzle(target: target, swizzle: nil)
        }
    }

    package func copyTexImage2D(
        target: UInt32,
        level: Int32,
        internalFormat: UInt32,
        x: Int32,
        y: Int32,
        width: Int32,
        height: Int32,
        border: Int32
    ) {
        withContext { state in
            guard prepareDefaultFramebufferForRead(state) else { return }
            let remapped = Self.remapTextureFormat(
                internalFormat: internalFormat,
                format: internalFormat,
                type: UInt32(GL_UNSIGNED_BYTE)
            )
            copengl_glCopyTexImage2D(
                GLenum(target),
                level,
                GLenum(bitPattern: remapped.internalFormat),
                x,
                y,
                width,
                height,
                border
            )
            Self.applyTextureSwizzle(target: target, swizzle: remapped.swizzle)
        }
    }

    package func copyTexSubImage2D(
        target: UInt32,
        level: Int32,
        xoffset: Int32,
        yoffset: Int32,
        x: Int32,
        y: Int32,
        width: Int32,
        height: Int32
    ) {
        withContext { state in
            guard prepareDefaultFramebufferForRead(state) else { return }
            copengl_glCopyTexSubImage2D(GLenum(target), level, xoffset, yoffset, x, y, width, height)
        }
    }

    package func copyTexSubImage3D(
        target: UInt32,
        level: Int32,
        xoffset: Int32,
        yoffset: Int32,
        zoffset: Int32,
        x: Int32,
        y: Int32,
        width: Int32,
        height: Int32
    ) {
        withContext { state in
            guard prepareDefaultFramebufferForRead(state) else { return }
            copengl_glCopyTexSubImage3D(
                GLenum(target),
                level,
                xoffset,
                yoffset,
                zoffset,
                x,
                y,
                width,
                height
            )
        }
    }

    package func compressedTexImage2D(
        target: UInt32,
        level: Int32,
        internalFormat: UInt32,
        width: Int32,
        height: Int32,
        border: Int32,
        data: UnsafeRawBufferPointer
    ) {
        withContext { _ in
            copengl_glCompressedTexImage2D(
                GLenum(target),
                level,
                GLenum(internalFormat),
                width,
                height,
                border,
                GLsizei(data.count),
                data.baseAddress
            )
        }
    }

    package func compressedTexImage2DPBO(
        target: UInt32,
        level: Int32,
        internalFormat: UInt32,
        width: Int32,
        height: Int32,
        border: Int32,
        imageSize: Int32,
        offset: Int
    ) {
        withContext { _ in
            copengl_glCompressedTexImage2D(
                GLenum(target),
                level,
                GLenum(internalFormat),
                width,
                height,
                border,
                imageSize,
                UnsafeRawPointer(bitPattern: offset)
            )
        }
    }

    package func compressedTexSubImage2D(
        target: UInt32,
        level: Int32,
        xoffset: Int32,
        yoffset: Int32,
        width: Int32,
        height: Int32,
        format: UInt32,
        data: UnsafeRawBufferPointer
    ) {
        withContext { _ in
            copengl_glCompressedTexSubImage2D(
                GLenum(target),
                level,
                xoffset,
                yoffset,
                width,
                height,
                GLenum(format),
                GLsizei(data.count),
                data.baseAddress
            )
        }
    }

    package func compressedTexSubImage2DPBO(
        target: UInt32,
        level: Int32,
        xoffset: Int32,
        yoffset: Int32,
        width: Int32,
        height: Int32,
        format: UInt32,
        imageSize: Int32,
        offset: Int
    ) {
        withContext { _ in
            copengl_glCompressedTexSubImage2D(
                GLenum(target),
                level,
                xoffset,
                yoffset,
                width,
                height,
                GLenum(format),
                imageSize,
                UnsafeRawPointer(bitPattern: offset)
            )
        }
    }

    package func compressedTexImage3D(
        target: UInt32,
        level: Int32,
        internalFormat: UInt32,
        width: Int32,
        height: Int32,
        depth: Int32,
        border: Int32,
        data: UnsafeRawBufferPointer
    ) {
        withContext { _ in
            copengl_glCompressedTexImage3D(
                GLenum(target),
                level,
                GLenum(internalFormat),
                width,
                height,
                depth,
                border,
                GLsizei(data.count),
                data.baseAddress
            )
        }
    }

    package func compressedTexSubImage3D(
        target: UInt32,
        level: Int32,
        xoffset: Int32,
        yoffset: Int32,
        zoffset: Int32,
        width: Int32,
        height: Int32,
        depth: Int32,
        format: UInt32,
        data: UnsafeRawBufferPointer
    ) {
        withContext { _ in
            copengl_glCompressedTexSubImage3D(
                GLenum(target),
                level,
                xoffset,
                yoffset,
                zoffset,
                width,
                height,
                depth,
                GLenum(format),
                GLsizei(data.count),
                data.baseAddress
            )
        }
    }

    package func generateMipmap(_ target: UInt32) {
        withContext { _ in copengl_glGenerateMipmap(GLenum(target)) }
    }

    package func texParameteri(_ target: UInt32, pname: UInt32, param: Int32) {
        withContext { _ in copengl_glTexParameteri(GLenum(target), GLenum(pname), param) }
    }

    package func texParameterf(_ target: UInt32, pname: UInt32, param: Float) {
        withContext { _ in copengl_glTexParameterf(GLenum(target), GLenum(pname), param) }
    }

    package func getTexParameterInt(_ target: UInt32, pname: UInt32) -> Int32 {
        withContext { _ in
            var value: GLint = 0
            copengl_glGetTexParameteriv(GLenum(target), GLenum(pname), &value)
            return value
        } ?? 0
    }

    package func getTexParameterFloat(_ target: UInt32, pname: UInt32) -> Float {
        withContext { _ in
            var value: GLfloat = 0
            copengl_glGetTexParameterfv(GLenum(target), GLenum(pname), &value)
            return value
        } ?? 0
    }

    package func createSampler() -> UInt32 {
        withContext { _ in
            var id: GLuint = 0
            copengl_glGenSamplers(1, &id)
            return id
        } ?? 0
    }

    package func deleteSampler(_ sampler: UInt32) {
        guard sampler != 0 else { return }
        withContext { _ in
            var id = sampler
            copengl_glDeleteSamplers(1, &id)
        }
    }

    package func isSampler(_ sampler: UInt32) -> Bool {
        withContext { _ in copengl_glIsSampler(sampler) != 0 } ?? false
    }

    package func bindSampler(unit: UInt32, sampler: UInt32) {
        withContext { _ in copengl_glBindSampler(unit, sampler) }
    }

    package func samplerParameteri(_ sampler: UInt32, pname: UInt32, param: Int32) {
        withContext { _ in copengl_glSamplerParameteri(sampler, GLenum(pname), param) }
    }

    package func samplerParameterf(_ sampler: UInt32, pname: UInt32, param: Float) {
        withContext { _ in copengl_glSamplerParameterf(sampler, GLenum(pname), param) }
    }

    package func getSamplerParameterInt(_ sampler: UInt32, pname: UInt32) -> Int32 {
        withContext { _ in
            var value: GLint = 0
            copengl_glGetSamplerParameteriv(sampler, GLenum(pname), &value)
            return value
        } ?? 0
    }

    package func getSamplerParameterFloat(_ sampler: UInt32, pname: UInt32) -> Float {
        withContext { _ in
            var value: GLfloat = 0
            copengl_glGetSamplerParameterfv(sampler, GLenum(pname), &value)
            return value
        } ?? 0
    }

    // MARK: - Framebuffers & Renderbuffers

    package func createFramebuffer() -> UInt32 {
        withContext { _ in
            var id: GLuint = 0
            copengl_glGenFramebuffers(1, &id)
            return id
        } ?? 0
    }

    package func deleteFramebuffer(_ framebuffer: UInt32) {
        guard framebuffer != 0 else { return }
        withContext { state in
            guard !state.drawingBuffer.isInternalFramebuffer(framebuffer) else { return }
            if state.boundDrawFramebuffer == framebuffer {
                state.boundDrawFramebuffer = 0
                copengl_glBindFramebuffer(GLenum(GL_DRAW_FRAMEBUFFER), state.drawingBuffer.drawFramebuffer)
                applyEffectiveColorMask(state)
            }
            if state.boundReadFramebuffer == framebuffer {
                state.boundReadFramebuffer = 0
                copengl_glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), state.drawingBuffer.readFramebuffer)
            }
            var id = framebuffer
            copengl_glDeleteFramebuffers(1, &id)
        }
    }

    package func isFramebuffer(_ framebuffer: UInt32) -> Bool {
        withContext { state in
            guard framebuffer != 0, !state.drawingBuffer.isInternalFramebuffer(framebuffer) else {
                return false
            }
            return copengl_glIsFramebuffer(framebuffer) != 0
        } ?? false
    }

    package func bindFramebuffer(_ target: UInt32, _ framebuffer: UInt32) {
        withContext { state in
            switch target {
            case UInt32(GL_FRAMEBUFFER):
                state.boundDrawFramebuffer = framebuffer
                state.boundReadFramebuffer = framebuffer
                if framebuffer == 0 {
                    copengl_glBindFramebuffer(
                        GLenum(GL_DRAW_FRAMEBUFFER),
                        state.drawingBuffer.drawFramebuffer
                    )
                    copengl_glBindFramebuffer(
                        GLenum(GL_READ_FRAMEBUFFER),
                        state.drawingBuffer.readFramebuffer
                    )
                } else {
                    copengl_glBindFramebuffer(GLenum(GL_FRAMEBUFFER), framebuffer)
                }
                applyEffectiveColorMask(state)
            case UInt32(GL_DRAW_FRAMEBUFFER):
                state.boundDrawFramebuffer = framebuffer
                let glFBO = framebuffer == 0 ? state.drawingBuffer.drawFramebuffer : framebuffer
                copengl_glBindFramebuffer(GLenum(GL_DRAW_FRAMEBUFFER), glFBO)
                applyEffectiveColorMask(state)
            case UInt32(GL_READ_FRAMEBUFFER):
                state.boundReadFramebuffer = framebuffer
                let glFBO = framebuffer == 0 ? state.drawingBuffer.readFramebuffer : framebuffer
                copengl_glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), glFBO)
            default:
                copengl_glBindFramebuffer(GLenum(target), framebuffer)
            }
        }
    }

    package func framebufferTexture2D(
        target: UInt32,
        attachment: UInt32,
        texTarget: UInt32,
        texture: UInt32,
        level: Int32
    ) {
        withContext { _ in
            copengl_glFramebufferTexture2D(
                GLenum(target),
                GLenum(attachment),
                GLenum(texTarget),
                texture,
                level
            )
        }
    }

    package func framebufferTextureLayer(
        target: UInt32,
        attachment: UInt32,
        texture: UInt32,
        level: Int32,
        layer: Int32
    ) {
        withContext { _ in
            copengl_glFramebufferTextureLayer(GLenum(target), GLenum(attachment), texture, level, layer)
        }
    }

    package func framebufferRenderbuffer(
        target: UInt32,
        attachment: UInt32,
        renderbufferTarget: UInt32,
        renderbuffer: UInt32
    ) {
        withContext { _ in
            copengl_glFramebufferRenderbuffer(
                GLenum(target),
                GLenum(attachment),
                GLenum(renderbufferTarget),
                renderbuffer
            )
        }
    }

    package func checkFramebufferStatus(_ target: UInt32) -> UInt32 {
        withContext { state in
            let isDefault: Bool
            switch target {
            case UInt32(GL_READ_FRAMEBUFFER):
                isDefault = state.boundReadFramebuffer == 0
            case UInt32(GL_FRAMEBUFFER), UInt32(GL_DRAW_FRAMEBUFFER):
                isDefault = state.boundDrawFramebuffer == 0
            default:
                isDefault = false
            }
            if isDefault && state.drawingBuffer.isZeroSized {
                return UInt32(GL_FRAMEBUFFER_COMPLETE)
            }
            return copengl_glCheckFramebufferStatus(GLenum(target))
        } ?? 0
    }

    package func drawBuffers(_ buffers: [UInt32]) {
        withContext { state in
            let isDefault = state.boundDrawFramebuffer == 0
            var mapped: [GLenum] = buffers.map { buf in
                if isDefault && buf == UInt32(GL_BACK) {
                    return GLenum(GL_COLOR_ATTACHMENT0)
                }
                return GLenum(buf)
            }
            if mapped.isEmpty {
                var none = GLenum(GL_NONE)
                copengl_glDrawBuffers(0, &none)
            } else {
                copengl_glDrawBuffers(GLsizei(mapped.count), &mapped)
            }
        }
    }

    package func readBuffer(_ src: UInt32) {
        withContext { state in
            let mapped =
                (state.boundReadFramebuffer == 0 && src == UInt32(GL_BACK))
                ? GLenum(GL_COLOR_ATTACHMENT0)
                : GLenum(src)
            if state.boundReadFramebuffer == 0 {
                state.drawingBuffer.defaultReadBuffer = mapped
            }
            copengl_glReadBuffer(mapped)
        }
    }

    package func blitFramebuffer(
        srcX0: Int32,
        srcY0: Int32,
        srcX1: Int32,
        srcY1: Int32,
        dstX0: Int32,
        dstY0: Int32,
        dstX1: Int32,
        dstY1: Int32,
        mask: UInt32,
        filter: UInt32
    ) {
        withContext { state in
            guard prepareDefaultFramebufferForRead(state) else { return }
            guard prepareDefaultFramebufferForWrite(state) else { return }
            copengl_glBlitFramebuffer(
                srcX0,
                srcY0,
                srcX1,
                srcY1,
                dstX0,
                dstY0,
                dstX1,
                dstY1,
                GLbitfield(mask),
                GLenum(filter)
            )
            markDefaultFramebufferMutated(state)
        }
    }

    package func invalidateFramebuffer(_ target: UInt32, attachments: [UInt32]) {
        // Advisory optimization absent from OpenGL 4.1 Core; no-op is spec-compliant.
    }

    package func invalidateSubFramebuffer(
        _ target: UInt32,
        attachments: [UInt32],
        x: Int32,
        y: Int32,
        width: Int32,
        height: Int32
    ) {
        // Advisory optimization absent from OpenGL 4.1 Core; no-op is spec-compliant.
    }

    package func createRenderbuffer() -> UInt32 {
        withContext { _ in
            var id: GLuint = 0
            copengl_glGenRenderbuffers(1, &id)
            return id
        } ?? 0
    }

    package func deleteRenderbuffer(_ renderbuffer: UInt32) {
        guard renderbuffer != 0 else { return }
        withContext { state in
            guard !state.drawingBuffer.isInternalRenderbuffer(renderbuffer) else { return }
            var id = renderbuffer
            copengl_glDeleteRenderbuffers(1, &id)
        }
    }

    package func isRenderbuffer(_ renderbuffer: UInt32) -> Bool {
        withContext { state in
            guard renderbuffer != 0, !state.drawingBuffer.isInternalRenderbuffer(renderbuffer) else {
                return false
            }
            return copengl_glIsRenderbuffer(renderbuffer) != 0
        } ?? false
    }

    package func bindRenderbuffer(_ target: UInt32, _ renderbuffer: UInt32) {
        withContext { _ in copengl_glBindRenderbuffer(GLenum(target), renderbuffer) }
    }

    package func renderbufferStorage(
        target: UInt32,
        internalFormat: UInt32,
        width: Int32,
        height: Int32
    ) {
        withContext { _ in
            let mapped = Self.remapRenderbufferInternalFormat(internalFormat)
            copengl_glRenderbufferStorage(GLenum(target), mapped, width, height)
        }
    }

    package func renderbufferStorageMultisample(
        target: UInt32,
        samples: Int32,
        internalFormat: UInt32,
        width: Int32,
        height: Int32
    ) {
        withContext { _ in
            let mapped = Self.remapRenderbufferInternalFormat(internalFormat)
            copengl_glRenderbufferStorageMultisample(GLenum(target), samples, mapped, width, height)
        }
    }

    package func getRenderbufferParameter(_ target: UInt32, pname: UInt32) -> Int32 {
        withContext { _ in
            var value: GLint = 0
            copengl_glGetRenderbufferParameteriv(GLenum(target), GLenum(pname), &value)
            return value
        } ?? 0
    }

    package func getFramebufferAttachmentParameter(
        target: UInt32,
        attachment: UInt32,
        pname: UInt32
    ) -> Int32 {
        withContext { state in
            let isDefault: Bool
            switch target {
            case UInt32(GL_READ_FRAMEBUFFER):
                isDefault = state.boundReadFramebuffer == 0
            case UInt32(GL_FRAMEBUFFER), UInt32(GL_DRAW_FRAMEBUFFER):
                isDefault = state.boundDrawFramebuffer == 0
            default:
                isDefault = false
            }

            if isDefault {
                guard !state.drawingBuffer.isZeroSized else { return 0 }
                let mappedAttachment: GLenum
                switch attachment {
                case UInt32(GL_BACK): mappedAttachment = GLenum(GL_COLOR_ATTACHMENT0)
                case Self.glDepth: mappedAttachment = GLenum(GL_DEPTH_ATTACHMENT)
                case Self.glStencil: mappedAttachment = GLenum(GL_STENCIL_ATTACHMENT)
                default: mappedAttachment = GLenum(attachment)
                }
                var value: GLint = 0
                copengl_glGetFramebufferAttachmentParameteriv(
                    GLenum(GL_DRAW_FRAMEBUFFER),
                    mappedAttachment,
                    GLenum(pname),
                    &value
                )
                return value
            }

            var value: GLint = 0
            copengl_glGetFramebufferAttachmentParameteriv(
                GLenum(target),
                GLenum(attachment),
                GLenum(pname),
                &value
            )
            return value
        } ?? 0
    }

    // MARK: - Draw, Clear & State

    package func clear(_ mask: UInt32) {
        withContext { state in
            guard prepareDefaultFramebufferForWrite(state) else { return }
            copengl_glClear(GLbitfield(mask))
            markDefaultFramebufferMutated(state)
        }
    }

    package func clearColor(red: Float, green: Float, blue: Float, alpha: Float) {
        withContext { _ in copengl_glClearColor(red, green, blue, alpha) }
    }

    package func clearDepth(_ depth: Float) {
        withContext { _ in copengl_glClearDepth(GLdouble(depth)) }
    }

    package func clearStencil(_ stencil: Int32) {
        withContext { _ in copengl_glClearStencil(stencil) }
    }

    package func clearBufferfv(_ buffer: UInt32, drawBuffer: Int32, values: UnsafeBufferPointer<Float>) {
        guard !values.isEmpty, let base = values.baseAddress else { return }
        withContext { state in
            guard prepareDefaultFramebufferForWrite(state) else { return }
            copengl_glClearBufferfv(GLenum(buffer), drawBuffer, base)
            markDefaultFramebufferMutated(state)
        }
    }

    package func clearBufferfv(_ buffer: UInt32, drawBuffer: Int32, values: [Float]) {
        values.withUnsafeBufferPointer { clearBufferfv(buffer, drawBuffer: drawBuffer, values: $0) }
    }

    package func clearBufferiv(_ buffer: UInt32, drawBuffer: Int32, values: UnsafeBufferPointer<Int32>) {
        guard !values.isEmpty, let base = values.baseAddress else { return }
        withContext { state in
            guard prepareDefaultFramebufferForWrite(state) else { return }
            copengl_glClearBufferiv(GLenum(buffer), drawBuffer, base)
            markDefaultFramebufferMutated(state)
        }
    }

    package func clearBufferiv(_ buffer: UInt32, drawBuffer: Int32, values: [Int32]) {
        values.withUnsafeBufferPointer { clearBufferiv(buffer, drawBuffer: drawBuffer, values: $0) }
    }

    package func clearBufferuiv(_ buffer: UInt32, drawBuffer: Int32, values: UnsafeBufferPointer<UInt32>) {
        guard !values.isEmpty, let base = values.baseAddress else { return }
        withContext { state in
            guard prepareDefaultFramebufferForWrite(state) else { return }
            copengl_glClearBufferuiv(GLenum(buffer), drawBuffer, base)
            markDefaultFramebufferMutated(state)
        }
    }

    package func clearBufferuiv(_ buffer: UInt32, drawBuffer: Int32, values: [UInt32]) {
        values.withUnsafeBufferPointer { clearBufferuiv(buffer, drawBuffer: drawBuffer, values: $0) }
    }

    package func clearBufferfi(_ buffer: UInt32, drawBuffer: Int32, depth: Float, stencil: Int32) {
        withContext { state in
            guard prepareDefaultFramebufferForWrite(state) else { return }
            copengl_glClearBufferfi(GLenum(buffer), drawBuffer, depth, stencil)
            markDefaultFramebufferMutated(state)
        }
    }

    package func drawArrays(mode: UInt32, first: Int32, count: Int32) {
        withContext { state in
            guard prepareDefaultFramebufferForWrite(state) else { return }
            copengl_glDrawArrays(GLenum(mode), first, count)
            markDefaultFramebufferMutated(state)
        }
    }

    package func drawElements(mode: UInt32, count: Int32, type: UInt32, offset: Int) {
        guard offset >= 0 else { return }
        withContext { state in
            guard prepareDefaultFramebufferForWrite(state) else { return }
            configurePrimitiveRestart(for: type)
            copengl_glDrawElements(GLenum(mode), count, GLenum(type), UInt(offset))
            markDefaultFramebufferMutated(state)
        }
    }

    package func drawArraysInstanced(mode: UInt32, first: Int32, count: Int32, instanceCount: Int32) {
        withContext { state in
            guard prepareDefaultFramebufferForWrite(state) else { return }
            copengl_glDrawArraysInstanced(GLenum(mode), first, count, instanceCount)
            markDefaultFramebufferMutated(state)
        }
    }

    package func drawElementsInstanced(
        mode: UInt32,
        count: Int32,
        type: UInt32,
        offset: Int,
        instanceCount: Int32
    ) {
        guard offset >= 0 else { return }
        withContext { state in
            guard prepareDefaultFramebufferForWrite(state) else { return }
            configurePrimitiveRestart(for: type)
            copengl_glDrawElementsInstanced(
                GLenum(mode),
                count,
                GLenum(type),
                UInt(offset),
                instanceCount
            )
            markDefaultFramebufferMutated(state)
        }
    }

    package func drawRangeElements(
        mode: UInt32,
        start: UInt32,
        end: UInt32,
        count: Int32,
        type: UInt32,
        offset: Int
    ) {
        guard offset >= 0 else { return }
        withContext { state in
            guard prepareDefaultFramebufferForWrite(state) else { return }
            configurePrimitiveRestart(for: type)
            copengl_glDrawRangeElements(
                GLenum(mode),
                start,
                end,
                count,
                GLenum(type),
                UInt(offset)
            )
            markDefaultFramebufferMutated(state)
        }
    }

    package func viewport(x: Int32, y: Int32, width: Int32, height: Int32) {
        withContext { _ in copengl_glViewport(x, y, width, height) }
    }

    package func scissor(x: Int32, y: Int32, width: Int32, height: Int32) {
        withContext { _ in copengl_glScissor(x, y, width, height) }
    }

    package func enable(_ cap: UInt32) {
        withContext { _ in copengl_glEnable(GLenum(cap)) }
    }

    package func disable(_ cap: UInt32) {
        withContext { _ in copengl_glDisable(GLenum(cap)) }
    }

    package func isEnabled(_ cap: UInt32) -> Bool {
        withContext { _ in copengl_glIsEnabled(GLenum(cap)) != 0 } ?? false
    }

    package func blendFunc(sfactor: UInt32, dfactor: UInt32) {
        withContext { _ in copengl_glBlendFunc(GLenum(sfactor), GLenum(dfactor)) }
    }

    package func blendFuncSeparate(srcRGB: UInt32, dstRGB: UInt32, srcAlpha: UInt32, dstAlpha: UInt32) {
        withContext { _ in
            copengl_glBlendFuncSeparate(
                GLenum(srcRGB),
                GLenum(dstRGB),
                GLenum(srcAlpha),
                GLenum(dstAlpha)
            )
        }
    }

    package func blendEquation(_ mode: UInt32) {
        withContext { _ in copengl_glBlendEquation(GLenum(mode)) }
    }

    package func blendEquationSeparate(modeRGB: UInt32, modeAlpha: UInt32) {
        withContext { _ in copengl_glBlendEquationSeparate(GLenum(modeRGB), GLenum(modeAlpha)) }
    }

    package func blendColor(red: Float, green: Float, blue: Float, alpha: Float) {
        withContext { _ in copengl_glBlendColor(red, green, blue, alpha) }
    }

    package func depthFunc(_ fn: UInt32) {
        withContext { _ in copengl_glDepthFunc(GLenum(fn)) }
    }

    package func depthMask(_ flag: Bool) {
        withContext { _ in copengl_glDepthMask(flag ? GLboolean(GL_TRUE) : GLboolean(GL_FALSE)) }
    }

    package func depthRange(near: Float, far: Float) {
        withContext { _ in copengl_glDepthRange(GLdouble(near), GLdouble(far)) }
    }

    package func stencilFunc(_ fn: UInt32, ref: Int32, mask: UInt32) {
        withContext { _ in copengl_glStencilFunc(GLenum(fn), ref, mask) }
    }

    package func stencilFuncSeparate(face: UInt32, fn: UInt32, ref: Int32, mask: UInt32) {
        withContext { _ in copengl_glStencilFuncSeparate(GLenum(face), GLenum(fn), ref, mask) }
    }

    package func stencilMask(_ mask: UInt32) {
        withContext { _ in copengl_glStencilMask(mask) }
    }

    package func stencilMaskSeparate(face: UInt32, mask: UInt32) {
        withContext { _ in copengl_glStencilMaskSeparate(GLenum(face), mask) }
    }

    package func stencilOp(fail: UInt32, zfail: UInt32, zpass: UInt32) {
        withContext { _ in copengl_glStencilOp(GLenum(fail), GLenum(zfail), GLenum(zpass)) }
    }

    package func stencilOpSeparate(face: UInt32, fail: UInt32, zfail: UInt32, zpass: UInt32) {
        withContext { _ in
            copengl_glStencilOpSeparate(GLenum(face), GLenum(fail), GLenum(zfail), GLenum(zpass))
        }
    }

    package func colorMask(red: Bool, green: Bool, blue: Bool, alpha: Bool) {
        withContext { state in
            state.userColorMask = (red, green, blue, alpha)
            applyEffectiveColorMask(state)
        }
    }

    package func cullFace(_ mode: UInt32) {
        withContext { _ in copengl_glCullFace(GLenum(mode)) }
    }

    package func frontFace(_ mode: UInt32) {
        withContext { _ in copengl_glFrontFace(GLenum(mode)) }
    }

    package func lineWidth(_ width: Float) {
        withContext { _ in copengl_glLineWidth(width) }
    }

    package func polygonOffset(factor: Float, units: Float) {
        withContext { _ in copengl_glPolygonOffset(factor, units) }
    }

    package func sampleCoverage(value: Float, invert: Bool) {
        withContext { _ in
            copengl_glSampleCoverage(value, invert ? GLboolean(GL_TRUE) : GLboolean(GL_FALSE))
        }
    }

    package func hint(target: UInt32, mode: UInt32) {
        withContext { _ in copengl_glHint(GLenum(target), GLenum(mode)) }
    }

    package func pixelStorei(pname: UInt32, param: Int32) {
        switch pname {
        case Self.glUnpackFlipYWebGL,
            Self.glUnpackPremultiplyAlphaWebGL,
            Self.glUnpackColorspaceConversionWebGL:
            // Handled in the WebGL image-upload layer, not in GL 4.1 Core.
            return
        default:
            withContext { state in
                switch pname {
                case UInt32(GL_PACK_ALIGNMENT):
                    if param == 1 || param == 2 || param == 4 || param == 8 {
                        state.drawingBuffer.packAlignment = param
                    }
                case UInt32(GL_PACK_ROW_LENGTH):
                    if param >= 0 { state.drawingBuffer.packRowLength = param }
                case UInt32(GL_PACK_SKIP_PIXELS):
                    if param >= 0 { state.drawingBuffer.packSkipPixels = param }
                case UInt32(GL_PACK_SKIP_ROWS):
                    if param >= 0 { state.drawingBuffer.packSkipRows = param }
                default:
                    break
                }
                copengl_glPixelStorei(GLenum(pname), param)
            }
        }
    }

    package func flush() {
        withContext { _ in copengl_glFlush() }
    }

    package func finish() {
        withContext { _ in copengl_glFinish() }
    }

    package func readPixels(
        x: Int32,
        y: Int32,
        width: Int32,
        height: Int32,
        format: UInt32,
        type: UInt32,
        into destination: UnsafeMutableRawBufferPointer
    ) {
        guard width > 0, height > 0 else { return }
        withContext { state in
            guard prepareDefaultFramebufferForRead(state) else { return }
            copengl_glReadPixels(
                x,
                y,
                width,
                height,
                GLenum(format),
                Self.remapPixelType(type),
                destination.baseAddress
            )
        }
    }

    package func readPixelsPBO(
        x: Int32,
        y: Int32,
        width: Int32,
        height: Int32,
        format: UInt32,
        type: UInt32,
        offset: Int
    ) {
        guard width > 0, height > 0 else { return }
        withContext { state in
            guard prepareDefaultFramebufferForRead(state) else { return }
            copengl_glReadPixels(
                x,
                y,
                width,
                height,
                GLenum(format),
                Self.remapPixelType(type),
                UnsafeMutableRawPointer(bitPattern: offset)
            )
        }
    }

    // MARK: - Queries, Sync & Transform Feedback

    package func createQuery() -> UInt32 {
        withContext { _ in
            var id: GLuint = 0
            copengl_glGenQueries(1, &id)
            return id
        } ?? 0
    }

    package func deleteQuery(_ query: UInt32) {
        guard query != 0 else { return }
        withContext { _ in
            var id = query
            copengl_glDeleteQueries(1, &id)
        }
    }

    package func isQuery(_ query: UInt32) -> Bool {
        withContext { _ in copengl_glIsQuery(query) != 0 } ?? false
    }

    package func beginQuery(target: UInt32, query: UInt32) {
        withContext { _ in copengl_glBeginQuery(GLenum(target), query) }
    }

    package func endQuery(target: UInt32) {
        withContext { _ in copengl_glEndQuery(GLenum(target)) }
    }

    package func getQuery(target: UInt32, pname: UInt32) -> Int32 {
        withContext { _ in
            var value: GLint = 0
            copengl_glGetQueryiv(GLenum(target), GLenum(pname), &value)
            return value
        } ?? 0
    }

    package func getQueryParameter(_ query: UInt32, pname: UInt32) -> UInt32 {
        withContext { _ in
            var value: GLuint = 0
            copengl_glGetQueryObjectuiv(query, GLenum(pname), &value)
            return value
        } ?? 0
    }

    package func fenceSync(condition: UInt32, flags: UInt32) -> UInt64 {
        withContext { state in
            guard let sync = copengl_glFenceSync(GLenum(condition), GLbitfield(flags)) else {
                return 0
            }
            let handle = state.nextSyncHandle
            state.nextSyncHandle &+= 1
            if state.nextSyncHandle == 0 { state.nextSyncHandle = 1 }
            state.syncObjects[handle] = sync
            return handle
        } ?? 0
    }

    package func deleteSync(_ handle: UInt64) {
        guard handle != 0 else { return }
        withContext { state in
            guard let sync = state.syncObjects.removeValue(forKey: handle) else { return }
            copengl_glDeleteSync(sync)
        }
    }

    package func isSync(_ handle: UInt64) -> Bool {
        guard handle != 0 else { return false }
        return withContext { state in
            guard let sync = state.syncObjects[handle] else { return false }
            return copengl_glIsSync(sync) != 0
        } ?? false
    }

    package func clientWaitSync(_ handle: UInt64, flags: UInt32, timeout: UInt64) -> UInt32 {
        withContext { state in
            guard let sync = state.syncObjects[handle] else { return UInt32(GL_WAIT_FAILED) }
            return copengl_glClientWaitSync(sync, GLbitfield(flags), timeout)
        } ?? UInt32(GL_WAIT_FAILED)
    }

    package func waitSync(_ handle: UInt64, flags: UInt32, timeout: UInt64) {
        withContext { state in
            guard let sync = state.syncObjects[handle] else { return }
            copengl_glWaitSync(sync, GLbitfield(flags), timeout)
        }
    }

    package func getSyncParameter(_ handle: UInt64, pname: UInt32) -> Int32 {
        withContext { state in
            guard let sync = state.syncObjects[handle] else { return 0 }
            var value: GLint = 0
            copengl_glGetSynciv(sync, GLenum(pname), 1, nil, &value)
            return value
        } ?? 0
    }

    package func createTransformFeedback() -> UInt32 {
        withContext { _ in
            var id: GLuint = 0
            copengl_glGenTransformFeedbacks(1, &id)
            return id
        } ?? 0
    }

    package func deleteTransformFeedback(_ transformFeedback: UInt32) {
        guard transformFeedback != 0 else { return }
        withContext { _ in
            var id = transformFeedback
            copengl_glDeleteTransformFeedbacks(1, &id)
        }
    }

    package func isTransformFeedback(_ transformFeedback: UInt32) -> Bool {
        withContext { _ in copengl_glIsTransformFeedback(transformFeedback) != 0 } ?? false
    }

    package func bindTransformFeedback(target: UInt32, transformFeedback: UInt32) {
        withContext { _ in copengl_glBindTransformFeedback(GLenum(target), transformFeedback) }
    }

    package func beginTransformFeedback(primitiveMode: UInt32) {
        withContext { _ in copengl_glBeginTransformFeedback(GLenum(primitiveMode)) }
    }

    package func endTransformFeedback() {
        withContext { _ in copengl_glEndTransformFeedback() }
    }

    package func pauseTransformFeedback() {
        withContext { _ in copengl_glPauseTransformFeedback() }
    }

    package func resumeTransformFeedback() {
        withContext { _ in copengl_glResumeTransformFeedback() }
    }

    // MARK: - Capabilities & State Queries

    package func getError() -> UInt32 {
        withContext { _ in copengl_glGetError() } ?? UInt32(GL_NO_ERROR)
    }

    package func getInteger(_ pname: UInt32) -> Int32 {
        withContext { state in
            switch pname {
            case UInt32(GL_FRAMEBUFFER_BINDING), UInt32(GL_DRAW_FRAMEBUFFER_BINDING):
                return Int32(bitPattern: state.boundDrawFramebuffer)
            case UInt32(GL_READ_FRAMEBUFFER_BINDING):
                return Int32(bitPattern: state.boundReadFramebuffer)
            case UInt32(GL_VERTEX_ARRAY_BINDING):
                return Int32(bitPattern: state.boundVertexArray)
            case Self.glRedBits:
                return framebufferAttachmentBitDepth(
                    state,
                    defaultValue: 8,
                    attachment: GLenum(GL_COLOR_ATTACHMENT0),
                    pname: GLenum(GL_FRAMEBUFFER_ATTACHMENT_RED_SIZE)
                )
            case Self.glGreenBits:
                return framebufferAttachmentBitDepth(
                    state,
                    defaultValue: 8,
                    attachment: GLenum(GL_COLOR_ATTACHMENT0),
                    pname: GLenum(GL_FRAMEBUFFER_ATTACHMENT_GREEN_SIZE)
                )
            case Self.glBlueBits:
                return framebufferAttachmentBitDepth(
                    state,
                    defaultValue: 8,
                    attachment: GLenum(GL_COLOR_ATTACHMENT0),
                    pname: GLenum(GL_FRAMEBUFFER_ATTACHMENT_BLUE_SIZE)
                )
            case Self.glAlphaBits:
                return framebufferAttachmentBitDepth(
                    state,
                    defaultValue: attributes.alpha ? 8 : 0,
                    attachment: GLenum(GL_COLOR_ATTACHMENT0),
                    pname: GLenum(GL_FRAMEBUFFER_ATTACHMENT_ALPHA_SIZE)
                )
            case Self.glDepthBits:
                return framebufferAttachmentBitDepth(
                    state,
                    defaultValue: attributes.depth ? 24 : 0,
                    attachment: GLenum(GL_DEPTH_ATTACHMENT),
                    pname: GLenum(GL_FRAMEBUFFER_ATTACHMENT_DEPTH_SIZE)
                )
            case Self.glStencilBits:
                return framebufferAttachmentBitDepth(
                    state,
                    defaultValue: attributes.stencil ? 8 : 0,
                    attachment: GLenum(GL_STENCIL_ATTACHMENT),
                    pname: GLenum(GL_FRAMEBUFFER_ATTACHMENT_STENCIL_SIZE)
                )
            case UInt32(GL_SAMPLES):
                if state.boundDrawFramebuffer == 0 {
                    return Int32(state.drawingBuffer.sampleCount)
                }
            case UInt32(GL_SAMPLE_BUFFERS):
                if state.boundDrawFramebuffer == 0 {
                    return state.drawingBuffer.isMultisampled ? 1 : 0
                }
            default:
                break
            }
            var value: GLint = 0
            copengl_glGetIntegerv(GLenum(pname), &value)
            return value
        } ?? 0
    }

    package func getIntegers(_ pname: UInt32, count: Int) -> [Int32] {
        guard count > 0 else { return [] }
        return withContext { state in
            if count == 1 {
                switch pname {
                case UInt32(GL_FRAMEBUFFER_BINDING), UInt32(GL_DRAW_FRAMEBUFFER_BINDING):
                    return [Int32(bitPattern: state.boundDrawFramebuffer)]
                case UInt32(GL_READ_FRAMEBUFFER_BINDING):
                    return [Int32(bitPattern: state.boundReadFramebuffer)]
                case UInt32(GL_VERTEX_ARRAY_BINDING):
                    return [Int32(bitPattern: state.boundVertexArray)]
                default:
                    break
                }
            }
            var values = [GLint](repeating: 0, count: count)
            copengl_glGetIntegerv(GLenum(pname), &values)
            return values
        } ?? [Int32](repeating: 0, count: count)
    }

    package func getInteger64(_ pname: UInt32) -> Int64 {
        withContext { _ in
            var value: GLint64 = 0
            copengl_glGetInteger64v(GLenum(pname), &value)
            return value
        } ?? 0
    }

    package func getIndexedInteger(_ pname: UInt32, index: UInt32) -> Int32 {
        withContext { _ in
            var value: GLint = 0
            copengl_glGetIntegeri_v(GLenum(pname), index, &value)
            return value
        } ?? 0
    }

    package func getIndexedInteger64(_ pname: UInt32, index: UInt32) -> Int64 {
        withContext { _ in
            var value: GLint64 = 0
            copengl_glGetInteger64i_v(GLenum(pname), index, &value)
            return value
        } ?? 0
    }

    package func getFloat(_ pname: UInt32) -> Float {
        withContext { _ in
            var value: GLfloat = 0
            copengl_glGetFloatv(GLenum(pname), &value)
            return value
        } ?? 0
    }

    package func getFloats(_ pname: UInt32, count: Int) -> [Float] {
        guard count > 0 else { return [] }
        return withContext { _ in
            var values = [GLfloat](repeating: 0, count: count)
            copengl_glGetFloatv(GLenum(pname), &values)
            return values
        } ?? [Float](repeating: 0, count: count)
    }

    package func getBoolean(_ pname: UInt32) -> Bool {
        withContext { _ in
            var value: GLboolean = 0
            copengl_glGetBooleanv(GLenum(pname), &value)
            return value != 0
        } ?? false
    }

    package func getBooleans(_ pname: UInt32, count: Int) -> [Bool] {
        guard count > 0 else { return [] }
        return withContext { state in
            if pname == UInt32(GL_COLOR_WRITEMASK), count >= 4 {
                var result = [
                    state.userColorMask.red,
                    state.userColorMask.green,
                    state.userColorMask.blue,
                    state.userColorMask.alpha,
                ]
                if count > 4 {
                    result.append(contentsOf: repeatElement(false, count: count - 4))
                }
                return result
            }
            var values = [GLboolean](repeating: 0, count: count)
            copengl_glGetBooleanv(GLenum(pname), &values)
            return values.map { $0 != 0 }
        } ?? [Bool](repeating: false, count: count)
    }

    package func getString(_ name: UInt32) -> String? {
        withContext { _ in
            guard let ptr = copengl_glGetString(GLenum(name)) else { return nil }
            return String(cString: ptr)
        } ?? nil
    }

    package func getSupportedGLExtensions() -> Set<String> {
        mutex.withLock { $0.supportedGLExtensions }
    }

    package func getShaderPrecisionFormat(
        shaderType: UInt32,
        precisionType: UInt32
    ) -> WebGLShaderPrecisionFormat {
        guard shaderType == UInt32(GL_VERTEX_SHADER) || shaderType == UInt32(GL_FRAGMENT_SHADER) else {
            return WebGLShaderPrecisionFormat(rangeMin: 0, rangeMax: 0, precision: 0)
        }
        switch precisionType {
        case Self.glLowFloat, Self.glMediumFloat, Self.glHighFloat:
            return WebGLShaderPrecisionFormat(rangeMin: 127, rangeMax: 127, precision: 23)
        case Self.glLowInt, Self.glMediumInt, Self.glHighInt:
            return WebGLShaderPrecisionFormat(rangeMin: 31, rangeMax: 30, precision: 0)
        default:
            return WebGLShaderPrecisionFormat(rangeMin: 0, rangeMax: 0, precision: 0)
        }
    }
}
