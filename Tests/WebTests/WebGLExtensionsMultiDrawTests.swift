import Foundation
import Networking
import Testing

@testable import Web

@Suite("WebGL WEBGL_multi_draw, KHR_parallel_shader_compile, and OES_fbo_render_mipmap")
struct WebGLExtensionsMultiDrawTests {
    private let url = URL(string: "https://example.org/")!

    @Test func extensionDiscoveryAndVersionGating() async throws {
        let page = Page(
            html: """
                <canvas id="c1" width="16" height="16"></canvas>
                <canvas id="c2" width="16" height="16"></canvas>
                <script>
                  const gl1 = document.getElementById("c1").getContext("webgl");
                  const gl2 = document.getElementById("c2").getContext("webgl2");
                  const s1 = gl1.getSupportedExtensions();
                  const s2 = gl2.getSupportedExtensions();

                  const md1 = gl1.getExtension("WEBGL_multi_draw");
                  const md1Again = gl1.getExtension("webgl_multi_draw");
                  const md2 = gl2.getExtension("WEBGL_multi_draw");
                  const khr1 = gl1.getExtension("KHR_parallel_shader_compile");
                  const khr2 = gl2.getExtension("KHR_parallel_shader_compile");
                  const fbo1 = gl1.getExtension("OES_fbo_render_mipmap");
                  const fbo2 = gl2.getExtension("OES_fbo_render_mipmap");

                  const checks = [
                    s1.includes("WEBGL_multi_draw"),
                    s1.includes("KHR_parallel_shader_compile"),
                    s1.includes("OES_fbo_render_mipmap"),
                    s2.includes("WEBGL_multi_draw"),
                    s2.includes("KHR_parallel_shader_compile"),
                    !s2.includes("OES_fbo_render_mipmap"),
                    md1 !== null && md1 === md1Again,
                    md2 !== null,
                    typeof md1.multiDrawArraysWEBGL === "function",
                    typeof md1.multiDrawElementsWEBGL === "function",
                    typeof md1.multiDrawArraysInstancedWEBGL === "function",
                    typeof md1.multiDrawElementsInstancedWEBGL === "function",
                    md1.multiDrawArraysWEBGL.length === 6,
                    md1.multiDrawElementsWEBGL.length === 7,
                    md1.multiDrawArraysInstancedWEBGL.length === 8,
                    md1.multiDrawElementsInstancedWEBGL.length === 9,
                    khr1 !== null && khr1.COMPLETION_STATUS_KHR === 0x91B1,
                    khr2 !== null && khr2.COMPLETION_STATUS_KHR === 0x91B1,
                    fbo1 !== null,
                    fbo2 === null,
                    gl1.getError() === gl1.NO_ERROR,
                    gl2.getError() === gl2.NO_ERROR,
                  ];
                  document.title = checks.every(Boolean) ? "passed" : checks.map((v, i) => v ? "" : i).filter(Boolean).join(",");
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "passed")
    }

    @Test func parallelShaderCompileGatesCompletionStatusInWebGL1AndWebGL2() async throws {
        let page = Page(
            html: """
                <canvas id="c1" width="16" height="16"></canvas>
                <canvas id="c2" width="16" height="16"></canvas>
                <script>
                  function verify(gl, vsSrc, fsSrc) {
                    const vs = gl.createShader(gl.VERTEX_SHADER);
                    gl.shaderSource(vs, vsSrc);
                    gl.compileShader(vs);
                    const fs = gl.createShader(gl.FRAGMENT_SHADER);
                    gl.shaderSource(fs, fsSrc);
                    gl.compileShader(fs);
                    const prog = gl.createProgram();
                    gl.attachShader(prog, vs);
                    gl.attachShader(prog, fs);
                    gl.linkProgram(prog);

                    // Before enabling KHR_parallel_shader_compile: INVALID_ENUM + null
                    const sBefore = gl.getShaderParameter(vs, 0x91B1);
                    const errSBefore = gl.getError();
                    const pBefore = gl.getProgramParameter(prog, 0x91B1);
                    const errPBefore = gl.getError();

                    const ext = gl.getExtension("KHR_parallel_shader_compile");
                    const sAfter = gl.getShaderParameter(vs, ext.COMPLETION_STATUS_KHR);
                    const errSAfter = gl.getError();
                    const pAfter = gl.getProgramParameter(prog, ext.COMPLETION_STATUS_KHR);
                    const errPAfter = gl.getError();

                    return (
                      sBefore === null &&
                      errSBefore === gl.INVALID_ENUM &&
                      pBefore === null &&
                      errPBefore === gl.INVALID_ENUM &&
                      sAfter === true &&
                      errSAfter === gl.NO_ERROR &&
                      pAfter === true &&
                      errPAfter === gl.NO_ERROR
                    );
                  }

                  const gl1 = document.getElementById("c1").getContext("webgl");
                  const gl2 = document.getElementById("c2").getContext("webgl2");
                  const ok1 = verify(
                    gl1,
                    "attribute vec2 p; void main(){ gl_Position = vec4(p, 0.0, 1.0); }",
                    "precision mediump float; void main(){ gl_FragColor = vec4(1.0); }"
                  );
                  const ok2 = verify(
                    gl2,
                    "#version 300 es\\nin vec2 p; void main(){ gl_Position = vec4(p, 0.0, 1.0); }",
                    "#version 300 es\\nprecision mediump float; out vec4 o; void main(){ o = vec4(1.0); }"
                  );
                  document.title = (ok1 && ok2) ? "passed" : (ok1 + "," + ok2);
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "passed")
    }

    @Test func fboRenderMipmapGatesNonZeroLevelInWebGL1AndAllowsCoreInWebGL2() async throws {
        let page = Page(
            html: """
                <canvas id="c1" width="16" height="16"></canvas>
                <canvas id="c2" width="16" height="16"></canvas>
                <script>
                  const gl1 = document.getElementById("c1").getContext("webgl");
                  const tex1 = gl1.createTexture();
                  gl1.bindTexture(gl1.TEXTURE_2D, tex1);
                  gl1.texImage2D(gl1.TEXTURE_2D, 0, gl1.RGBA, 8, 8, 0, gl1.RGBA, gl1.UNSIGNED_BYTE, null);
                  gl1.texImage2D(gl1.TEXTURE_2D, 1, gl1.RGBA, 4, 4, 0, gl1.RGBA, gl1.UNSIGNED_BYTE, null);
                  const fbo1 = gl1.createFramebuffer();
                  gl1.bindFramebuffer(gl1.FRAMEBUFFER, fbo1);

                  // WebGL 1 without OES_fbo_render_mipmap: level 1 -> INVALID_VALUE
                  gl1.framebufferTexture2D(gl1.FRAMEBUFFER, gl1.COLOR_ATTACHMENT0, gl1.TEXTURE_2D, tex1, 1);
                  const errBefore = gl1.getError();

                  // Enable OES_fbo_render_mipmap: level 1 succeeds and renders green
                  const ext = gl1.getExtension("OES_fbo_render_mipmap");
                  gl1.framebufferTexture2D(gl1.FRAMEBUFFER, gl1.COLOR_ATTACHMENT0, gl1.TEXTURE_2D, tex1, 1);
                  const errAfter = gl1.getError();
                  const status1 = gl1.checkFramebufferStatus(gl1.FRAMEBUFFER);
                  gl1.viewport(0, 0, 4, 4);
                  gl1.clearColor(0.0, 1.0, 0.0, 1.0);
                  gl1.clear(gl1.COLOR_BUFFER_BIT);
                  const px1 = new Uint8Array(4);
                  gl1.readPixels(1, 1, 1, 1, gl1.RGBA, gl1.UNSIGNED_BYTE, px1);

                  // Negative level is still INVALID_VALUE even with extension
                  gl1.framebufferTexture2D(gl1.FRAMEBUFFER, gl1.COLOR_ATTACHMENT0, gl1.TEXTURE_2D, tex1, -1);
                  const errNeg = gl1.getError();

                  // WebGL 2 supports level 1 natively without extension
                  const gl2 = document.getElementById("c2").getContext("webgl2");
                  const tex2 = gl2.createTexture();
                  gl2.bindTexture(gl2.TEXTURE_2D, tex2);
                  gl2.texImage2D(gl2.TEXTURE_2D, 0, gl2.RGBA8, 8, 8, 0, gl2.RGBA, gl2.UNSIGNED_BYTE, null);
                  gl2.texImage2D(gl2.TEXTURE_2D, 1, gl2.RGBA8, 4, 4, 0, gl2.RGBA, gl2.UNSIGNED_BYTE, null);
                  const fbo2 = gl2.createFramebuffer();
                  gl2.bindFramebuffer(gl2.FRAMEBUFFER, fbo2);
                  gl2.framebufferTexture2D(gl2.FRAMEBUFFER, gl2.COLOR_ATTACHMENT0, gl2.TEXTURE_2D, tex2, 1);
                  const err2 = gl2.getError();
                  const status2 = gl2.checkFramebufferStatus(gl2.FRAMEBUFFER);

                  const checks = [
                    errBefore === gl1.INVALID_VALUE,
                    ext !== null,
                    errAfter === gl1.NO_ERROR,
                    status1 === gl1.FRAMEBUFFER_COMPLETE,
                    px1[0] === 0 && px1[1] === 255 && px1[2] === 0 && px1[3] === 255,
                    errNeg === gl1.INVALID_VALUE,
                    err2 === gl2.NO_ERROR,
                    status2 === gl2.FRAMEBUFFER_COMPLETE,
                  ];
                  document.title = checks.every(Boolean) ? "passed" : checks.map((v, i) => v ? "" : i).filter(Boolean).join(",");
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "passed")
    }

    @Test func multiDrawArraysElementsAndInstancedRenderAndValidatePerKhronosSpec() async throws {
        let page = Page(
            html: """
                <canvas id="gl" width="32" height="16"></canvas>
                <script>
                  const canvas = document.getElementById("gl");
                  const gl = canvas.getContext("webgl2", { antialias: false, preserveDrawingBuffer: true });
                  const ext = gl.getExtension("WEBGL_multi_draw");

                  const vs = gl.createShader(gl.VERTEX_SHADER);
                  gl.shaderSource(vs, `#version 300 es
                    in vec2 aPos;
                    in float aOffsetX;
                    void main() {
                      gl_Position = vec4(aPos.x + aOffsetX, aPos.y, 0.0, 1.0);
                    }
                  `);
                  gl.compileShader(vs);
                  const fs = gl.createShader(gl.FRAGMENT_SHADER);
                  gl.shaderSource(fs, `#version 300 es
                    precision mediump float;
                    uniform vec4 uColor;
                    out vec4 outColor;
                    void main() { outColor = uColor; }
                  `);
                  gl.compileShader(fs);
                  const prog = gl.createProgram();
                  gl.attachShader(prog, vs);
                  gl.attachShader(prog, fs);
                  gl.linkProgram(prog);
                  gl.useProgram(prog);
                  const uColor = gl.getUniformLocation(prog, "uColor");

                  // Two non-overlapping quads: left half [-1, 0], right half [0, 1]
                  const verts = new Float32Array([
                    // Quad 0 (vertices 0..5): left half
                    -1, -1,  0, -1,  0,  1,
                    -1, -1,  0,  1, -1,  1,
                    // Quad 1 (vertices 6..11): right half
                     0, -1,  1, -1,  1,  1,
                     0, -1,  1,  1,  0,  1,
                  ]);
                  const vbo = gl.createBuffer();
                  gl.bindBuffer(gl.ARRAY_BUFFER, vbo);
                  gl.bufferData(gl.ARRAY_BUFFER, verts, gl.STATIC_DRAW);
                  const aPos = gl.getAttribLocation(prog, "aPos");
                  gl.enableVertexAttribArray(aPos);
                  gl.vertexAttribPointer(aPos, 2, gl.FLOAT, false, 0, 0);

                  const aOffsetX = gl.getAttribLocation(prog, "aOffsetX");
                  gl.disableVertexAttribArray(aOffsetX);
                  gl.vertexAttrib1f(aOffsetX, 0.0);

                  function pixel(x, y) {
                    const p = new Uint8Array(4);
                    gl.readPixels(x, y, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, p);
                    return p;
                  }

                  // 1. multiDrawArraysWEBGL with non-zero offsets into Int32Array & plain Array
                  gl.clearColor(0, 0, 0, 1);
                  gl.clear(gl.COLOR_BUFFER_BIT);
                  gl.uniform4f(uColor, 1, 0, 0, 1);
                  ext.multiDrawArraysWEBGL(
                    gl.TRIANGLES,
                    new Int32Array([99, 0, 6]), 1,
                    [99, 6, 6], 1,
                    2
                  );
                  const errArrays = gl.getError();
                  const pLeft1 = pixel(8, 8);
                  const pRight1 = pixel(24, 8);

                  // 2. multiDrawElementsWEBGL drawing both quads via index buffer
                  const indices = new Uint16Array([0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]);
                  const ebo = gl.createBuffer();
                  gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, ebo);
                  gl.bufferData(gl.ELEMENT_ARRAY_BUFFER, indices, gl.STATIC_DRAW);
                  gl.clear(gl.COLOR_BUFFER_BIT);
                  gl.uniform4f(uColor, 0, 1, 0, 1);
                  ext.multiDrawElementsWEBGL(
                    gl.TRIANGLES,
                    new Int32Array([6, 6]), 0,
                    gl.UNSIGNED_SHORT,
                    new Int32Array([0, 12]), 0,
                    2
                  );
                  const errElems = gl.getError();
                  const pLeft2 = pixel(8, 8);
                  const pRight2 = pixel(24, 8);

                  // 3. multiDrawArraysInstancedWEBGL + multiDrawElementsInstancedWEBGL
                  const instOffsets = new Float32Array([0.0, 1.0]);
                  const instBuf = gl.createBuffer();
                  gl.bindBuffer(gl.ARRAY_BUFFER, instBuf);
                  gl.bufferData(gl.ARRAY_BUFFER, instOffsets, gl.STATIC_DRAW);
                  gl.enableVertexAttribArray(aOffsetX);
                  gl.vertexAttribPointer(aOffsetX, 1, gl.FLOAT, false, 0, 0);
                  gl.vertexAttribDivisor(aOffsetX, 1);

                  gl.clear(gl.COLOR_BUFFER_BIT);
                  gl.uniform4f(uColor, 0, 0, 1, 1);
                  ext.multiDrawArraysInstancedWEBGL(
                    gl.TRIANGLES,
                    new Int32Array([0]), 0,
                    new Int32Array([6]), 0,
                    new Int32Array([2]), 0,
                    1
                  );
                  const errArrInst = gl.getError();
                  const pLeft3 = pixel(8, 8);
                  const pRight3 = pixel(24, 8);

                  gl.clear(gl.COLOR_BUFFER_BIT);
                  gl.uniform4f(uColor, 1, 1, 0, 1);
                  ext.multiDrawElementsInstancedWEBGL(
                    gl.TRIANGLES,
                    new Int32Array([6]), 0,
                    gl.UNSIGNED_SHORT,
                    new Int32Array([0]), 0,
                    new Int32Array([2]), 0,
                    1
                  );
                  const errElemInst = gl.getError();
                  const pLeft4 = pixel(8, 8);
                  const pRight4 = pixel(24, 8);

                  // 4. Khronos validation: negative drawcount, OOB offset, invalid mode/type, atomic negative item
                  gl.clear(gl.COLOR_BUFFER_BIT);
                  gl.uniform4f(uColor, 1, 1, 1, 1);

                  ext.multiDrawArraysWEBGL(gl.TRIANGLES, [0], 0, [6], 0, -1);
                  const errNegDrawcount = gl.getError();

                  ext.multiDrawArraysWEBGL(gl.TRIANGLES, [0], 1, [6], 0, 1);
                  const errOob = gl.getError();

                  ext.multiDrawArraysWEBGL(0x9999, [0], 0, [6], 0, 1);
                  const errBadMode = gl.getError();

                  ext.multiDrawElementsWEBGL(gl.TRIANGLES, [6], 0, gl.FLOAT, [0], 0, 1);
                  const errBadType = gl.getError();

                  // Atomic validation: second draw has negative count -> neither draw executes
                  ext.multiDrawArraysWEBGL(gl.TRIANGLES, [0, 6], 0, [6, -1], 0, 2);
                  const errAtomic = gl.getError();
                  const pAfterAtomic = pixel(8, 8);

                  // drawcount === 0 with valid offset is a valid no-op
                  ext.multiDrawArraysWEBGL(gl.TRIANGLES, [0], 1, [6], 1, 0);
                  const errZero = gl.getError();

                  const checks = [
                    errArrays === gl.NO_ERROR,
                    pLeft1[0] === 255 && pLeft1[1] === 0 && pRight1[0] === 255 && pRight1[1] === 0,
                    errElems === gl.NO_ERROR,
                    pLeft2[1] === 255 && pRight2[1] === 255,
                    errArrInst === gl.NO_ERROR,
                    pLeft3[2] === 255 && pRight3[2] === 255,
                    errElemInst === gl.NO_ERROR,
                    pLeft4[0] === 255 && pLeft4[1] === 255 && pRight4[0] === 255 && pRight4[1] === 255,
                    errNegDrawcount === gl.INVALID_VALUE,
                    errOob === gl.INVALID_VALUE,
                    errBadMode === gl.INVALID_ENUM,
                    errBadType === gl.INVALID_ENUM,
                    errAtomic === gl.INVALID_VALUE,
                    pAfterAtomic[0] === 0 && pAfterAtomic[1] === 0 && pAfterAtomic[2] === 0,
                    errZero === gl.NO_ERROR,
                  ];
                  document.title = checks.every(Boolean) ? "passed" : checks.map((v, i) => v ? "" : i).filter(Boolean).join(",");
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "passed")
    }
}
