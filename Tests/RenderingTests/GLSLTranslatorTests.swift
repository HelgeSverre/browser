import COpenGL
import Graphics
import XCTest

final class GLSLTranslatorTests: XCTestCase {
    // MARK: - ES 1.00 Translation

    func testES100VertexShaderRewritesQualifiersAndLegacyLookups() throws {
        let input = """
            attribute highp vec3 aPosition;
            attribute mediump vec2 aUv;
            attribute lowp vec3 aNormal;
            varying vec2 vUv;
            varying vec4 vSample;
            uniform sampler2D uTex;
            uniform samplerCube uCube;
            uniform vec4 uProj;
            void main() {
                vUv = aUv;
                vec4 c0 = texture2D(uTex, aUv);
                vec4 c1 = textureCube(uCube, aNormal);
                vec4 c2 = texture2DProj(uTex, uProj);
                vec4 c3 = texture2DLod(uTex, aUv, 1.0);
                vec4 c4 = texture2DLodEXT(uTex, aUv, 2.0);
                vec4 c5 = textureCubeLod(uCube, aNormal, 1.0);
                vec4 c6 = textureCubeLodEXT(uCube, aNormal, 2.0);
                vec4 c7 = texture2DProjLod(uTex, uProj, 1.0);
                vec4 c8 = texture2DProjLodEXT(uTex, uProj, 1.0);
                vec4 c9 = texture2DGradEXT(uTex, aUv, dFdx(aUv), dFdy(aUv));
                vec4 c10 = textureCubeGradEXT(uCube, aNormal, vec3(0.1), vec3(0.1));
                vSample = c0 + c1 + c2 + c3 + c4 + c5 + c6 + c7 + c8 + c9 + c10;
                gl_Position = vec4(aPosition, 1.0);
            }
            """

        let result = try GLSLTranslator.translate(input, stage: .vertex)
        XCTAssertFalse(result.isES3)
        XCTAssertTrue(result.source.hasPrefix("#version 410 core\n"))
        XCTAssertFalse(result.source.contains("#define GL_ES"))
        XCTAssertFalse(result.source.contains("#define GL_FRAGMENT_PRECISION_HIGH"))
        XCTAssertTrue(result.source.contains("in vec3 aPosition;"))
        XCTAssertTrue(result.source.contains("in vec2 aUv;"))
        XCTAssertTrue(result.source.contains("in vec3 aNormal;"))
        XCTAssertTrue(result.source.contains("out vec2 vUv;"))
        XCTAssertTrue(result.source.contains("texture(uTex, aUv)"))
        XCTAssertTrue(result.source.contains("texture(uCube, aNormal)"))
        XCTAssertTrue(result.source.contains("textureProj(uTex, uProj)"))
        XCTAssertTrue(result.source.contains("textureLod(uTex, aUv, 1.0)"))
        XCTAssertTrue(result.source.contains("textureLod(uTex, aUv, 2.0)"))
        XCTAssertTrue(result.source.contains("textureLod(uCube, aNormal, 1.0)"))
        XCTAssertTrue(result.source.contains("textureLod(uCube, aNormal, 2.0)"))
        XCTAssertTrue(result.source.contains("textureProjLod(uTex, uProj, 1.0)"))
        XCTAssertTrue(result.source.contains("textureGrad(uTex, aUv, dFdx(aUv), dFdy(aUv))"))
        XCTAssertTrue(result.source.contains("textureGrad(uCube, aNormal, vec3(0.1), vec3(0.1))"))
        XCTAssertFalse(result.source.contains("attribute "))
        XCTAssertFalse(result.source.contains("varying "))
        XCTAssertFalse(result.source.contains("highp "))
        XCTAssertFalse(result.source.contains("mediump "))
        XCTAssertFalse(result.source.contains("lowp "))
    }

    func testES100FragmentShaderRewritesOutputsExtensionsAndPrecision() throws {
        let input = """
            #version 100
            #extension GL_OES_standard_derivatives : enable
            #extension GL_EXT_shader_texture_lod : require
            #extension GL_EXT_frag_depth : enable
            #ifdef GL_ES
            #ifdef GL_FRAGMENT_PRECISION_HIGH
            precision highp float;
            #else
            precision mediump float;
            #endif
            precision lowp sampler2D;
            #endif
            varying mediump vec2 vUv;
            uniform sampler2D uTex;
            uniform sampler2DShadow uShadow;
            void main() {
                vec4 a = texture2D(uTex, vUv);
                vec4 b = texture2D(uTex, vUv, 0.5);
                float s = shadow2DEXT(uShadow, vec3(vUv, 0.5));
                vec2 dx = dFdx(vUv);
                gl_FragDepthEXT = clamp(vUv.x, 0.0, 1.0);
                gl_FragColor = vec4((a + b).rgb * s + vec3(dx, 0.0), 1.0);
            }
            """

        let result = try GLSLTranslator.translate(input, stage: .fragment)
        XCTAssertFalse(result.isES3)
        XCTAssertTrue(result.source.hasPrefix("#version 410 core\n"))
        XCTAssertTrue(result.source.contains("#define webgl_GL_ES 1\n"))
        XCTAssertTrue(result.source.contains("#define webgl_GL_FRAGMENT_PRECISION_HIGH 1\n"))
        XCTAssertTrue(result.source.contains("#ifdef webgl_GL_ES"))
        XCTAssertTrue(result.source.contains("#ifdef webgl_GL_FRAGMENT_PRECISION_HIGH"))
        XCTAssertTrue(result.source.contains("layout(location = 0) out vec4 _webgl_fragColor;"))
        XCTAssertTrue(result.source.contains("// #extension GL_OES_standard_derivatives : enable"))
        XCTAssertTrue(result.source.contains("// #extension GL_EXT_shader_texture_lod : require"))
        XCTAssertTrue(result.source.contains("// #extension GL_EXT_frag_depth : enable"))
        XCTAssertTrue(result.source.contains("in vec2 vUv;"))
        XCTAssertTrue(result.source.contains("texture(uTex, vUv)"))
        XCTAssertTrue(result.source.contains("texture(uTex, vUv, 0.5)"))
        XCTAssertTrue(result.source.contains("texture(uShadow, vec3(vUv, 0.5))"))
        XCTAssertTrue(result.source.contains("gl_FragDepth = clamp(vUv.x, 0.0, 1.0);"))
        XCTAssertTrue(result.source.contains("_webgl_fragColor = "))
        XCTAssertFalse(result.source.contains("precision highp float;"))
        XCTAssertFalse(result.source.contains("precision mediump float;"))
        XCTAssertFalse(result.source.contains("precision lowp sampler2D;"))
        XCTAssertFalse(result.source.contains("gl_FragColor"))
        XCTAssertFalse(result.source.contains("gl_FragDepthEXT"))
    }

    func testES100FragmentShaderSupportsFragData() throws {
        let input = """
            #extension GL_EXT_draw_buffers : require
            precision mediump float;
            varying vec2 vUv;
            void main() {
                gl_FragData[0] = vec4(vUv, 0.0, 1.0);
                gl_FragData[1] = vec4(1.0 - vUv, 0.0, 1.0);
            }
            """

        let result = try GLSLTranslator.translate(input, stage: .fragment)
        XCTAssertFalse(result.isES3)
        XCTAssertTrue(result.source.contains("layout(location = 0) out vec4 _webgl_fragData[8];"))
        XCTAssertTrue(result.source.contains("_webgl_fragData[0] = "))
        XCTAssertTrue(result.source.contains("_webgl_fragData[1] = "))
        XCTAssertFalse(result.source.contains("gl_FragData"))
    }

    func testES100FragmentShaderWithBothFragColorAndFragDataAvoidsDuplicateLocation() throws {
        let input = """
            void main() {
            #ifdef USE_MRT
                gl_FragData[0] = vec4(1.0);
            #else
                gl_FragColor = vec4(1.0);
            #endif
            }
            """

        let result = try GLSLTranslator.translate(input, stage: .fragment)
        XCTAssertTrue(result.source.contains("out vec4 _webgl_fragColor;"))
        XCTAssertTrue(result.source.contains("out vec4 _webgl_fragData[8];"))
        XCTAssertFalse(result.source.contains("layout(location = 0) out vec4 _webgl_fragColor;"))
        XCTAssertFalse(result.source.contains("layout(location = 0) out vec4 _webgl_fragData[8];"))
    }

    func testTokenAwareScanningPreservesCommentsIdentifiersMembersAndMacros() throws {
        let input = """
            // attribute varying texture2D highp gl_FragColor
            /*
             * precision highp float;
             * textureCube(a, b);
             */
            #define SAMPLE_TEX(s, uv) texture2D(s, uv)
            #define KEEP_PARAM(attribute, highp) (attribute + highp)
            struct S { float texture2D; float highp; };
            uniform sampler2D uTex;
            attribute vec2 my_attribute;
            varying vec2 varying_name;
            void main() {
                float highp_var = 1.0;
                float lowp_var = 2.0;
                float mediump_var = 3.0;
                float texture2D_custom = 4.0;
                float precision_mode = 5.0;
                S s;
                s.texture2D = 1.0;
                s.highp = 2.0;
                vec4 c = SAMPLE_TEX(uTex, my_attribute);
                float k = KEEP_PARAM(highp_var, lowp_var);
                gl_Position = vec4(
                    my_attribute + vec2(mediump_var + texture2D_custom + precision_mode + s.texture2D + s.highp + k),
                    c.r,
                    1.0
                );
            }
            """

        let result = try GLSLTranslator.translate(input, stage: .vertex)
        XCTAssertTrue(result.source.contains("// attribute varying texture2D highp gl_FragColor"))
        XCTAssertTrue(result.source.contains("precision highp float;"))
        XCTAssertTrue(result.source.contains("textureCube(a, b);"))
        XCTAssertTrue(result.source.contains("#define SAMPLE_TEX(s, uv) texture(s, uv)"))
        XCTAssertTrue(result.source.contains("#define KEEP_PARAM(attribute, highp) (attribute + highp)"))
        XCTAssertTrue(result.source.contains("in vec2 my_attribute;"))
        XCTAssertTrue(result.source.contains("out vec2 varying_name;"))
        XCTAssertTrue(result.source.contains("float highp_var = 1.0;"))
        XCTAssertTrue(result.source.contains("float lowp_var = 2.0;"))
        XCTAssertTrue(result.source.contains("float mediump_var = 3.0;"))
        XCTAssertTrue(result.source.contains("float texture2D_custom = 4.0;"))
        XCTAssertTrue(result.source.contains("float precision_mode = 5.0;"))
        XCTAssertTrue(result.source.contains("s.texture2D = 1.0;"))
        XCTAssertTrue(result.source.contains("s.highp = 2.0;"))
    }

    func testCRLFAndLineContinuationsAreHandledCleanly() throws {
        let input =
            "#version 100\r\n"
            + "precision \\\r\n"
            + "highp \\\r\n"
            + "float;\r\n"
            + "#extension GL_OES_standard_derivatives : \\\r\n"
            + "enable\r\n"
            + "void main() {\r\n"
            + "    gl_FragColor = vec4(1.0);\r\n"
            + "}\r\n"

        let result = try GLSLTranslator.translate(input, stage: .fragment)
        XCTAssertFalse(result.source.contains("\r"))
        XCTAssertFalse(result.source.contains("precision"))
        XCTAssertTrue(result.source.contains("// #extension GL_OES_standard_derivatives :"))
        XCTAssertTrue(result.source.contains("// enable"))
        XCTAssertTrue(result.source.contains("_webgl_fragColor = vec4(1.0);"))
    }

    // MARK: - ES 3.00 Translation

    func testES300ShadersStripPrecisionAndInjectOnlyUsedPackingPolyfills() throws {
        let vertInput = """
            // Leading comment before version
            #version 300 es
            precision highp float;
            precision highp sampler2DArray;
            layout(location = 0) in highp vec3 aPos;
            layout(std140) uniform Globals {
                highp mat4 uMVP;
            };
            flat out uint vId;
            out vec2 vUv;
            void main() {
                vId = uint(gl_VertexID);
                vUv = aPos.xy;
                gl_Position = uMVP * vec4(aPos, 1.0);
            }
            """

        let vertResult = try GLSLTranslator.translate(vertInput, stage: .vertex)
        XCTAssertTrue(vertResult.isES3)
        XCTAssertTrue(vertResult.source.contains("// Leading comment before version\n#version 410 core\n"))
        XCTAssertTrue(vertResult.source.contains("layout(location = 0) in vec3 aPos;"))
        XCTAssertTrue(vertResult.source.contains("layout(std140) uniform Globals {"))
        XCTAssertTrue(vertResult.source.contains("mat4 uMVP;"))
        XCTAssertTrue(vertResult.source.contains("flat out uint vId;"))
        XCTAssertFalse(vertResult.source.contains("precision highp float;"))
        XCTAssertFalse(vertResult.source.contains("precision highp sampler2DArray;"))
        XCTAssertFalse(vertResult.source.contains("_webgl_packHalf2x16"))
        XCTAssertFalse(vertResult.source.contains("_webgl_packUnorm2x16"))
        XCTAssertFalse(vertResult.source.contains("_webgl_packSnorm2x16"))

        let fragInput = """
            #version 300 es
            precision highp float;
            precision highp sampler2DArray;
            flat in uint vId;
            in vec2 vUv;
            uniform sampler2DArray uArrayTex;
            layout(location = 0) out highp vec4 fragColor;
            void main() {
                ivec3 sz = textureSize(uArrayTex, 0);
                vec4 t = texelFetch(uArrayTex, ivec3(0, 0, int(vId) % max(sz.z, 1)), 0);
                uint ph = packHalf2x16(vUv);
                vec2 uh = unpackHalf2x16(ph);
                uint pu = packUnorm2x16(clamp(vUv, 0.0, 1.0));
                vec2 uu = unpackUnorm2x16(pu);
                uint ps = packSnorm2x16(clamp(vUv, -1.0, 1.0));
                vec2 us = unpackSnorm2x16(ps);
                fragColor = vec4(uh + uu + us, t.r, 1.0);
            }
            """

        let fragResult = try GLSLTranslator.translate(fragInput, stage: .fragment)
        XCTAssertTrue(fragResult.isES3)
        XCTAssertTrue(fragResult.source.contains("uint _webgl_packHalf2x16(vec2 v)"))
        XCTAssertTrue(fragResult.source.contains("vec2 _webgl_unpackHalf2x16(uint p)"))
        XCTAssertTrue(fragResult.source.contains("uint _webgl_packUnorm2x16(vec2 v)"))
        XCTAssertTrue(fragResult.source.contains("vec2 _webgl_unpackUnorm2x16(uint p)"))
        XCTAssertTrue(fragResult.source.contains("uint _webgl_packSnorm2x16(vec2 v)"))
        XCTAssertTrue(fragResult.source.contains("vec2 _webgl_unpackSnorm2x16(uint p)"))
        XCTAssertTrue(fragResult.source.contains("layout(location = 0) out vec4 fragColor;"))
        XCTAssertTrue(fragResult.source.contains("texelFetch("))
        XCTAssertTrue(fragResult.source.contains("textureSize("))
    }

    // MARK: - Error Cases

    func testUnsupportedVersionThrows() {
        for bad in ["#version 450", "#version 310 es", "#version 100 es", "#version 330 core"] {
            XCTAssertThrowsError(try GLSLTranslator.translate("\(bad)\nvoid main() {}", stage: .vertex)) {
                error in
                guard let translationError = error as? GLSLTranslationError else {
                    return XCTFail("Unexpected error type: \(error)")
                }
                if case .unsupportedVersion = translationError {
                    return
                }
                XCTFail("Expected .unsupportedVersion for \(bad), got \(translationError)")
            }
        }
    }

    func testLateVersionDirectiveThrowsInvalidShader() {
        let input = """
            void foo() {}
            #version 300 es
            void main() {}
            """
        XCTAssertThrowsError(try GLSLTranslator.translate(input, stage: .vertex)) { error in
            XCTAssertEqual(
                error as? GLSLTranslationError,
                .invalidShader("#version directive must appear before any other statements")
            )
        }
    }

    func testUnterminatedBlockCommentThrowsInvalidShader() {
        XCTAssertThrowsError(try GLSLTranslator.translate("/* open", stage: .vertex)) { error in
            XCTAssertEqual(
                error as? GLSLTranslationError,
                .invalidShader("Unterminated block comment")
            )
        }
    }

    func testUnknownExtensionHandling() throws {
        let required = """
            #extension GL_UNKNOWN_feature : require
            void main() { gl_FragColor = vec4(1.0); }
            """
        XCTAssertThrowsError(try GLSLTranslator.translate(required, stage: .fragment)) { error in
            XCTAssertEqual(
                error as? GLSLTranslationError,
                .unsupportedRequiredExtension("GL_UNKNOWN_feature")
            )
        }

        let explicitlyEnabled = try GLSLTranslator.translate(
            required,
            stage: .fragment,
            enabledExtensions: ["GL_UNKNOWN_feature"]
        )
        XCTAssertTrue(explicitlyEnabled.source.contains("// #extension GL_UNKNOWN_feature : require"))

        for behavior in ["enable", "warn", "disable"] {
            let shader = """
                #extension GL_UNKNOWN_feature : \(behavior)
                void main() { gl_FragColor = vec4(1.0); }
                """
            let result = try GLSLTranslator.translate(shader, stage: .fragment)
            XCTAssertTrue(result.source.contains("// #extension GL_UNKNOWN_feature : \(behavior)"))
        }
    }

    // MARK: - Live OpenGL 4.1 Core Compilation

    func testTranslatedShadersCompileOnMacOSOpenGL41Core() throws {
        guard let context = copengl_create_core_context() else {
            throw XCTSkip("No OpenGL 4.1 Core context available in this environment")
        }
        defer {
            CGLSetCurrentContext(nil)
            CGLDestroyContext(context)
        }
        XCTAssertEqual(CGLSetCurrentContext(context), kCGLNoError)

        let cases: [(name: String, stage: GLSLShaderStage, source: String)] = [
            (
                "es100-vertex",
                .vertex,
                """
                #ifdef GL_ES
                precision highp float;
                #endif
                attribute vec3 aPos;
                attribute vec2 aUv;
                attribute vec3 aNormal;
                varying vec2 vUv;
                varying vec4 vColor;
                uniform sampler2D uTex;
                uniform samplerCube uCube;
                uniform vec4 uProj;
                void main() {
                    vUv = aUv;
                    vec4 c = texture2D(uTex, aUv)
                           + textureCube(uCube, aNormal)
                           + texture2DProj(uTex, uProj)
                           + texture2DLod(uTex, aUv, 0.0)
                           + texture2DLodEXT(uTex, aUv, 0.0)
                           + textureCubeLod(uCube, aNormal, 0.0)
                           + textureCubeLodEXT(uCube, aNormal, 0.0)
                           + texture2DProjLod(uTex, uProj, 0.0)
                           + texture2DProjLodEXT(uTex, uProj, 0.0)
                           + texture2DGradEXT(uTex, aUv, vec2(0.0), vec2(0.0))
                           + textureCubeGradEXT(uCube, aNormal, vec3(0.0), vec3(0.0));
                    vColor = c;
                    gl_Position = vec4(aPos, 1.0);
                }
                """
            ),
            (
                "es100-fragment-fragColor",
                .fragment,
                """
                #version 100
                #extension GL_OES_standard_derivatives : enable
                #extension GL_EXT_shader_texture_lod : enable
                #extension GL_EXT_frag_depth : enable
                #ifdef GL_ES
                #if GL_ES != 1 || !defined(GL_FRAGMENT_PRECISION_HIGH) || GL_FRAGMENT_PRECISION_HIGH != 1
                #error Expected ES predefined macros to evaluate to 1
                #endif
                #ifdef GL_FRAGMENT_PRECISION_HIGH
                precision highp float;
                #else
                precision mediump float;
                #endif
                #else
                #error Expected GL_ES to be defined
                #endif
                varying mediump vec2 vUv;
                uniform sampler2D uTex;
                uniform sampler2DShadow uShadow;
                void main() {
                    vec4 a = texture2D(uTex, vUv);
                    vec4 b = texture2D(uTex, vUv, 0.5);
                    vec4 c = texture2DLodEXT(uTex, vUv, 1.0);
                    float s = shadow2DEXT(uShadow, vec3(vUv, 0.5));
                    float w = fwidth(vUv.x);
                    gl_FragDepthEXT = clamp(vUv.y + w, 0.0, 1.0);
                    gl_FragColor = (a + b + c) * s;
                }
                """
            ),
            (
                "es100-fragment-fragData",
                .fragment,
                """
                #extension GL_EXT_draw_buffers : require
                precision mediump float;
                varying vec2 vUv;
                void main() {
                    gl_FragData[0] = vec4(vUv, 0.0, 1.0);
                    gl_FragData[1] = vec4(1.0 - vUv, float(gl_MaxDrawBuffers) * 0.0, 1.0);
                }
                """
            ),
            (
                "es300-vertex",
                .vertex,
                """
                #version 300 es
                precision highp float;
                layout(location = 0) in highp vec3 aPos;
                layout(std140) uniform Transforms {
                    highp mat4 uModelView;
                    highp mat4 uProjection;
                };
                flat out uint vInstance;
                out vec2 vUv;
                void main() {
                    vInstance = uint(gl_InstanceID + gl_VertexID);
                    vUv = aPos.xy;
                    gl_Position = uProjection * uModelView * vec4(aPos, 1.0);
                }
                """
            ),
            (
                "es300-fragment-packing-and-arrays",
                .fragment,
                """
                #version 300 es
                precision highp float;
                precision highp sampler2DArray;
                flat in uint vInstance;
                in vec2 vUv;
                uniform sampler2DArray uArray;
                layout(location = 0) out highp vec4 outColor;
                void main() {
                    ivec3 dim = textureSize(uArray, 0);
                    vec4 s = texelFetch(uArray, ivec3(0, 0, int(vInstance) % max(dim.z, 1)), 0);
                    uint p0 = packHalf2x16(vUv);
                    vec2 u0 = unpackHalf2x16(p0);
                    uint p1 = packUnorm2x16(vUv);
                    vec2 u1 = unpackUnorm2x16(p1);
                    uint p2 = packSnorm2x16(vUv);
                    vec2 u2 = unpackSnorm2x16(p2);
                    outColor = vec4(u0 + u1 + u2, s.a, 1.0);
                }
                """
            ),
        ]

        for entry in cases {
            let translated = try GLSLTranslator.translate(entry.source, stage: entry.stage)
            let glType: GLenum =
                entry.stage == .vertex ? GLenum(GL_VERTEX_SHADER) : GLenum(GL_FRAGMENT_SHADER)
            let shader = glCreateShader(glType)
            XCTAssertNotEqual(shader, 0, "\(entry.name): glCreateShader failed")
            defer { glDeleteShader(shader) }

            let compileError = compileShader(shader, source: translated.source)
            XCTAssertNil(
                compileError,
                "\(entry.name) failed to compile:\n\(compileError ?? "")\n--- Translated ---\n\(translated.source)"
            )
        }
    }

    private func compileShader(
        _ shader: GLuint,
        source: String
    ) -> String? {
        source.withCString { cStr in
            var ptr: UnsafePointer<GLchar>? = cStr
            glShaderSource(shader, 1, &ptr, nil)
        }
        glCompileShader(shader)

        var status: GLint = GL_FALSE
        glGetShaderiv(shader, GLenum(GL_COMPILE_STATUS), &status)
        if status == GL_TRUE {
            return nil
        }

        var logLength: GLint = 0
        glGetShaderiv(shader, GLenum(GL_INFO_LOG_LENGTH), &logLength)
        guard logLength > 0 else {
            return "Unknown OpenGL shader compilation error"
        }
        var buffer = [CChar](repeating: 0, count: Int(logLength))
        glGetShaderInfoLog(shader, logLength, nil, &buffer)
        return String(
            decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) },
            as: UTF8.self
        )
    }
}
