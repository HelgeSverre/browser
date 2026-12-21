import COpenGL
import CoreGraphics
import Foundation

/// Creation attributes for a WebGL / WebGL2 rendering context drawing buffer.
package struct WebGLAttributes: Sendable, Equatable {
    package var alpha: Bool
    package var depth: Bool
    package var stencil: Bool
    package var antialias: Bool
    package var premultipliedAlpha: Bool
    package var preserveDrawingBuffer: Bool
    package var failIfMajorPerformanceCaveat: Bool
    package var desynchronized: Bool
    package var powerPreference: String

    package init(
        alpha: Bool = true,
        depth: Bool = true,
        stencil: Bool = false,
        antialias: Bool = true,
        premultipliedAlpha: Bool = true,
        preserveDrawingBuffer: Bool = false,
        failIfMajorPerformanceCaveat: Bool = false,
        desynchronized: Bool = false,
        powerPreference: String = "default"
    ) {
        self.alpha = alpha
        self.depth = depth
        self.stencil = stencil
        self.antialias = antialias
        self.premultipliedAlpha = premultipliedAlpha
        self.preserveDrawingBuffer = preserveDrawingBuffer
        self.failIfMajorPerformanceCaveat = failIfMajorPerformanceCaveat
        self.desynchronized = desynchronized
        self.powerPreference = powerPreference
    }
}

/// Active attribute, uniform, or transform feedback varying metadata.
package struct WebGLActiveInfo: Sendable, Equatable {
    package let name: String
    package let size: Int32
    package let type: UInt32

    package init(name: String, size: Int32, type: UInt32) {
        self.name = name
        self.size = size
        self.type = type
    }
}

/// Shader numeric precision range and significand bits.
package struct WebGLShaderPrecisionFormat: Sendable, Equatable {
    package let rangeMin: Int32
    package let rangeMax: Int32
    package let precision: Int32

    package init(rangeMin: Int32, rangeMax: Int32, precision: Int32) {
        self.rangeMin = rangeMin
        self.rangeMax = rangeMax
        self.precision = precision
    }
}

/// Offscreen OpenGL 4.1 Core drawing buffer backing a WebGL / WebGL2 context.
/// All methods require the owning `WebGLBackend`'s lock to be held and its CGL context to be current.
internal final class WebGLDrawingBuffer {
    static let maximumDimension = 16_384

    private static let cgBitmapInfo = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    )

    let attributes: WebGLAttributes
    private(set) var width: Int = 0
    private(set) var height: Int = 0
    private(set) var sampleCount: GLsizei = 0

    private(set) var resolveFramebuffer: GLuint = 0
    private(set) var colorRenderbuffer: GLuint = 0
    private(set) var depthStencilRenderbuffer: GLuint = 0

    private(set) var multisampleFramebuffer: GLuint = 0
    private(set) var multisampleColorRenderbuffer: GLuint = 0
    private(set) var multisampleDepthStencilRenderbuffer: GLuint = 0

    var needsResolve: Bool = false
    var needsClearBeforeUse: Bool = false
    var cachedSnapshot: CGImage?
    private var readbackBuffer: [UInt8] = []

    // Tracked GL pack and default read-buffer state owned by the backend context.
    var packAlignment: GLint = 4
    var packRowLength: GLint = 0
    var packSkipPixels: GLint = 0
    var packSkipRows: GLint = 0
    var boundPixelPackBuffer: GLuint = 0
    var defaultReadBuffer: GLenum = GLenum(GL_COLOR_ATTACHMENT0)

    var isZeroSized: Bool { width == 0 || height == 0 }
    var isMultisampled: Bool { multisampleFramebuffer != 0 }
    var drawFramebuffer: GLuint { isMultisampled ? multisampleFramebuffer : resolveFramebuffer }
    var readFramebuffer: GLuint { resolveFramebuffer }

    init(attributes: WebGLAttributes) {
        self.attributes = attributes
    }

    func isInternalFramebuffer(_ id: GLuint) -> Bool {
        guard id != 0 else { return false }
        return id == resolveFramebuffer || id == multisampleFramebuffer
    }

    func isInternalRenderbuffer(_ id: GLuint) -> Bool {
        guard id != 0 else { return false }
        return id == colorRenderbuffer
            || id == depthStencilRenderbuffer
            || id == multisampleColorRenderbuffer
            || id == multisampleDepthStencilRenderbuffer
    }

    /// Reallocates offscreen FBO and renderbuffer attachments for the given size.
    /// Zero or negative dimensions release attachments cleanly with no GL errors.
    func allocate(width requestedWidth: Int, height requestedHeight: Int) {
        destroy()

        guard requestedWidth > 0, requestedHeight > 0 else {
            self.width = 0
            self.height = 0
            self.sampleCount = 0
            self.needsResolve = false
            self.needsClearBeforeUse = false
            self.cachedSnapshot = nil
            return
        }

        var maxRenderbufferSize: GLint = 0
        var maxTextureSize: GLint = 0
        copengl_glGetIntegerv(GLenum(GL_MAX_RENDERBUFFER_SIZE), &maxRenderbufferSize)
        copengl_glGetIntegerv(GLenum(GL_MAX_TEXTURE_SIZE), &maxTextureSize)
        var effectiveMax = Self.maximumDimension
        if maxRenderbufferSize > 0 {
            effectiveMax = min(effectiveMax, Int(maxRenderbufferSize))
        }
        if maxTextureSize > 0 {
            effectiveMax = min(effectiveMax, Int(maxTextureSize))
        }

        let clampedWidth = min(max(1, requestedWidth), effectiveMax)
        let clampedHeight = min(max(1, requestedHeight), effectiveMax)
        self.width = clampedWidth
        self.height = clampedHeight

        var prevDrawFBO: GLint = 0
        var prevReadFBO: GLint = 0
        var prevRBO: GLint = 0
        copengl_glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &prevDrawFBO)
        copengl_glGetIntegerv(GLenum(GL_READ_FRAMEBUFFER_BINDING), &prevReadFBO)
        copengl_glGetIntegerv(GLenum(GL_RENDERBUFFER_BINDING), &prevRBO)
        defer {
            copengl_glBindRenderbuffer(GLenum(GL_RENDERBUFFER), GLuint(max(0, prevRBO)))
            copengl_glBindFramebuffer(GLenum(GL_DRAW_FRAMEBUFFER), GLuint(max(0, prevDrawFBO)))
            copengl_glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), GLuint(max(0, prevReadFBO)))
        }

        let glWidth = GLsizei(clampedWidth)
        let glHeight = GLsizei(clampedHeight)

        // Create single-sample resolve framebuffer with RGBA8 color renderbuffer.
        copengl_glGenFramebuffers(1, &resolveFramebuffer)
        copengl_glBindFramebuffer(GLenum(GL_FRAMEBUFFER), resolveFramebuffer)

        copengl_glGenRenderbuffers(1, &colorRenderbuffer)
        copengl_glBindRenderbuffer(GLenum(GL_RENDERBUFFER), colorRenderbuffer)
        copengl_glRenderbufferStorage(GLenum(GL_RENDERBUFFER), GLenum(GL_RGBA8), glWidth, glHeight)
        copengl_glFramebufferRenderbuffer(
            GLenum(GL_FRAMEBUFFER),
            GLenum(GL_COLOR_ATTACHMENT0),
            GLenum(GL_RENDERBUFFER),
            colorRenderbuffer
        )

        // Optionally set up MSAA 4x (clamped to GL_MAX_SAMPLES) draw framebuffer.
        var useMultisample = false
        if attributes.antialias {
            var maxSamples: GLint = 0
            copengl_glGetIntegerv(GLenum(GL_MAX_SAMPLES), &maxSamples)
            let desiredSamples = min(4, Int(maxSamples))
            if desiredSamples > 1 {
                copengl_glGenFramebuffers(1, &multisampleFramebuffer)
                copengl_glBindFramebuffer(GLenum(GL_FRAMEBUFFER), multisampleFramebuffer)

                copengl_glGenRenderbuffers(1, &multisampleColorRenderbuffer)
                copengl_glBindRenderbuffer(GLenum(GL_RENDERBUFFER), multisampleColorRenderbuffer)
                copengl_glRenderbufferStorageMultisample(
                    GLenum(GL_RENDERBUFFER),
                    GLsizei(desiredSamples),
                    GLenum(GL_RGBA8),
                    glWidth,
                    glHeight
                )
                copengl_glFramebufferRenderbuffer(
                    GLenum(GL_FRAMEBUFFER),
                    GLenum(GL_COLOR_ATTACHMENT0),
                    GLenum(GL_RENDERBUFFER),
                    multisampleColorRenderbuffer
                )

                attachDepthStencil(
                    width: glWidth,
                    height: glHeight,
                    samples: GLsizei(desiredSamples),
                    storage: &multisampleDepthStencilRenderbuffer
                )

                let status = copengl_glCheckFramebufferStatus(GLenum(GL_FRAMEBUFFER))
                if status == GLenum(GL_FRAMEBUFFER_COMPLETE) {
                    useMultisample = true
                    sampleCount = GLsizei(desiredSamples)
                } else {
                    // Fall back cleanly to single-sample if the renderer rejects MSAA.
                    destroyMultisampleResources()
                    // Drain any GL error generated during unsupported MSAA setup.
                    while copengl_glGetError() != GLenum(GL_NO_ERROR) {}
                }
            }
        }

        if !useMultisample {
            sampleCount = 0
            copengl_glBindFramebuffer(GLenum(GL_FRAMEBUFFER), resolveFramebuffer)
            attachDepthStencil(
                width: glWidth,
                height: glHeight,
                samples: 0,
                storage: &depthStencilRenderbuffer
            )
        }

        clearToInitialState()
        resolveIfNeeded()
        defaultReadBuffer = GLenum(GL_COLOR_ATTACHMENT0)
    }

    private func attachDepthStencil(
        width: GLsizei,
        height: GLsizei,
        samples: GLsizei,
        storage: inout GLuint
    ) {
        let format: GLenum
        let attachment: GLenum
        if attributes.depth && attributes.stencil {
            format = GLenum(GL_DEPTH24_STENCIL8)
            attachment = GLenum(GL_DEPTH_STENCIL_ATTACHMENT)
        } else if attributes.depth {
            format = GLenum(GL_DEPTH_COMPONENT24)
            attachment = GLenum(GL_DEPTH_ATTACHMENT)
        } else if attributes.stencil {
            format = GLenum(GL_STENCIL_INDEX8)
            attachment = GLenum(GL_STENCIL_ATTACHMENT)
        } else {
            return
        }

        copengl_glGenRenderbuffers(1, &storage)
        copengl_glBindRenderbuffer(GLenum(GL_RENDERBUFFER), storage)
        if samples > 0 {
            copengl_glRenderbufferStorageMultisample(GLenum(GL_RENDERBUFFER), samples, format, width, height)
        } else {
            copengl_glRenderbufferStorage(GLenum(GL_RENDERBUFFER), format, width, height)
        }
        copengl_glFramebufferRenderbuffer(
            GLenum(GL_FRAMEBUFFER),
            attachment,
            GLenum(GL_RENDERBUFFER),
            storage
        )
    }

    /// Clears the drawing buffer to its WebGL initial state (transparent or opaque black, depth 1, stencil 0)
    /// while preserving all caller-configured GL state.
    func clearToInitialState() {
        needsClearBeforeUse = false
        cachedSnapshot = nil
        guard !isZeroSized, drawFramebuffer != 0 else { return }

        var prevDrawFBO: GLint = 0
        var prevColorMask: [GLboolean] = [0, 0, 0, 0]
        var prevDepthMask: GLboolean = 0
        var prevStencilMaskFront: GLint = 0
        var prevStencilMaskBack: GLint = 0
        var prevClearColor: [GLfloat] = [0, 0, 0, 0]
        var prevClearDepth: GLdouble = 1
        var prevClearStencil: GLint = 0
        let prevScissor = copengl_glIsEnabled(GLenum(GL_SCISSOR_TEST))
        let prevDiscard = copengl_glIsEnabled(GLenum(GL_RASTERIZER_DISCARD))

        copengl_glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &prevDrawFBO)
        copengl_glGetBooleanv(GLenum(GL_COLOR_WRITEMASK), &prevColorMask)
        copengl_glGetBooleanv(GLenum(GL_DEPTH_WRITEMASK), &prevDepthMask)
        copengl_glGetIntegerv(GLenum(GL_STENCIL_WRITEMASK), &prevStencilMaskFront)
        copengl_glGetIntegerv(GLenum(GL_STENCIL_BACK_WRITEMASK), &prevStencilMaskBack)
        copengl_glGetFloatv(GLenum(GL_COLOR_CLEAR_VALUE), &prevClearColor)
        copengl_glGetDoublev(GLenum(GL_DEPTH_CLEAR_VALUE), &prevClearDepth)
        copengl_glGetIntegerv(GLenum(GL_STENCIL_CLEAR_VALUE), &prevClearStencil)

        copengl_glBindFramebuffer(GLenum(GL_DRAW_FRAMEBUFFER), drawFramebuffer)
        var prevDrawBuffer0: GLint = 0
        copengl_glGetIntegerv(GLenum(GL_DRAW_BUFFER0), &prevDrawBuffer0)
        var colorAttachment0 = GLenum(GL_COLOR_ATTACHMENT0)
        if prevDrawBuffer0 != GLint(GL_COLOR_ATTACHMENT0) {
            copengl_glDrawBuffers(1, &colorAttachment0)
        }

        if prevScissor != 0 { copengl_glDisable(GLenum(GL_SCISSOR_TEST)) }
        if prevDiscard != 0 { copengl_glDisable(GLenum(GL_RASTERIZER_DISCARD)) }
        copengl_glColorMask(GLboolean(GL_TRUE), GLboolean(GL_TRUE), GLboolean(GL_TRUE), GLboolean(GL_TRUE))
        copengl_glDepthMask(GLboolean(GL_TRUE))
        copengl_glStencilMask(0xFFFF_FFFF)
        copengl_glClearColor(0, 0, 0, attributes.alpha ? 0 : 1)
        copengl_glClearDepth(1.0)
        copengl_glClearStencil(0)

        var bits = GLbitfield(GL_COLOR_BUFFER_BIT)
        if attributes.depth { bits |= GLbitfield(GL_DEPTH_BUFFER_BIT) }
        if attributes.stencil { bits |= GLbitfield(GL_STENCIL_BUFFER_BIT) }
        copengl_glClear(bits)

        if prevDrawBuffer0 != GLint(GL_COLOR_ATTACHMENT0) {
            var restored = GLenum(prevDrawBuffer0)
            copengl_glDrawBuffers(1, &restored)
        }

        copengl_glClearColor(prevClearColor[0], prevClearColor[1], prevClearColor[2], prevClearColor[3])
        copengl_glClearDepth(prevClearDepth)
        copengl_glClearStencil(prevClearStencil)
        copengl_glColorMask(prevColorMask[0], prevColorMask[1], prevColorMask[2], prevColorMask[3])
        copengl_glDepthMask(prevDepthMask)
        copengl_glStencilMaskSeparate(GLenum(GL_FRONT), GLuint(bitPattern: prevStencilMaskFront))
        copengl_glStencilMaskSeparate(GLenum(GL_BACK), GLuint(bitPattern: prevStencilMaskBack))
        if prevScissor != 0 { copengl_glEnable(GLenum(GL_SCISSOR_TEST)) }
        if prevDiscard != 0 { copengl_glEnable(GLenum(GL_RASTERIZER_DISCARD)) }
        copengl_glBindFramebuffer(GLenum(GL_DRAW_FRAMEBUFFER), GLuint(max(0, prevDrawFBO)))

        needsResolve = isMultisampled
    }

    /// Resolves the MSAA color renderbuffer into the single-sample resolve framebuffer if dirty.
    func resolveIfNeeded() {
        guard isMultisampled, needsResolve, !isZeroSized else { return }

        var prevReadFBO: GLint = 0
        var prevDrawFBO: GLint = 0
        let prevScissor = copengl_glIsEnabled(GLenum(GL_SCISSOR_TEST))
        let prevDiscard = copengl_glIsEnabled(GLenum(GL_RASTERIZER_DISCARD))

        copengl_glGetIntegerv(GLenum(GL_READ_FRAMEBUFFER_BINDING), &prevReadFBO)
        copengl_glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &prevDrawFBO)

        if prevScissor != 0 { copengl_glDisable(GLenum(GL_SCISSOR_TEST)) }
        if prevDiscard != 0 { copengl_glDisable(GLenum(GL_RASTERIZER_DISCARD)) }

        copengl_glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), multisampleFramebuffer)
        copengl_glBindFramebuffer(GLenum(GL_DRAW_FRAMEBUFFER), resolveFramebuffer)
        copengl_glReadBuffer(GLenum(GL_COLOR_ATTACHMENT0))
        var colorAttachment0 = GLenum(GL_COLOR_ATTACHMENT0)
        copengl_glDrawBuffers(1, &colorAttachment0)

        copengl_glBlitFramebuffer(
            0,
            0,
            GLint(width),
            GLint(height),
            0,
            0,
            GLint(width),
            GLint(height),
            GLbitfield(GL_COLOR_BUFFER_BIT),
            GLenum(GL_NEAREST)
        )

        if prevScissor != 0 { copengl_glEnable(GLenum(GL_SCISSOR_TEST)) }
        if prevDiscard != 0 { copengl_glEnable(GLenum(GL_RASTERIZER_DISCARD)) }
        copengl_glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), GLuint(max(0, prevReadFBO)))
        copengl_glBindFramebuffer(GLenum(GL_DRAW_FRAMEBUFFER), GLuint(max(0, prevDrawFBO)))

        needsResolve = false
    }

    /// Reads back the resolved drawing buffer as a top-down, premultiplied sRGB `CGImage`,
    /// caching the result until the next mutating draw, clear, resize, or present.
    func snapshotCGImage(boundReadFramebuffer: GLuint = 0) -> CGImage? {
        guard !isZeroSized, resolveFramebuffer != 0 else { return nil }
        if needsClearBeforeUse {
            clearToInitialState()
        }
        if let cachedSnapshot {
            return cachedSnapshot
        }

        resolveIfNeeded()

        let needsBindReadFBO = boundReadFramebuffer != 0
        let prevReadFBO: GLuint =
            needsBindReadFBO ? boundReadFramebuffer : readFramebuffer
        let needsPackBufferUnbind = boundPixelPackBuffer != 0
        let prevPackBuffer = boundPixelPackBuffer
        // RGBA8 rows are always 4-byte aligned, so packAlignment of 1, 2, or 4 is already tight.
        let needsPackAlignment = packAlignment > 4 && (width & 1) != 0
        let prevPackAlignment = packAlignment
        let needsPackRowLength = packRowLength != 0
        let prevPackRowLength = packRowLength
        let needsPackSkipPixels = packSkipPixels != 0
        let prevPackSkipPixels = packSkipPixels
        let needsPackSkipRows = packSkipRows != 0
        let prevPackSkipRows = packSkipRows
        let needsReadBufferSwitch = defaultReadBuffer != GLenum(GL_COLOR_ATTACHMENT0)
        let prevReadBuffer = defaultReadBuffer

        if needsBindReadFBO {
            copengl_glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), resolveFramebuffer)
        }
        if needsReadBufferSwitch {
            copengl_glReadBuffer(GLenum(GL_COLOR_ATTACHMENT0))
        }
        if needsPackBufferUnbind {
            copengl_glBindBuffer(GLenum(GL_PIXEL_PACK_BUFFER), 0)
        }
        if needsPackAlignment { copengl_glPixelStorei(GLenum(GL_PACK_ALIGNMENT), 1) }
        if needsPackRowLength { copengl_glPixelStorei(GLenum(GL_PACK_ROW_LENGTH), 0) }
        if needsPackSkipPixels { copengl_glPixelStorei(GLenum(GL_PACK_SKIP_PIXELS), 0) }
        if needsPackSkipRows { copengl_glPixelStorei(GLenum(GL_PACK_SKIP_ROWS), 0) }

        let rowBytes = width * 4
        let byteCount = rowBytes * height
        if readbackBuffer.count != byteCount {
            readbackBuffer = [UInt8](repeating: 0, count: byteCount)
        }
        readbackBuffer.withUnsafeMutableBytes { buffer in
            copengl_glReadPixels(
                0,
                0,
                GLsizei(width),
                GLsizei(height),
                GLenum(GL_RGBA),
                GLenum(GL_UNSIGNED_BYTE),
                buffer.baseAddress
            )
        }

        if needsPackAlignment { copengl_glPixelStorei(GLenum(GL_PACK_ALIGNMENT), prevPackAlignment) }
        if needsPackRowLength { copengl_glPixelStorei(GLenum(GL_PACK_ROW_LENGTH), prevPackRowLength) }
        if needsPackSkipPixels { copengl_glPixelStorei(GLenum(GL_PACK_SKIP_PIXELS), prevPackSkipPixels) }
        if needsPackSkipRows { copengl_glPixelStorei(GLenum(GL_PACK_SKIP_ROWS), prevPackSkipRows) }
        if needsPackBufferUnbind {
            copengl_glBindBuffer(GLenum(GL_PIXEL_PACK_BUFFER), prevPackBuffer)
        }
        if needsReadBufferSwitch {
            copengl_glReadBuffer(prevReadBuffer)
        }
        if needsBindReadFBO {
            copengl_glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), prevReadFBO)
        }

        // Allocate a fresh uninitialized buffer owned by the CGImage's CGDataProvider so live images
        // are never mutated across frames, skipping redundant zero-fill since every byte is written.
        guard let topDownPtr = malloc(byteCount) else { return nil }
        let forceOpaque = !attributes.alpha
        let shouldPremultiply = attributes.alpha && !attributes.premultipliedAlpha
        let pixelWidth = width
        #if _endian(little)
            let opaqueAlphaMask: UInt32 = 0xFF00_0000
        #else
            let opaqueAlphaMask: UInt32 = 0x0000_00FF
        #endif

        readbackBuffer.withUnsafeBytes { srcRaw in
            guard let srcBase = srcRaw.baseAddress else { return }
            if forceOpaque {
                let dstAll = topDownPtr.bindMemory(to: UInt32.self, capacity: pixelWidth * height)
                srcRaw.withMemoryRebound(to: UInt32.self) { srcAll in
                    guard let srcPixelsBase = srcAll.baseAddress else { return }
                    for y in 0..<height {
                        let srcPixels = srcPixelsBase.advanced(by: (height - 1 - y) * pixelWidth)
                        let dstPixels = dstAll.advanced(by: y * pixelWidth)
                        for x in 0..<pixelWidth {
                            dstPixels[x] = srcPixels[x] | opaqueAlphaMask
                        }
                    }
                }
            } else if shouldPremultiply {
                #if _endian(little)
                    let dstAll = topDownPtr.bindMemory(to: UInt32.self, capacity: pixelWidth * height)
                    srcRaw.withMemoryRebound(to: UInt32.self) { srcAll in
                        guard let srcPixelsBase = srcAll.baseAddress else { return }
                        for y in 0..<height {
                            let srcPixels = srcPixelsBase.advanced(by: (height - 1 - y) * pixelWidth)
                            let dstPixels = dstAll.advanced(by: y * pixelWidth)
                            for x in 0..<pixelWidth {
                                let pixel = srcPixels[x]
                                let a = pixel >> 24
                                if a == 255 {
                                    dstPixels[x] = pixel
                                } else if a == 0 {
                                    dstPixels[x] = 0
                                } else {
                                    let rn = (pixel & 0xFF) &* a &+ 128
                                    let gn = ((pixel >> 8) & 0xFF) &* a &+ 128
                                    let bn = ((pixel >> 16) & 0xFF) &* a &+ 128
                                    let r = (rn &+ (rn >> 8)) >> 8
                                    let g = (gn &+ (gn >> 8)) >> 8
                                    let b = (bn &+ (bn >> 8)) >> 8
                                    dstPixels[x] = r | (g << 8) | (b << 16) | (a << 24)
                                }
                            }
                        }
                    }
                #else
                    let dstAll = topDownPtr.bindMemory(to: UInt8.self, capacity: byteCount)
                    let srcBytesBase = srcBase.assumingMemoryBound(to: UInt8.self)
                    for y in 0..<height {
                        let src = srcBytesBase.advanced(by: (height - 1 - y) * rowBytes)
                        let dst = dstAll.advanced(by: y * rowBytes)
                        for x in stride(from: 0, to: rowBytes, by: 4) {
                            let a = UInt32(src[x + 3])
                            if a == 255 {
                                dst[x] = src[x]
                                dst[x + 1] = src[x + 1]
                                dst[x + 2] = src[x + 2]
                                dst[x + 3] = 255
                            } else if a == 0 {
                                dst[x] = 0
                                dst[x + 1] = 0
                                dst[x + 2] = 0
                                dst[x + 3] = 0
                            } else {
                                let rn = UInt32(src[x]) &* a &+ 128
                                let gn = UInt32(src[x + 1]) &* a &+ 128
                                let bn = UInt32(src[x + 2]) &* a &+ 128
                                dst[x] = UInt8((rn &+ (rn >> 8)) >> 8)
                                dst[x + 1] = UInt8((gn &+ (gn >> 8)) >> 8)
                                dst[x + 2] = UInt8((bn &+ (bn >> 8)) >> 8)
                                dst[x + 3] = UInt8(a)
                            }
                        }
                    }
                #endif
            } else {
                for y in 0..<height {
                    let srcRowOffset = (height - 1 - y) * rowBytes
                    let dstRowOffset = y * rowBytes
                    memcpy(
                        topDownPtr.advanced(by: dstRowOffset),
                        srcBase.advanced(by: srcRowOffset),
                        rowBytes
                    )
                }
            }
        }

        let topDown = Data(bytesNoCopy: topDownPtr, count: byteCount, deallocator: .free)

        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let provider = CGDataProvider(data: topDown as CFData),
            let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: rowBytes,
                space: space,
                bitmapInfo: Self.cgBitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        else {
            return nil
        }

        cachedSnapshot = image
        return image
    }

    func destroy() {
        cachedSnapshot = nil
        readbackBuffer.removeAll()
        destroyMultisampleResources()
        if depthStencilRenderbuffer != 0 {
            var id = depthStencilRenderbuffer
            copengl_glDeleteRenderbuffers(1, &id)
            depthStencilRenderbuffer = 0
        }
        if colorRenderbuffer != 0 {
            var id = colorRenderbuffer
            copengl_glDeleteRenderbuffers(1, &id)
            colorRenderbuffer = 0
        }
        if resolveFramebuffer != 0 {
            var id = resolveFramebuffer
            copengl_glDeleteFramebuffers(1, &id)
            resolveFramebuffer = 0
        }
        width = 0
        height = 0
        sampleCount = 0
        needsResolve = false
        needsClearBeforeUse = false
    }

    private func destroyMultisampleResources() {
        if multisampleDepthStencilRenderbuffer != 0 {
            var id = multisampleDepthStencilRenderbuffer
            copengl_glDeleteRenderbuffers(1, &id)
            multisampleDepthStencilRenderbuffer = 0
        }
        if multisampleColorRenderbuffer != 0 {
            var id = multisampleColorRenderbuffer
            copengl_glDeleteRenderbuffers(1, &id)
            multisampleColorRenderbuffer = 0
        }
        if multisampleFramebuffer != 0 {
            var id = multisampleFramebuffer
            copengl_glDeleteFramebuffers(1, &id)
            multisampleFramebuffer = 0
        }
    }
}
