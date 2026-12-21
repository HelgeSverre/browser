import CoreGraphics
import Foundation
import Graphics
import Testing

@Suite("WebGL2 OpenGL 4.1 Core backend")
struct WebGLBackendTests {
    // Standard WebGL / OpenGL enum constants (no COpenGL import needed outside Graphics).
    private static let glNoError: UInt32 = 0x0000
    private static let glTriangles: UInt32 = 0x0004
    private static let glTriangleStrip: UInt32 = 0x0005
    private static let glDepthBufferBit: UInt32 = 0x0100
    private static let glColorBufferBit: UInt32 = 0x4000
    private static let glScissorTest: UInt32 = 0x0C11
    private static let glColorWritemask: UInt32 = 0x0C23
    private static let glUnsignedByte: UInt32 = 0x1401
    private static let glUnsignedShort: UInt32 = 0x1403
    private static let glFloat: UInt32 = 0x1406
    private static let glAlpha: UInt32 = 0x1906
    private static let glRGBA: UInt32 = 0x1908
    private static let glLuminance: UInt32 = 0x1909
    private static let glLuminanceAlpha: UInt32 = 0x190A
    private static let glRGBA8: UInt32 = 0x8058
    private static let glTexture2D: UInt32 = 0x0DE1
    private static let glNearest: Int32 = 0x2600
    private static let glClampToEdge: Int32 = 0x812F
    private static let glTextureMagFilter: UInt32 = 0x2800
    private static let glTextureMinFilter: UInt32 = 0x2801
    private static let glTextureWrapS: UInt32 = 0x2802
    private static let glTextureWrapT: UInt32 = 0x2803
    private static let glTexture0: UInt32 = 0x84C0
    private static let glArrayBuffer: UInt32 = 0x8892
    private static let glElementArrayBuffer: UInt32 = 0x8893
    private static let glStaticDraw: UInt32 = 0x88E4
    private static let glUniformBuffer: UInt32 = 0x8A11
    private static let glFragmentShader: UInt32 = 0x8B30
    private static let glVertexShader: UInt32 = 0x8B31
    private static let glCompileStatus: UInt32 = 0x8B81
    private static let glLinkStatus: UInt32 = 0x8B82
    private static let glFramebuffer: UInt32 = 0x8D40
    private static let glColorAttachment0: UInt32 = 0x8CE0
    private static let glFramebufferComplete: UInt32 = 0x8CD5
    private static let glUnpackAlignment: UInt32 = 0x0CF5
    private static let glHighFloat: UInt32 = 0x8DF2
    private static let glHighInt: UInt32 = 0x8DF5
    private static let glSyncGPUCommandsComplete: UInt32 = 0x9117
    private static let glSyncFlushCommandsBit: UInt32 = 0x0001
    private static let glAlreadySignaled: UInt32 = 0x911A
    private static let glConditionSatisfied: UInt32 = 0x911C
    private static let glUniformBlockDataSize: UInt32 = 0x8A40

    private func buildProgram(
        on backend: WebGLBackend,
        vertexSource: String,
        fragmentSource: String
    ) throws -> UInt32 {
        let vs = backend.createShader(Self.glVertexShader)
        backend.shaderSource(vs, vertexSource)
        backend.compileShader(vs)
        let vsOk = backend.getShaderParameter(vs, pname: Self.glCompileStatus)
        #expect(vsOk == 1, "Vertex shader compile failed: \(backend.getShaderInfoLog(vs))")

        let fs = backend.createShader(Self.glFragmentShader)
        backend.shaderSource(fs, fragmentSource)
        backend.compileShader(fs)
        let fsOk = backend.getShaderParameter(fs, pname: Self.glCompileStatus)
        #expect(fsOk == 1, "Fragment shader compile failed: \(backend.getShaderInfoLog(fs))")

        let program = backend.createProgram()
        backend.attachShader(program, vs)
        backend.attachShader(program, fs)
        backend.linkProgram(program)
        let linkOk = backend.getProgramParameter(program, pname: Self.glLinkStatus)
        #expect(linkOk == 1, "Program link failed: \(backend.getProgramInfoLog(program))")

        backend.deleteShader(vs)
        backend.deleteShader(fs)
        return program
    }

    private func readPixel(_ backend: WebGLBackend, x: Int32, y: Int32) -> [UInt8] {
        var pixel = [UInt8](repeating: 0, count: 4)
        pixel.withUnsafeMutableBytes { buf in
            backend.readPixels(
                x: x,
                y: y,
                width: 1,
                height: 1,
                format: Self.glRGBA,
                type: Self.glUnsignedByte,
                into: buf
            )
        }
        return pixel
    }

    private func snapshotPixel(_ image: CGImage, x: Int, y: Int) -> [UInt8] {
        let bytes = rgbaBytes(image)
        let offset = (y * image.width + x) * 4
        return Array(bytes[offset..<(offset + 4)])
    }

    @Test func clearDrawTriangleReadPixelsAndSnapshotOrientation() throws {
        let attrs = WebGLAttributes(antialias: false)
        let backend = try #require(WebGLBackend(width: 32, height: 32, attributes: attrs))
        defer { backend.close() }
        #expect(backend.getError() == Self.glNoError)

        let vs = """
            #version 410 core
            layout(location = 0) in vec2 a_pos;
            void main() {
                gl_Position = vec4(a_pos, 0.0, 1.0);
            }
            """
        let fs = """
            #version 410 core
            out vec4 fragColor;
            void main() {
                fragColor = vec4(0.0, 1.0, 0.0, 1.0);
            }
            """
        let program = try buildProgram(on: backend, vertexSource: vs, fragmentSource: fs)
        backend.useProgram(program)

        // Triangle covering the top-right quadrant (clip x > 0, y > 0).
        let vertices: [Float] = [
            0.0, 0.0,
            1.0, 0.0,
            1.0, 1.0,
            0.0, 0.0,
            1.0, 1.0,
            0.0, 1.0,
        ]
        let vbo = backend.createBuffer()
        backend.bindBuffer(Self.glArrayBuffer, vbo)
        vertices.withUnsafeBytes { raw in
            backend.bufferData(Self.glArrayBuffer, data: raw, usage: Self.glStaticDraw)
        }
        backend.enableVertexAttribArray(0)
        backend.vertexAttribPointer(
            index: 0,
            size: 2,
            type: Self.glFloat,
            normalized: false,
            stride: 0,
            offset: 0
        )

        backend.clearColor(red: 1.0, green: 0.0, blue: 0.0, alpha: 1.0)
        backend.clear(Self.glColorBufferBit)
        backend.drawArrays(mode: Self.glTriangles, first: 0, count: 6)
        #expect(backend.getError() == Self.glNoError)

        // OpenGL readPixels is bottom-up: y=24 is top half (green on right, red on left), y=4 is bottom (red).
        #expect(readPixel(backend, x: 24, y: 24) == [0, 255, 0, 255])
        #expect(readPixel(backend, x: 4, y: 24) == [255, 0, 0, 255])
        #expect(readPixel(backend, x: 24, y: 4) == [255, 0, 0, 255])

        // snapshotCGImage is top-down: y=4 is top half (green on right, red on left), y=24 is bottom (red).
        let snap1 = try #require(backend.snapshotCGImage())
        #expect(snap1.width == 32 && snap1.height == 32)
        #expect(snapshotPixel(snap1, x: 24, y: 4) == [0, 255, 0, 255])
        #expect(snapshotPixel(snap1, x: 4, y: 4) == [255, 0, 0, 255])
        #expect(snapshotPixel(snap1, x: 24, y: 24) == [255, 0, 0, 255])

        // Snapshot caching returns the same CGImage until mutated.
        let snap2 = try #require(backend.snapshotCGImage())
        #expect(snap1 === snap2)

        // Static PNG encoder helper works directly with WebGL snapshot.
        let encoded = try #require(CanvasBitmap.encode(snap1, mimeType: "image/png", quality: nil))
        #expect(encoded.mimeType == "image/png")
        #expect(encoded.data.starts(with: [0x89, 0x50, 0x4E, 0x47]))

        // Clearing invalidates the cached snapshot.
        backend.clearColor(red: 0.0, green: 0.0, blue: 1.0, alpha: 1.0)
        backend.clear(Self.glColorBufferBit)
        let snap3 = try #require(backend.snapshotCGImage())
        #expect(snap3 !== snap1)
        #expect(snapshotPixel(snap3, x: 24, y: 4) == [0, 0, 255, 255])
    }

    @Test func resizeAndZeroDimensionsAreHandledCleanly() throws {
        let backend = try #require(
            WebGLBackend(width: 16, height: 16, attributes: WebGLAttributes(antialias: false))
        )
        defer { backend.close() }
        #expect(backend.drawingBufferWidth == 16)
        #expect(backend.drawingBufferHeight == 16)

        backend.clearColor(red: 1.0, green: 0.0, blue: 0.0, alpha: 1.0)
        backend.clear(Self.glColorBufferBit)
        #expect(readPixel(backend, x: 8, y: 8) == [255, 0, 0, 255])

        // Resize reallocates attachments and clears cleanly.
        backend.resize(width: 40, height: 24)
        #expect(backend.drawingBufferWidth == 40)
        #expect(backend.drawingBufferHeight == 24)
        #expect(backend.getError() == Self.glNoError)
        #expect(readPixel(backend, x: 35, y: 20) == [0, 0, 0, 0])

        backend.clearColor(red: 0.0, green: 1.0, blue: 0.0, alpha: 1.0)
        backend.clear(Self.glColorBufferBit)
        let resizedSnap = try #require(backend.snapshotCGImage())
        #expect(resizedSnap.width == 40 && resizedSnap.height == 24)
        #expect(snapshotPixel(resizedSnap, x: 35, y: 4) == [0, 255, 0, 255])

        // 0x0 resize produces nil snapshot and zero GL errors on operations.
        backend.resize(width: 0, height: 0)
        #expect(backend.drawingBufferWidth == 0)
        #expect(backend.drawingBufferHeight == 0)
        #expect(backend.snapshotCGImage() == nil)
        backend.clear(Self.glColorBufferBit)
        #expect(backend.getError() == Self.glNoError)

        // Resizing back to non-zero works seamlessly.
        backend.resize(width: 8, height: 8)
        backend.clearColor(red: 0.0, green: 0.0, blue: 1.0, alpha: 1.0)
        backend.clear(Self.glColorBufferBit)
        let recovered = try #require(backend.snapshotCGImage())
        #expect(snapshotPixel(recovered, x: 4, y: 4) == [0, 0, 255, 255])
        #expect(backend.getError() == Self.glNoError)
    }

    @Test func opaqueAlphaFalseAndUserFramebufferColorMask() throws {
        let attrs = WebGLAttributes(alpha: false, antialias: false)
        let backend = try #require(WebGLBackend(width: 16, height: 16, attributes: attrs))
        defer { backend.close() }

        // Even with clearColor alpha 0.1, default FBO alpha remains 255.
        backend.clearColor(red: 0.5, green: 0.25, blue: 0.75, alpha: 0.1)
        backend.clear(Self.glColorBufferBit)
        let defaultPixel = readPixel(backend, x: 8, y: 8)
        #expect(defaultPixel[3] == 255)

        let snap = try #require(backend.snapshotCGImage())
        let snapPixel = snapshotPixel(snap, x: 8, y: 8)
        #expect(snapPixel[3] == 255)
        #expect(abs(Int(snapPixel[0]) - 128) <= 2)

        // User's colorMask query still reflects true alpha mask while user FBO receives alpha writes.
        #expect(backend.getBooleans(Self.glColorWritemask, count: 4) == [true, true, true, true])

        let fbo = backend.createFramebuffer()
        let tex = backend.createTexture()
        backend.bindTexture(Self.glTexture2D, tex)
        backend.texImage2D(
            target: Self.glTexture2D,
            level: 0,
            internalFormat: Self.glRGBA8,
            width: 8,
            height: 8,
            border: 0,
            format: Self.glRGBA,
            type: Self.glUnsignedByte,
            data: nil
        )
        backend.bindFramebuffer(Self.glFramebuffer, fbo)
        backend.framebufferTexture2D(
            target: Self.glFramebuffer,
            attachment: Self.glColorAttachment0,
            texTarget: Self.glTexture2D,
            texture: tex,
            level: 0
        )
        #expect(backend.checkFramebufferStatus(Self.glFramebuffer) == Self.glFramebufferComplete)

        backend.clearColor(red: 1.0, green: 0.0, blue: 0.0, alpha: 0.25)
        backend.clear(Self.glColorBufferBit)
        let fboPixel = readPixel(backend, x: 4, y: 4)
        #expect(abs(Int(fboPixel[3]) - 64) <= 2)

        // Returning to default FBO re-enforces alpha == false write mask.
        backend.bindFramebuffer(Self.glFramebuffer, 0)
        backend.clearColor(red: 0.0, green: 1.0, blue: 0.0, alpha: 0.0)
        backend.clear(Self.glColorBufferBit)
        #expect(readPixel(backend, x: 8, y: 8) == [0, 255, 0, 255])
        #expect(backend.getError() == Self.glNoError)
    }

    @Test func nonPremultipliedAlphaPremultipliesInSnapshot() throws {
        let attrs = WebGLAttributes(alpha: true, antialias: false, premultipliedAlpha: false)
        let backend = try #require(WebGLBackend(width: 8, height: 8, attributes: attrs))
        defer { backend.close() }

        backend.clearColor(red: 1.0, green: 0.5, blue: 0.0, alpha: 0.5)
        backend.clear(Self.glColorBufferBit)

        let raw = readPixel(backend, x: 4, y: 4)
        #expect(raw[0] == 255 && abs(Int(raw[3]) - 128) <= 2)

        let snap = try #require(backend.snapshotCGImage())
        let px = snapshotPixel(snap, x: 4, y: 4)
        #expect(abs(Int(px[0]) - 128) <= 2)
        #expect(abs(Int(px[1]) - 64) <= 2)
        #expect(px[2] == 0)
        #expect(abs(Int(px[3]) - 128) <= 2)
    }

    @Test func preserveDrawingBufferFalseClearsLazilyAfterPresent() throws {
        let ephemeral = try #require(
            WebGLBackend(
                width: 16,
                height: 16,
                attributes: WebGLAttributes(antialias: false, preserveDrawingBuffer: false)
            )
        )
        defer { ephemeral.close() }

        ephemeral.clearColor(red: 1.0, green: 0.0, blue: 0.0, alpha: 1.0)
        ephemeral.clear(Self.glColorBufferBit)
        #expect(readPixel(ephemeral, x: 8, y: 8) == [255, 0, 0, 255])

        // Presenting flags lazy clear; even with scissor enabled on the next frame, the old content clears.
        ephemeral.markPresented()
        ephemeral.enable(Self.glScissorTest)
        ephemeral.scissor(x: 0, y: 0, width: 4, height: 4)
        ephemeral.clearColor(red: 0.0, green: 0.0, blue: 1.0, alpha: 1.0)
        ephemeral.clear(Self.glColorBufferBit)

        #expect(readPixel(ephemeral, x: 2, y: 2) == [0, 0, 255, 255])
        #expect(readPixel(ephemeral, x: 12, y: 12) == [0, 0, 0, 0])

        let snap = try #require(ephemeral.snapshotCGImage())
        #expect(snapshotPixel(snap, x: 12, y: 4) == [0, 0, 0, 0])

        // With preserveDrawingBuffer: true, markPresented preserves existing pixels.
        let preserved = try #require(
            WebGLBackend(
                width: 16,
                height: 16,
                attributes: WebGLAttributes(antialias: false, preserveDrawingBuffer: true)
            )
        )
        defer { preserved.close() }

        preserved.clearColor(red: 0.0, green: 1.0, blue: 0.0, alpha: 1.0)
        preserved.clear(Self.glColorBufferBit)
        preserved.markPresented()
        #expect(readPixel(preserved, x: 8, y: 8) == [0, 255, 0, 255])
        #expect(preserved.getError() == Self.glNoError)
    }

    @Test func msaaResolveProducesValidReadbackAndSnapshot() throws {
        let attrs = WebGLAttributes(alpha: true, depth: true, stencil: true, antialias: true)
        let backend = try #require(WebGLBackend(width: 32, height: 32, attributes: attrs))
        defer { backend.close() }

        let vs = """
            #version 410 core
            layout(location = 0) in vec2 a_pos;
            void main() { gl_Position = vec4(a_pos, 0.0, 1.0); }
            """
        let fs = """
            #version 410 core
            out vec4 fragColor;
            void main() { fragColor = vec4(1.0, 1.0, 1.0, 1.0); }
            """
        let program = try buildProgram(on: backend, vertexSource: vs, fragmentSource: fs)
        backend.useProgram(program)

        // Diagonal triangle covering lower-right half below y = x.
        let vertices: [Float] = [
            -1.0, -1.0,
            1.0, -1.0,
            1.0, 1.0,
        ]
        let vbo = backend.createBuffer()
        backend.bindBuffer(Self.glArrayBuffer, vbo)
        vertices.withUnsafeBytes {
            backend.bufferData(Self.glArrayBuffer, data: $0, usage: Self.glStaticDraw)
        }
        backend.enableVertexAttribArray(0)
        backend.vertexAttribPointer(
            index: 0,
            size: 2,
            type: Self.glFloat,
            normalized: false,
            stride: 0,
            offset: 0
        )

        backend.clearColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0)
        backend.clear(Self.glColorBufferBit | Self.glDepthBufferBit)
        backend.drawArrays(mode: Self.glTriangles, first: 0, count: 3)
        #expect(backend.getError() == Self.glNoError)

        // Interior (bottom-right) is white, exterior (top-left) is black.
        #expect(readPixel(backend, x: 26, y: 4) == [255, 255, 255, 255])
        #expect(readPixel(backend, x: 4, y: 26) == [0, 0, 0, 255])

        let snap = try #require(backend.snapshotCGImage())
        #expect(snapshotPixel(snap, x: 26, y: 27) == [255, 255, 255, 255])
        #expect(snapshotPixel(snap, x: 4, y: 4) == [0, 0, 0, 255])

        // When hardware MSAA is active, pixels along the diagonal edge blend intermediate coverage.
        if backend.sampleCount > 1 {
            let edgePixel = readPixel(backend, x: 16, y: 16)
            #expect(edgePixel[0] > 0 && edgePixel[0] < 255)
        }
    }

    @Test func instancedDrawingAndUniformBufferObject() throws {
        let backend = try #require(
            WebGLBackend(width: 32, height: 16, attributes: WebGLAttributes(antialias: false))
        )
        defer { backend.close() }

        let vs = """
            #version 410 core
            layout(location = 0) in vec2 a_pos;
            layout(location = 1) in vec2 a_offset;
            layout(location = 2) in vec3 a_color;
            out vec3 v_color;
            void main() {
                v_color = a_color;
                gl_Position = vec4(a_pos + a_offset, 0.0, 1.0);
            }
            """
        let fs = """
            #version 410 core
            layout(std140) uniform TintBlock {
                vec4 u_tint;
            };
            in vec3 v_color;
            out vec4 fragColor;
            void main() {
                fragColor = vec4(v_color * u_tint.rgb, u_tint.a);
            }
            """
        let program = try buildProgram(on: backend, vertexSource: vs, fragmentSource: fs)
        backend.useProgram(program)

        let blockIndex = backend.getUniformBlockIndex(program, name: "TintBlock")
        #expect(blockIndex != UInt32.max)
        #expect(backend.getActiveUniformBlockName(program, blockIndex: blockIndex) == "TintBlock")
        let blockSize = backend.getActiveUniformBlockParameter(
            program,
            blockIndex: blockIndex,
            pname: Self.glUniformBlockDataSize
        )
        #expect((blockSize.first ?? 0) >= 16)
        backend.uniformBlockBinding(program, blockIndex: blockIndex, binding: 0)

        let ubo = backend.createBuffer()
        let tint: [Float] = [1.0, 0.5, 1.0, 1.0]
        backend.bindBuffer(Self.glUniformBuffer, ubo)
        tint.withUnsafeBytes { backend.bufferData(Self.glUniformBuffer, data: $0, usage: Self.glStaticDraw) }
        backend.bindBufferBase(Self.glUniformBuffer, index: 0, buffer: ubo)

        // Unit quad covering [-1, 0] x [-1, 1] when offset is (0, 0), and [0, 1] x [-1, 1] when offset is (1, 0).
        let quad: [Float] = [
            -1.0, -1.0, 0.0, -1.0, 0.0, 1.0,
            -1.0, -1.0, 0.0, 1.0, -1.0, 1.0,
        ]
        let quadVBO = backend.createBuffer()
        backend.bindBuffer(Self.glArrayBuffer, quadVBO)
        quad.withUnsafeBytes { backend.bufferData(Self.glArrayBuffer, data: $0, usage: Self.glStaticDraw) }
        backend.enableVertexAttribArray(0)
        backend.vertexAttribPointer(
            index: 0,
            size: 2,
            type: Self.glFloat,
            normalized: false,
            stride: 0,
            offset: 0
        )

        let offsets: [Float] = [0.0, 0.0, 1.0, 0.0]
        let offsetVBO = backend.createBuffer()
        backend.bindBuffer(Self.glArrayBuffer, offsetVBO)
        offsets.withUnsafeBytes { backend.bufferData(Self.glArrayBuffer, data: $0, usage: Self.glStaticDraw) }
        backend.enableVertexAttribArray(1)
        backend.vertexAttribPointer(
            index: 1,
            size: 2,
            type: Self.glFloat,
            normalized: false,
            stride: 0,
            offset: 0
        )
        backend.vertexAttribDivisor(index: 1, divisor: 1)

        let colors: [Float] = [
            1.0, 0.0, 0.0,  // instance 0: red
            0.0, 1.0, 0.0,  // instance 1: green (tinted to 0.5 by UBO)
        ]
        let colorVBO = backend.createBuffer()
        backend.bindBuffer(Self.glArrayBuffer, colorVBO)
        colors.withUnsafeBytes { backend.bufferData(Self.glArrayBuffer, data: $0, usage: Self.glStaticDraw) }
        backend.enableVertexAttribArray(2)
        backend.vertexAttribPointer(
            index: 2,
            size: 3,
            type: Self.glFloat,
            normalized: false,
            stride: 0,
            offset: 0
        )
        backend.vertexAttribDivisor(index: 2, divisor: 1)

        backend.clearColor(red: 0, green: 0, blue: 0, alpha: 1)
        backend.clear(Self.glColorBufferBit)
        backend.drawArraysInstanced(mode: Self.glTriangles, first: 0, count: 6, instanceCount: 2)
        #expect(backend.getError() == Self.glNoError)

        // Left half: red * (1, 0.5, 1) = (255, 0, 0, 255)
        #expect(readPixel(backend, x: 8, y: 8) == [255, 0, 0, 255])
        // Right half: green * (1, 0.5, 1) = (0, 128, 0, 255)
        let right = readPixel(backend, x: 24, y: 8)
        #expect(right[0] == 0 && abs(Int(right[1]) - 128) <= 2 && right[2] == 0 && right[3] == 255)
    }

    @Test func legacyLuminanceAndAlphaTexturesSwizzleInCoreProfile() throws {
        let backend = try #require(
            WebGLBackend(width: 8, height: 8, attributes: WebGLAttributes(antialias: false))
        )
        defer { backend.close() }

        let vs = """
            #version 410 core
            layout(location = 0) in vec2 a_pos;
            out vec2 v_uv;
            void main() {
                v_uv = a_pos * 0.5 + 0.5;
                gl_Position = vec4(a_pos, 0.0, 1.0);
            }
            """
        let fs = """
            #version 410 core
            uniform sampler2D u_tex;
            in vec2 v_uv;
            out vec4 fragColor;
            void main() {
                fragColor = texture(u_tex, v_uv);
            }
            """
        let program = try buildProgram(on: backend, vertexSource: vs, fragmentSource: fs)
        backend.useProgram(program)

        let fullScreen: [Float] = [-1, -1, 3, -1, -1, 3]
        let vbo = backend.createBuffer()
        backend.bindBuffer(Self.glArrayBuffer, vbo)
        fullScreen.withUnsafeBytes {
            backend.bufferData(Self.glArrayBuffer, data: $0, usage: Self.glStaticDraw)
        }
        backend.enableVertexAttribArray(0)
        backend.vertexAttribPointer(
            index: 0,
            size: 2,
            type: Self.glFloat,
            normalized: false,
            stride: 0,
            offset: 0
        )

        let tex = backend.createTexture()
        backend.activeTexture(Self.glTexture0)
        backend.bindTexture(Self.glTexture2D, tex)
        backend.texParameteri(Self.glTexture2D, pname: Self.glTextureMinFilter, param: Self.glNearest)
        backend.texParameteri(Self.glTexture2D, pname: Self.glTextureMagFilter, param: Self.glNearest)
        backend.texParameteri(Self.glTexture2D, pname: Self.glTextureWrapS, param: Self.glClampToEdge)
        backend.texParameteri(Self.glTexture2D, pname: Self.glTextureWrapT, param: Self.glClampToEdge)
        backend.pixelStorei(pname: Self.glUnpackAlignment, param: 1)
        backend.uniform1i(backend.getUniformLocation(program, name: "u_tex"), 0)

        // 1. GL_LUMINANCE -> (L, L, L, 255)
        let lumPixels: [UInt8] = [200, 200, 200, 200]
        lumPixels.withUnsafeBytes { raw in
            backend.texImage2D(
                target: Self.glTexture2D,
                level: 0,
                internalFormat: Self.glLuminance,
                width: 2,
                height: 2,
                border: 0,
                format: Self.glLuminance,
                type: Self.glUnsignedByte,
                data: raw
            )
        }
        backend.drawArrays(mode: Self.glTriangles, first: 0, count: 3)
        #expect(backend.getError() == Self.glNoError)
        #expect(readPixel(backend, x: 4, y: 4) == [200, 200, 200, 255])

        // 2. GL_ALPHA -> (0, 0, 0, A)
        let alphaPixels: [UInt8] = [128, 128, 128, 128]
        alphaPixels.withUnsafeBytes { raw in
            backend.texImage2D(
                target: Self.glTexture2D,
                level: 0,
                internalFormat: Self.glAlpha,
                width: 2,
                height: 2,
                border: 0,
                format: Self.glAlpha,
                type: Self.glUnsignedByte,
                data: raw
            )
        }
        backend.drawArrays(mode: Self.glTriangles, first: 0, count: 3)
        #expect(backend.getError() == Self.glNoError)
        #expect(readPixel(backend, x: 4, y: 4) == [0, 0, 0, 128])

        // 3. GL_LUMINANCE_ALPHA -> (L, L, L, A)
        let laPixels: [UInt8] = [160, 80, 160, 80, 160, 80, 160, 80]
        laPixels.withUnsafeBytes { raw in
            backend.texImage2D(
                target: Self.glTexture2D,
                level: 0,
                internalFormat: Self.glLuminanceAlpha,
                width: 2,
                height: 2,
                border: 0,
                format: Self.glLuminanceAlpha,
                type: Self.glUnsignedByte,
                data: raw
            )
        }
        backend.drawArrays(mode: Self.glTriangles, first: 0, count: 3)
        #expect(backend.getError() == Self.glNoError)
        #expect(readPixel(backend, x: 4, y: 4) == [160, 160, 160, 80])
    }

    @Test func primitiveRestartSyncPrecisionFormatAndCleanClose() throws {
        let backend = try #require(
            WebGLBackend(width: 16, height: 16, attributes: WebGLAttributes(antialias: false))
        )

        // Precision formats return valid GLSL ES ranges.
        let highFloat = backend.getShaderPrecisionFormat(
            shaderType: Self.glFragmentShader,
            precisionType: Self.glHighFloat
        )
        #expect(highFloat == WebGLShaderPrecisionFormat(rangeMin: 127, rangeMax: 127, precision: 23))
        let highInt = backend.getShaderPrecisionFormat(
            shaderType: Self.glVertexShader,
            precisionType: Self.glHighInt
        )
        #expect(highInt == WebGLShaderPrecisionFormat(rangeMin: 31, rangeMax: 30, precision: 0))

        // WebGL2 primitive restart with 0xFFFF separates two disjoint triangle strips without a bridge.
        let vs = """
            #version 410 core
            layout(location = 0) in vec2 a_pos;
            void main() { gl_Position = vec4(a_pos, 0.0, 1.0); }
            """
        let fs = """
            #version 410 core
            out vec4 fragColor;
            void main() { fragColor = vec4(1.0, 1.0, 0.0, 1.0); }
            """
        let program = try buildProgram(on: backend, vertexSource: vs, fragmentSource: fs)
        backend.useProgram(program)

        // Two strips: far left [-1, -0.5] and far right [0.5, 1]; center [-0.5, 0.5] must remain black.
        let positions: [Float] = [
            -1.0, -1.0, -0.5, -1.0, -1.0, 1.0, -0.5, 1.0,
            0.5, -1.0, 1.0, -1.0, 0.5, 1.0, 1.0, 1.0,
        ]
        let indices: [UInt16] = [0, 1, 2, 3, 0xFFFF, 4, 5, 6, 7]
        let vbo = backend.createBuffer()
        backend.bindBuffer(Self.glArrayBuffer, vbo)
        positions.withUnsafeBytes {
            backend.bufferData(Self.glArrayBuffer, data: $0, usage: Self.glStaticDraw)
        }
        let ibo = backend.createBuffer()
        backend.bindBuffer(Self.glElementArrayBuffer, ibo)
        indices.withUnsafeBytes {
            backend.bufferData(Self.glElementArrayBuffer, data: $0, usage: Self.glStaticDraw)
        }
        backend.enableVertexAttribArray(0)
        backend.vertexAttribPointer(
            index: 0,
            size: 2,
            type: Self.glFloat,
            normalized: false,
            stride: 0,
            offset: 0
        )

        backend.clearColor(red: 0, green: 0, blue: 0, alpha: 1)
        backend.clear(Self.glColorBufferBit)
        backend.drawElements(
            mode: Self.glTriangleStrip,
            count: Int32(indices.count),
            type: Self.glUnsignedShort,
            offset: 0
        )
        #expect(backend.getError() == Self.glNoError)
        #expect(readPixel(backend, x: 2, y: 8) == [255, 255, 0, 255])
        #expect(readPixel(backend, x: 8, y: 8) == [0, 0, 0, 255])
        #expect(readPixel(backend, x: 14, y: 8) == [255, 255, 0, 255])

        // Sync object lifecycle works cleanly without leaking GLsync pointers.
        let sync = backend.fenceSync(condition: Self.glSyncGPUCommandsComplete, flags: 0)
        #expect(sync != 0)
        #expect(backend.isSync(sync))
        let waitResult = backend.clientWaitSync(
            sync,
            flags: Self.glSyncFlushCommandsBit,
            timeout: 1_000_000_000
        )
        #expect(waitResult == Self.glAlreadySignaled || waitResult == Self.glConditionSatisfied)
        backend.deleteSync(sync)
        #expect(!backend.isSync(sync))

        // texStorage2D + texSubImage2D works cleanly on OpenGL 4.1 Core.
        let storageTex = backend.createTexture()
        backend.bindTexture(Self.glTexture2D, storageTex)
        backend.texStorage2D(
            target: Self.glTexture2D,
            levels: 2,
            internalFormat: Self.glRGBA8,
            width: 4,
            height: 4
        )
        let subData = [UInt8](repeating: 255, count: 4 * 4 * 4)
        subData.withUnsafeBytes { raw in
            backend.texSubImage2D(
                target: Self.glTexture2D,
                level: 0,
                xoffset: 0,
                yoffset: 0,
                width: 4,
                height: 4,
                format: Self.glRGBA,
                type: Self.glUnsignedByte,
                data: raw
            )
        }
        #expect(backend.getError() == Self.glNoError)

        // Close is idempotent and post-close operations are safe no-ops.
        backend.close()
        #expect(backend.isClosed)
        backend.close()
        #expect(backend.snapshotCGImage() == nil)
        #expect(backend.createBuffer() == 0)
        #expect(backend.getError() == Self.glNoError)
    }

    @Test func sequentialCallsAcrossThreadsAndVAOBindingRemap() async throws {
        let backend = try #require(
            WebGLBackend(width: 16, height: 16, attributes: WebGLAttributes(antialias: true))
        )
        defer { backend.close() }

        let glVertexArrayBinding: UInt32 = 0x85B5
        let glFramebufferBinding: UInt32 = 0x8CA6
        #expect(backend.getInteger(glVertexArrayBinding) == 0)
        #expect(backend.getInteger(glFramebufferBinding) == 0)

        let vao = backend.createVertexArray()
        #expect(vao != 0)
        backend.bindVertexArray(vao)
        #expect(backend.getInteger(glVertexArrayBinding) == Int32(bitPattern: vao))
        backend.bindVertexArray(0)
        #expect(backend.getInteger(glVertexArrayBinding) == 0)
        backend.deleteVertexArray(vao)

        // Sequential GL work across detached tasks must cleanly acquire/release CGL current context.
        await Task.detached {
            backend.clearColor(red: 0.2, green: 0.6, blue: 0.8, alpha: 1.0)
            backend.clear(Self.glColorBufferBit)
        }.value

        let pixel = await Task.detached {
            readPixel(backend, x: 8, y: 8)
        }.value
        #expect(abs(Int(pixel[0]) - 51) <= 2)
        #expect(abs(Int(pixel[1]) - 153) <= 2)
        #expect(abs(Int(pixel[2]) - 204) <= 2)
        #expect(pixel[3] == 255)

        // copyTexImage2D from an MSAA default FBO resolves cleanly before copying.
        let copyTex = backend.createTexture()
        backend.bindTexture(Self.glTexture2D, copyTex)
        backend.copyTexImage2D(
            target: Self.glTexture2D,
            level: 0,
            internalFormat: Self.glRGBA,
            x: 0,
            y: 0,
            width: 8,
            height: 8,
            border: 0
        )
        #expect(backend.getError() == Self.glNoError)
    }

    @Test func snapshotPreservesNonDefaultPackReadStateAndLiveImages() throws {
        let glPixelPackBuffer: UInt32 = 0x88EB
        let glPixelPackBufferBinding: UInt32 = 0x88ED
        let glPackAlignment: UInt32 = 0x0D05
        let glPackRowLength: UInt32 = 0x0D02
        let glPackSkipRows: UInt32 = 0x0D03
        let glPackSkipPixels: UInt32 = 0x0D04
        let glReadFramebuffer: UInt32 = 0x8CA8
        let glReadFramebufferBinding: UInt32 = 0x8CAA

        // Odd width (5x5) ensures packAlignment=8 exercises temporary tight-pack switching.
        let backend = try #require(
            WebGLBackend(
                width: 5,
                height: 5,
                attributes: WebGLAttributes(alpha: true, depth: false, stencil: false, antialias: false)
            )
        )
        defer { backend.close() }

        backend.clearColor(red: 0, green: 1, blue: 0, alpha: 1)
        backend.clear(Self.glColorBufferBit)

        let pbo = backend.createBuffer()
        backend.bindBuffer(glPixelPackBuffer, pbo)
        backend.bufferData(glPixelPackBuffer, size: 64, usage: Self.glStaticDraw)
        backend.pixelStorei(pname: glPackAlignment, param: 8)
        backend.pixelStorei(pname: glPackRowLength, param: 9)
        backend.pixelStorei(pname: glPackSkipPixels, param: 2)
        backend.pixelStorei(pname: glPackSkipRows, param: 1)

        let userFBO = backend.createFramebuffer()
        let tex = backend.createTexture()
        backend.bindTexture(Self.glTexture2D, tex)
        backend.texImage2D(
            target: Self.glTexture2D,
            level: 0,
            internalFormat: Self.glRGBA8,
            width: 5,
            height: 5,
            border: 0,
            format: Self.glRGBA,
            type: Self.glUnsignedByte,
            data: nil
        )
        backend.bindFramebuffer(glReadFramebuffer, userFBO)
        backend.framebufferTexture2D(
            target: glReadFramebuffer,
            attachment: Self.glColorAttachment0,
            texTarget: Self.glTexture2D,
            texture: tex,
            level: 0
        )

        let firstSnap = try #require(backend.snapshotCGImage())
        #expect(snapshotPixel(firstSnap, x: 2, y: 2) == [0, 255, 0, 255])

        // All pack, PBO, and read-FBO state must remain restored after snapshotCGImage().
        #expect(backend.getInteger(glPackAlignment) == 8)
        #expect(backend.getInteger(glPackRowLength) == 9)
        #expect(backend.getInteger(glPackSkipPixels) == 2)
        #expect(backend.getInteger(glPackSkipRows) == 1)
        #expect(backend.getInteger(glPixelPackBufferBinding) == Int32(bitPattern: pbo))
        #expect(backend.getInteger(glReadFramebufferBinding) == Int32(bitPattern: userFBO))

        // Clearing default FBO and taking another snapshot must not mutate firstSnap.
        backend.bindBuffer(glPixelPackBuffer, 0)
        backend.clearColor(red: 0, green: 0, blue: 1, alpha: 1)
        backend.clear(Self.glColorBufferBit)
        let secondSnap = try #require(backend.snapshotCGImage())
        #expect(snapshotPixel(secondSnap, x: 2, y: 2) == [0, 0, 255, 255])
        #expect(snapshotPixel(firstSnap, x: 2, y: 2) == [0, 255, 0, 255])
        #expect(backend.getError() == Self.glNoError)

        // Opaque (alpha: false) odd-width snapshot forces alpha=255 via UInt32 word loop.
        let opaque = try #require(
            WebGLBackend(
                width: 5,
                height: 5,
                attributes: WebGLAttributes(alpha: false, depth: false, stencil: false, antialias: false)
            )
        )
        defer { opaque.close() }
        opaque.clearColor(red: 0.4, green: 0.6, blue: 0.2, alpha: 0.0)
        opaque.clear(Self.glColorBufferBit)
        let opaqueSnap = try #require(opaque.snapshotCGImage())
        let opaquePx = snapshotPixel(opaqueSnap, x: 4, y: 0)
        #expect(opaquePx[3] == 255)
        #expect(abs(Int(opaquePx[0]) - 102) <= 2)

        // Invalid readBuffer on default FBO must not poison snapshotCGImage().
        backend.bindFramebuffer(glReadFramebuffer, 0)
        backend.readBuffer(0x9999)
        _ = backend.getError()  // drain expected GL_INVALID_ENUM from invalid readBuffer
        let afterBadReadBuf = try #require(backend.snapshotCGImage())
        #expect(snapshotPixel(afterBadReadBuf, x: 2, y: 2) == [0, 0, 255, 255])
        #expect(backend.getError() == Self.glNoError)

        // Closing and recreating contexts on the same thread clears the TLS cache cleanly.
        let temp = try #require(
            WebGLBackend(width: 4, height: 4, attributes: WebGLAttributes(antialias: false))
        )
        temp.clearColor(red: 1, green: 0, blue: 0, alpha: 1)
        temp.clear(Self.glColorBufferBit)
        #expect(readPixel(temp, x: 1, y: 1) == [255, 0, 0, 255])
        temp.close()

        let replacement = try #require(
            WebGLBackend(width: 4, height: 4, attributes: WebGLAttributes(antialias: false))
        )
        defer { replacement.close() }
        replacement.clearColor(red: 0, green: 1, blue: 0, alpha: 1)
        replacement.clear(Self.glColorBufferBit)
        #expect(readPixel(replacement, x: 1, y: 1) == [0, 255, 0, 255])
        #expect(replacement.getError() == Self.glNoError)
    }

    @Test func crossThreadCloseKeepsOtherThreadTLSContextAliveUntilRebind() throws {
        let first = try #require(
            WebGLBackend(width: 4, height: 4, attributes: WebGLAttributes(antialias: false))
        )
        let second = try #require(
            WebGLBackend(width: 4, height: 4, attributes: WebGLAttributes(antialias: false))
        )
        defer { second.close() }

        let threadAReady = DispatchSemaphore(value: 0)
        let closeDone = DispatchSemaphore(value: 0)
        let threadADone = DispatchSemaphore(value: 0)
        let resultBox = ThreadSafePixelBox()

        let threadA = Thread {
            first.clearColor(red: 1, green: 0, blue: 0, alpha: 1)
            first.clear(Self.glColorBufferBit)
            // Signal Thread B to close `first` while it remains bound in Thread A's TLS.
            threadAReady.signal()
            closeDone.wait()

            // Rebinding a new context on Thread A must safely release the retained `first` context.
            second.clearColor(red: 0, green: 1, blue: 0, alpha: 1)
            second.clear(Self.glColorBufferBit)
            var px = [UInt8](repeating: 0, count: 4)
            px.withUnsafeMutableBytes { buf in
                second.readPixels(
                    x: 1,
                    y: 1,
                    width: 1,
                    height: 1,
                    format: Self.glRGBA,
                    type: Self.glUnsignedByte,
                    into: buf
                )
            }
            resultBox.set(px, err: second.getError())
            threadADone.signal()
        }
        threadA.start()

        threadAReady.wait()
        first.close()
        closeDone.signal()
        threadADone.wait()

        #expect(resultBox.pixel == [0, 255, 0, 255])
        #expect(resultBox.error == Self.glNoError)
    }
}

private final class ThreadSafePixelBox: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var pixel: [UInt8] = []
    private(set) var error: UInt32 = 0

    func set(_ pixel: [UInt8], err: UInt32) {
        lock.lock()
        defer { lock.unlock() }
        self.pixel = pixel
        self.error = err
    }
}
