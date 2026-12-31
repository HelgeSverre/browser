import CoreGraphics
import Foundation
import Graphics
import ImageIO
import Layout
import Networking
import Testing

@testable import Web

@Suite struct WebGLTests {
    private let url = URL(string: "https://example.org/")!

    private static func readPixel(_ image: CGImage, x: Int, y: Int) -> (
        r: UInt8, g: UInt8, b: UInt8, a: UInt8
    ) {
        let width = image.width
        let height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )
        if let space = CGColorSpace(name: CGColorSpace.sRGB) {
            pixels.withUnsafeMutableBytes { raw in
                if let cg = CGContext(
                    data: raw.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: space,
                    bitmapInfo: bitmapInfo.rawValue
                ) {
                    cg.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                }
            }
        }
        let offset = (y * width + x) * 4
        return (pixels[offset], pixels[offset + 1], pixels[offset + 2], pixels[offset + 3])
    }

    @Test func contextCreationAttributesSingleContextModeResizeAndCapabilities() async throws {
        let page = Page(
            html: """
                <canvas id="c1" width="64" height="48"></canvas>
                <canvas id="c2" width="32" height="24"></canvas>
                <canvas id="c3" width="16" height="16"></canvas>
                <script>
                  const c1 = document.getElementById("c1");
                  const c2 = document.getElementById("c2");
                  const c3 = document.getElementById("c3");

                  const gl1 = c1.getContext("webgl", { alpha: true, depth: true, stencil: true, antialias: false, preserveDrawingBuffer: true });
                  const gl1Same = c1.getContext("experimental-webgl");
                  const c1As2d = c1.getContext("2d");
                  const c1AsGl2 = c1.getContext("webgl2");

                  const gl2 = c2.getContext("webgl2", { alpha: false, preserveDrawingBuffer: true });
                  const gl2Same = c2.getContext("webgl2");
                  const c2As2d = c2.getContext("2d");
                  const c2AsGl1 = c2.getContext("webgl");

                  const ctx2d = c3.getContext("2d");
                  const c3AsGl2 = c3.getContext("webgl2");

                  const attrs1 = gl1.getContextAttributes();
                  const attrs2 = gl2.getContextAttributes();

                  // Resize updates drawingBufferWidth/Height synchronously.
                  const sizeBefore = gl2.drawingBufferWidth + "x" + gl2.drawingBufferHeight;
                  c2.width = 80;
                  c2.height = 40;
                  const sizeAfter = gl2.drawingBufferWidth + "x" + gl2.drawingBufferHeight;

                  // Capabilities & shader precision format.
                  const prec = gl2.getShaderPrecisionFormat(gl2.FRAGMENT_SHADER, gl2.HIGH_FLOAT);
                  const vp = gl2.getParameter(gl2.VIEWPORT);
                  const maxDims = gl2.getParameter(gl2.MAX_VIEWPORT_DIMS);
                  const clearCol = gl2.getParameter(gl2.COLOR_CLEAR_VALUE);
                  const mask = gl2.getParameter(gl2.COLOR_WRITEMASK);

                  // Constants on constructors and prototypes.
                  const constOk =
                    WebGLRenderingContext.ARRAY_BUFFER === 0x8892 &&
                    WebGLRenderingContext.prototype.TRIANGLES === 4 &&
                    WebGL2RenderingContext.RGBA8 === 0x8058 &&
                    gl2.UNIFORM_BUFFER === 0x8A11;

                  document.title = [
                    gl1 instanceof WebGLRenderingContext,
                    gl1 === gl1Same,
                    c1As2d === null,
                    c1AsGl2 === null,
                    gl2 instanceof WebGL2RenderingContext,
                    gl2 === gl2Same,
                    c2As2d === null,
                    c2AsGl1 === null,
                    c3AsGl2 === null,
                    gl1.canvas === c1,
                    attrs1.alpha,
                    attrs1.stencil,
                    attrs1.antialias,
                    attrs1.preserveDrawingBuffer,
                    attrs2.alpha,
                    attrs2.xrCompatible,
                    sizeBefore,
                    sizeAfter,
                    gl1.getParameter(gl1.VERSION).startsWith("WebGL 1.0"),
                    gl1.getParameter(gl1.SHADING_LANGUAGE_VERSION),
                    gl2.getParameter(gl2.VERSION).startsWith("WebGL 2.0"),
                    gl2.getParameter(gl2.SHADING_LANGUAGE_VERSION),
                    prec instanceof WebGLShaderPrecisionFormat,
                    prec.precision,
                    prec.rangeMin,
                    prec.rangeMax,
                    vp instanceof Int32Array && vp.length === 4 && vp[2] === 80 && vp[3] === 40,
                    maxDims instanceof Int32Array && maxDims[0] >= 1024,
                    clearCol instanceof Float32Array && clearCol.length === 4,
                    Array.isArray(mask) && mask.length === 4 && mask[0] === true,
                    gl2.getParameter(gl2.MAX_TEXTURE_SIZE) >= 1024,
                    gl2.getParameter(gl2.MAX_VERTEX_UNIFORM_VECTORS) >= 128,
                    gl2.getParameter(gl2.MAX_UNIFORM_BUFFER_BINDINGS) >= 12,
                    constOk,
                    gl1.getError(),
                    gl2.getError()
                  ].join("|");
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == [
                    "true", "true", "true", "true",
                    "true", "true", "true", "true", "true",
                    "true",
                    "true", "true", "false", "true",
                    "false", "false",
                    "32x24", "80x40",
                    "true", "WebGL GLSL ES 1.00",
                    "true", "WebGL GLSL ES 3.00",
                    "true", "23", "127", "127",
                    "true", "true", "true", "true",
                    "true", "true", "true",
                    "true", "0", "0",
                ].joined(separator: "|")
        )
    }

    @Test func constantsAreFixedEnumerablePropertiesOfTheInterfaceAndItsPrototype() async throws {
        let page = Page(
            html: """
                <script>
                  const results = [];
                  for (const type of [WebGLRenderingContext, WebGL2RenderingContext]) {
                    for (const object of [type, type.prototype]) {
                      const keys = Object.keys(object);
                      const { value, writable, enumerable, configurable } =
                        Object.getOwnPropertyDescriptor(object, 'TRIANGLES');
                      object.LINES = 9;
                      results.push(
                        value, writable, enumerable, configurable, object.LINES, delete object.POINTS,
                        keys[0], keys.includes('READ_BUFFER'), new Set(keys).size === keys.length
                      );
                    }
                  }
                  document.title = results.join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        let common = "4,false,true,false,1,false,DEPTH_BUFFER_BIT"
        let webGL1 = common + ",false,true"
        let webGL2 = common + ",true,true"
        #expect(page.title == [webGL1, webGL1, webGL2, webGL2].joined(separator: ","))
    }

    @Test func webGL1TriangleRendersToReadPixelsToDataURL2DCanvasAndPageLayout() async throws {
        let page = Page(
            html: """
                <style>body{margin:0}canvas{display:block}</style>
                <canvas id="gl" width="32" height="32"></canvas>
                <canvas id="out2d" width="32" height="32"></canvas>
                <script>
                  const canvas = document.getElementById("gl");
                  const gl = canvas.getContext("webgl", { antialias: false, preserveDrawingBuffer: true });

                  const vsSource = `
                    attribute vec2 aPos;
                    void main() {
                      gl_Position = vec4(aPos, 0.0, 1.0);
                    }
                  `;
                  const fsSource = `
                    precision mediump float;
                    uniform vec4 uColor;
                    void main() {
                      gl_FragColor = uColor;
                    }
                  `;

                  function compile(type, src) {
                    const s = gl.createShader(type);
                    gl.shaderSource(s, src);
                    gl.compileShader(s);
                    if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) {
                      throw new Error("shader: " + gl.getShaderInfoLog(s));
                    }
                    return s;
                  }

                  const vs = compile(gl.VERTEX_SHADER, vsSource);
                  const fs = compile(gl.FRAGMENT_SHADER, fsSource);
                  const sourceRoundtrip = gl.getShaderSource(vs) === vsSource;

                  // Invalid shader fails compile status cleanly without throwing.
                  const bad = gl.createShader(gl.FRAGMENT_SHADER);
                  gl.shaderSource(bad, "#version 300 es\\nvoid main() {}");
                  gl.compileShader(bad);
                  const badStatus = gl.getShaderParameter(bad, gl.COMPILE_STATUS);
                  const badLogNonEmpty = gl.getShaderInfoLog(bad).length > 0;

                  const prog = gl.createProgram();
                  gl.attachShader(prog, vs);
                  gl.attachShader(prog, fs);
                  gl.linkProgram(prog);
                  const linked = gl.getProgramParameter(prog, gl.LINK_STATUS);
                  const attached = gl.getAttachedShaders(prog);
                  gl.useProgram(prog);
                  const currentProgSame = gl.getParameter(gl.CURRENT_PROGRAM) === prog;

                  // Full-screen triangle covering the bottom-left & center, leaving top-right corner clear.
                  const verts = new Float32Array([
                    -1.0, -1.0,
                     1.0, -1.0,
                    -1.0,  1.0
                  ]);
                  const buf = gl.createBuffer();
                  gl.bindBuffer(gl.ARRAY_BUFFER, buf);
                  gl.bufferData(gl.ARRAY_BUFFER, verts, gl.STATIC_DRAW);
                  const bufSame = gl.getParameter(gl.ARRAY_BUFFER_BINDING) === buf;

                  const loc = gl.getAttribLocation(prog, "aPos");
                  gl.enableVertexAttribArray(loc);
                  gl.vertexAttribPointer(loc, 2, gl.FLOAT, false, 0, 0);

                  const uColor = gl.getUniformLocation(prog, "uColor");
                  gl.uniform4f(uColor, 1.0, 0.0, 0.0, 1.0);

                  gl.viewport(0, 0, 32, 32);
                  gl.clearColor(0.0, 0.0, 1.0, 1.0);
                  gl.clear(gl.COLOR_BUFFER_BIT);
                  gl.drawArrays(gl.TRIANGLES, 0, 3);

                  // Read bottom-left pixel (x=4, y=4 in GL bottom-up coords -> inside red triangle)
                  // and top-right pixel (x=28, y=28 in GL bottom-up coords -> blue background).
                  const pxTri = new Uint8Array(4);
                  const pxBg = new Uint8Array(4);
                  gl.readPixels(4, 4, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, pxTri);
                  gl.readPixels(28, 28, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, pxBg);

                  // Copy WebGL canvas into 2D canvas via drawImage.
                  const out2d = document.getElementById("out2d");
                  const ctx2d = out2d.getContext("2d");
                  ctx2d.drawImage(canvas, 0, 0);
                  // In 2D top-down coordinates: (4, 28) is bottom-left (red), (28, 4) is top-right (blue).
                  const d2Tri = Array.from(ctx2d.getImageData(4, 28, 1, 1).data).join(",");
                  const d2Bg = Array.from(ctx2d.getImageData(28, 4, 1, 1).data).join(",");

                  const dataUrl = canvas.toDataURL();
                  canvas.setAttribute("data-png", dataUrl);

                  document.title = [
                    sourceRoundtrip,
                    badStatus,
                    badLogNonEmpty,
                    linked,
                    attached.length === 2 && attached[0] === vs && attached[1] === fs,
                    currentProgSame,
                    bufSame,
                    Array.from(pxTri).join(","),
                    Array.from(pxBg).join(","),
                    d2Tri,
                    d2Bg,
                    dataUrl.startsWith("data:image/png;base64,"),
                    gl.getError()
                  ].join("|");
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == [
                    "true", "false", "true", "true", "true", "true", "true",
                    "255,0,0,255", "0,0,255,255",
                    "255,0,0,255", "0,0,255,255",
                    "true", "0",
                ].joined(separator: "|")
        )

        // Verify decoded PNG from canvas.toDataURL().
        let glNode = try #require(page.document.descendants.first { $0["id"] == "gl" })
        let encoded = try #require(glNode["data-png"])
        let prefix = "data:image/png;base64,"
        let pngData = try #require(Data(base64Encoded: String(encoded.dropFirst(prefix.count))))
        let src = try #require(CGImageSourceCreateWithData(pngData as CFData, nil))
        let pngImage = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        #expect(pngImage.width == 32 && pngImage.height == 32)
        let pngTri = Self.readPixel(pngImage, x: 4, y: 28)
        let pngBg = Self.readPixel(pngImage, x: 28, y: 4)
        #expect(pngTri.r == 255 && pngTri.g == 0 && pngTri.b == 0 && pngTri.a == 255)
        #expect(pngBg.r == 0 && pngBg.g == 0 && pngBg.b == 255 && pngBg.a == 255)

        // Verify Page.layout DisplayList contains the rendered WebGL CGImage with matching pixels.
        let layoutResult = page.layout(viewport: CGSize(width: 100, height: 100))
        let displayImages: [CGImage] = layoutResult.displayList.commands.compactMap {
            if case .image(let img, _, _) = $0 { return img }
            return nil
        }
        #expect(displayImages.count == 2)
        let glDisplayImage = try #require(displayImages.first)
        let dispTri = Self.readPixel(glDisplayImage, x: 4, y: 28)
        let dispBg = Self.readPixel(glDisplayImage, x: 28, y: 4)
        #expect(dispTri.r == 255 && dispTri.g == 0 && dispTri.b == 0 && dispTri.a == 255)
        #expect(dispBg.r == 0 && dispBg.g == 0 && dispBg.b == 255 && dispBg.a == 255)
    }

    @Test func webGL2VAOUBOInstancingTexturesFlipYClearBufferBlitAndReadPixelsOffset() async throws {
        let page = Page(
            html: """
                <title>pending</title>
                <canvas id="gl2" width="16" height="16"></canvas>
                <canvas id="texSrc" width="2" height="2"></canvas>
                <script>
                  (async () => {
                    const canvas = document.getElementById("gl2");
                    const gl = canvas.getContext("webgl2", { antialias: false, preserveDrawingBuffer: true });

                    function compile(type, src) {
                      const s = gl.createShader(type);
                      gl.shaderSource(s, src);
                      gl.compileShader(s);
                      if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) {
                        throw new Error("shader: " + gl.getShaderInfoLog(s));
                      }
                      return s;
                    }

                    function link(vsSrc, fsSrc) {
                      const p = gl.createProgram();
                      gl.attachShader(p, compile(gl.VERTEX_SHADER, vsSrc));
                      gl.attachShader(p, compile(gl.FRAGMENT_SHADER, fsSrc));
                      gl.linkProgram(p);
                      if (!gl.getProgramParameter(p, gl.LINK_STATUS)) {
                        throw new Error("link: " + gl.getProgramInfoLog(p));
                      }
                      return p;
                    }

                    // 1. VAO + UBO + drawArraysInstanced (draws 2 colored quads on left & right halves).
                    const instProg = link(
                      `#version 300 es
                       layout(location = 0) in vec2 aPos;
                       layout(location = 1) in vec2 aOffset;
                       layout(std140) uniform TintBlock {
                         vec4 uTint;
                       };
                       out vec4 vColor;
                       void main() {
                         gl_Position = vec4(aPos + aOffset, 0.0, 1.0);
                         vColor = (gl_InstanceID == 0) ? uTint : vec4(0.0, 1.0, 0.0, 1.0);
                       }`,
                      `#version 300 es
                       precision highp float;
                       in vec4 vColor;
                       out vec4 outColor;
                       void main() {
                         outColor = vColor;
                       }`
                    );

                    const vao = gl.createVertexArray();
                    gl.bindVertexArray(vao);
                    const vaoBound = gl.getParameter(gl.VERTEX_ARRAY_BINDING) === vao;

                    // Quad covering [-1, 0] x [-1, 1]
                    const quadBuf = gl.createBuffer();
                    gl.bindBuffer(gl.ARRAY_BUFFER, quadBuf);
                    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([
                      -1, -1,  0, -1,  -1, 1,
                       0, -1,  0,  1,  -1, 1
                    ]), gl.STATIC_DRAW);
                    gl.enableVertexAttribArray(0);
                    gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);

                    // Per-instance X offset: instance 0 at +0, instance 1 at +1 (right half)
                    const offBuf = gl.createBuffer();
                    gl.bindBuffer(gl.ARRAY_BUFFER, offBuf);
                    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([0, 0, 1, 0]), gl.STATIC_DRAW);
                    gl.enableVertexAttribArray(1);
                    gl.vertexAttribPointer(1, 2, gl.FLOAT, false, 0, 0);
                    gl.vertexAttribDivisor(1, 1);

                    // UBO bound to binding point 2
                    const blockIndex = gl.getUniformBlockIndex(instProg, "TintBlock");
                    gl.uniformBlockBinding(instProg, blockIndex, 2);
                    const ubo = gl.createBuffer();
                    gl.bindBufferBase(gl.UNIFORM_BUFFER, 2, ubo);
                    gl.bufferData(gl.UNIFORM_BUFFER, new Float32Array([0.0, 0.0, 1.0, 1.0]), gl.STATIC_DRAW);

                    gl.useProgram(instProg);
                    gl.viewport(0, 0, 16, 16);
                    gl.clearBufferfv(gl.COLOR, 0, new Float32Array([0, 0, 0, 1]));
                    gl.drawArraysInstanced(gl.TRIANGLES, 0, 6, 2);

                    // Read both halves using dstOffset into a single Uint8Array.
                    const instOut = new Uint8Array(8);
                    gl.readPixels(4, 8, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, instOut, 0);
                    gl.readPixels(12, 8, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, instOut, 4);

                    // 2. FBO + texStorage2D + texSubImage2D + blitFramebuffer.
                    const fbo = gl.createFramebuffer();
                    gl.bindFramebuffer(gl.FRAMEBUFFER, fbo);
                    const fboTex = gl.createTexture();
                    gl.bindTexture(gl.TEXTURE_2D, fboTex);
                    gl.texStorage2D(gl.TEXTURE_2D, 1, gl.RGBA8, 16, 16);
                    gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, fboTex, 0);
                    const fboStatus = gl.checkFramebufferStatus(gl.FRAMEBUFFER) === gl.FRAMEBUFFER_COMPLETE;
                    gl.clearBufferfv(gl.COLOR, 0, new Float32Array([1.0, 1.0, 0.0, 1.0]));

                    gl.bindFramebuffer(gl.READ_FRAMEBUFFER, fbo);
                    gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, null);
                    gl.blitFramebuffer(0, 0, 16, 16, 0, 0, 16, 16, gl.COLOR_BUFFER_BIT, gl.NEAREST);
                    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
                    const blitPx = new Uint8Array(4);
                    gl.readPixels(8, 8, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, blitPx);

                    // 3. Sampling textures uploaded from ImageData (with UNPACK_FLIP_Y_WEBGL),
                    //    HTMLCanvasElement, and ImageBitmap.
                    const texProg = link(
                      `#version 300 es
                       layout(location = 0) in vec2 aPos;
                       out vec2 vUv;
                       void main() {
                         gl_Position = vec4(aPos, 0.0, 1.0);
                         vUv = aPos * 0.5 + 0.5;
                       }`,
                      `#version 300 es
                       precision highp float;
                       uniform sampler2D uTex;
                       in vec2 vUv;
                       out vec4 outColor;
                       void main() {
                         outColor = texture(uTex, vUv);
                       }`
                    );

                    const fsVao = gl.createVertexArray();
                    gl.bindVertexArray(fsVao);
                    const fsBuf = gl.createBuffer();
                    gl.bindBuffer(gl.ARRAY_BUFFER, fsBuf);
                    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([
                      -1, -1,  1, -1,  -1, 1,
                       1, -1,  1,  1,  -1, 1
                    ]), gl.STATIC_DRAW);
                    gl.enableVertexAttribArray(0);
                    gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);

                    const sampleTex = gl.createTexture();
                    gl.activeTexture(gl.TEXTURE0);
                    gl.bindTexture(gl.TEXTURE_2D, sampleTex);
                    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
                    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
                    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
                    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);

                    gl.useProgram(texProg);
                    gl.uniform1i(gl.getUniformLocation(texProg, "uTex"), 0);

                    function drawAndReadTopBottom() {
                      gl.drawArrays(gl.TRIANGLES, 0, 6);
                      const bot = new Uint8Array(4);
                      const top = new Uint8Array(4);
                      gl.readPixels(8, 2, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, bot);
                      gl.readPixels(8, 13, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, top);
                      return Array.from(top).join(",") + "/" + Array.from(bot).join(",");
                    }

                    // 3a. ImageData: top row = red, bottom row = green.
                    const imgData = new ImageData(new Uint8ClampedArray([
                      255, 0, 0, 255,   255, 0, 0, 255,
                      0, 255, 0, 255,   0, 255, 0, 255
                    ]), 2, 2);
                    gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, false);
                    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, imgData);
                    const noFlip = drawAndReadTopBottom(); // top=green (v=1), bottom=red (v=0)

                    gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, true);
                    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, imgData);
                    const withFlip = drawAndReadTopBottom(); // top=red (v=1), bottom=green (v=0)

                    // 3b. HTMLCanvasElement source (filled magenta).
                    const texCanvas = document.getElementById("texSrc");
                    const tctx = texCanvas.getContext("2d");
                    tctx.fillStyle = "#ff00ff";
                    tctx.fillRect(0, 0, 2, 2);
                    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, texCanvas);
                    const fromCanvas = drawAndReadTopBottom();

                    // 3c. ImageBitmap source (solid cyan).
                    const bmData = new ImageData(new Uint8ClampedArray([0, 255, 255, 255]), 1, 1);
                    const bitmap = await createImageBitmap(bmData);
                    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, bitmap);
                    const fromBitmap = drawAndReadTopBottom();
                    bitmap.close();

                    document.title = [
                      vaoBound,
                      Array.from(instOut).join(","),
                      fboStatus,
                      Array.from(blitPx).join(","),
                      noFlip,
                      withFlip,
                      fromCanvas,
                      fromBitmap,
                      gl.getError()
                    ].join("|");
                  })();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == [
                    "true",
                    "0,0,255,255,0,255,0,255",
                    "true",
                    "255,255,0,255",
                    "0,255,0,255/255,0,0,255",
                    "255,0,0,255/0,255,0,255",
                    "255,0,255,255/255,0,255,255",
                    "0,255,255,255/0,255,255,255",
                    "0",
                ].joined(separator: "|")
        )
    }

    @Test func extensionsContextLossRestoreAndPreserveDrawingBufferLifecycle() async throws {
        let page = Page(
            html: """
                <canvas id="c" width="8" height="8"></canvas>
                <script>
                  const c = document.getElementById("c");
                  const gl = c.getContext("webgl2", { preserveDrawingBuffer: false, antialias: false });

                  const supported = gl.getSupportedExtensions();
                  const hasLose = supported.includes("WEBGL_lose_context");
                  const unsupported = gl.getExtension("NON_EXISTENT_EXT_12345");

                  const aniso = gl.getExtension("EXT_texture_filter_anisotropic");
                  const anisoSame = gl.getExtension("ext_texture_filter_anisotropic") === aniso;
                  const maxAniso = aniso ? gl.getParameter(aniso.MAX_TEXTURE_MAX_ANISOTROPY_EXT) : 0;

                  const synthetic = new WebGLContextEvent("webglcontextlost", { statusMessage: "simulated" });
                  const syntheticOk = synthetic instanceof Event &&
                    synthetic instanceof WebGLContextEvent &&
                    synthetic.statusMessage === "simulated";

                  const events = [];
                  c.addEventListener("webglcontextlost", (e) => {
                    e.preventDefault();
                    events.push("lost:" + (e instanceof WebGLContextEvent) + ":" + gl.isContextLost());
                  });
                  c.addEventListener("webglcontextrestored", (e) => {
                    events.push("restored:" + (e instanceof WebGLContextEvent) + ":" + gl.isContextLost());
                  });

                  const loseExt = gl.getExtension("WEBGL_lose_context");
                  loseExt.loseContext();
                  const lostError = gl.getError();
                  const lostSecondError = gl.getError();
                  loseExt.restoreContext();

                  // Clear drawing buffer to green before presentation.
                  gl.clearColor(0, 1, 0, 1);
                  gl.clear(gl.COLOR_BUFFER_BIT);
                  const beforePresent = new Uint8Array(4);
                  gl.readPixels(0, 0, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, beforePresent);

                  document.title = [
                    hasLose,
                    unsupported === null,
                    aniso !== null,
                    anisoSame,
                    maxAniso >= 1,
                    syntheticOk,
                    events.join(","),
                    lostError === gl.CONTEXT_LOST_WEBGL,
                    lostSecondError === gl.NO_ERROR,
                    Array.from(beforePresent).join(",")
                  ].join("|");
                </script>
                """,
            url: url
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "true|true|true|true|true|true|lost:true:true,restored:true:false|true|true|0,255,0,255"
        )

        func displayedPixel() throws -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
            let result = page.layout(viewport: CGSize(width: 40, height: 40))
            let image = try #require(
                result.displayList.commands.compactMap {
                    if case .image(let img, _, _) = $0 { return img }
                    return nil
                }.first
            )
            return Self.readPixel(image, x: 0, y: 0)
        }
        let first = try displayedPixel()
        #expect(first.r == 0 && first.g == 255 && first.b == 0 && first.a == 255)

        // After presentation, preserveDrawingBuffer: false resets drawing buffer to transparent black.
        _ = try await page.evaluateConsole(
            """
            {
              const glAfter = document.getElementById("c").getContext("webgl2");
              const pxAfter = new Uint8Array(4);
              glAfter.readPixels(0, 0, 1, 1, glAfter.RGBA, glAfter.UNSIGNED_BYTE, pxAfter);
              document.title = Array.from(pxAfter).join(",");
              document.body.append("caption");
            }
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "0,0,0,0")
        let repaint = try displayedPixel()
        #expect(repaint.g == 255 && repaint.a == 255)

        _ = try await page.evaluateConsole(
            "gl.clearColor(1, 0, 0, 1); gl.clear(gl.COLOR_BUFFER_BIT)",
            in: page.console,
            session: session
        )
        let redrawn = try displayedPixel()
        #expect(redrawn.r == 255 && redrawn.g == 0 && redrawn.a == 255)

        _ = try await page.evaluateConsole("c.width = 10", in: page.console, session: session)
        let resized = try displayedPixel()
        #expect(resized.a == 0)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func crossOriginImageTexImage2DThrowsSecurityError() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WebGLTestImageProtocol.self]
        let session = BrowserSession(configuration: config)
        let page = Page(
            html: """
                <img id="same" src="/pixel">
                <img id="cross" src="https://other.test/pixel">
                <canvas id="c" width="4" height="4"></canvas>
                """,
            url: url
        )
        try await page.prepare(session: session)
        _ = try await page.evaluateConsole(
            """
            const gl = document.getElementById("c").getContext("webgl2");
            const tex = gl.createTexture();
            gl.bindTexture(gl.TEXTURE_2D, tex);

            let sameResult = "ok";
            try {
              gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, document.getElementById("same"));
            } catch (e) {
              sameResult = e.name;
            }

            let crossResult = "unexpected";
            try {
              gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, document.getElementById("cross"));
            } catch (e) {
              crossResult = e.name;
            }

            let crossSubResult = "unexpected";
            try {
              gl.texSubImage2D(gl.TEXTURE_2D, 0, 0, 0, gl.RGBA, gl.UNSIGNED_BYTE, document.getElementById("cross"));
            } catch (e) {
              crossSubResult = e.name;
            }

            document.title = [sameResult, crossResult, crossSubResult, gl.getError()].join("|");
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok|SecurityError|SecurityError|0")
    }

    @Test func typedArrayAndIterableUploadsWithOffsetsAndPixelStoreRounding() async throws {
        // Exhaustively verify premultiplyRGBA8 and unpremultiplyRGBA8 match exact integer rounding
        // across all 65,536 (channel, alpha) pairs.
        var pixels = [UInt8](repeating: 0, count: 256 * 256 * 4)
        for a in 0..<256 {
            for c in 0..<256 {
                let i = (a * 256 + c) * 4
                pixels[i] = UInt8(c)
                pixels[i + 1] = UInt8(255 - c)
                pixels[i + 2] = UInt8(c / 2)
                pixels[i + 3] = UInt8(a)
            }
        }
        var premultiplied = pixels
        WebGLPixelStore.premultiplyRGBA8(&premultiplied)
        for a in 0..<256 {
            for c in 0..<256 {
                let i = (a * 256 + c) * 4
                let expR = a == 0 ? 0 : (a == 255 ? c : (c * a + 127) / 255)
                let expG = a == 0 ? 0 : (a == 255 ? 255 - c : ((255 - c) * a + 127) / 255)
                let expB = a == 0 ? 0 : (a == 255 ? c / 2 : ((c / 2) * a + 127) / 255)
                #expect(premultiplied[i] == UInt8(expR))
                #expect(premultiplied[i + 1] == UInt8(expG))
                #expect(premultiplied[i + 2] == UInt8(expB))
                #expect(premultiplied[i + 3] == UInt8(a))
            }
        }

        var unpremultiplied = pixels
        WebGLPixelStore.unpremultiplyRGBA8(&unpremultiplied)
        for a in 0..<256 {
            for c in 0..<256 {
                let i = (a * 256 + c) * 4
                let expR = (a == 0 || a == 255) ? c : min(255, (c * 255 + a / 2) / a)
                let expG = (a == 0 || a == 255) ? 255 - c : min(255, ((255 - c) * 255 + a / 2) / a)
                let expB = (a == 0 || a == 255) ? c / 2 : min(255, ((c / 2) * 255 + a / 2) / a)
                #expect(unpremultiplied[i] == UInt8(expR))
                #expect(unpremultiplied[i + 1] == UInt8(expG))
                #expect(unpremultiplied[i + 2] == UInt8(expB))
                #expect(unpremultiplied[i + 3] == UInt8(a))
            }
        }

        // Verify typed-array sliced uploads (srcOffset/srcLength) and plain array fallbacks.
        let page = Page(
            html: """
                <canvas id="c" width="8" height="8"></canvas>
                <script>
                  const gl = document.getElementById("c").getContext("webgl2", { antialias: false, preserveDrawingBuffer: true });
                  const vs = gl.createShader(gl.VERTEX_SHADER);
                  gl.shaderSource(vs, "#version 300 es\\nin vec2 aPos; void main() { gl_Position = vec4(aPos, 0.0, 1.0); }");
                  gl.compileShader(vs);
                  const fs = gl.createShader(gl.FRAGMENT_SHADER);
                  gl.shaderSource(fs, "#version 300 es\\nprecision highp float; uniform vec4 uC; uniform mat4 uM; uniform ivec4 uI; uniform uvec4 uU; out vec4 o; void main() { o = (uM * uC) + vec4(uI) * 0.0 + vec4(uU) * 0.0; }");
                  gl.compileShader(fs);
                  const p = gl.createProgram();
                  gl.attachShader(p, vs); gl.attachShader(p, fs); gl.linkProgram(p); gl.useProgram(p);

                  const verts = new Float32Array([9, 9, -1, -1, 3, -1, -1, 3, 9, 9]);
                  const buf = gl.createBuffer();
                  gl.bindBuffer(gl.ARRAY_BUFFER, buf);
                  gl.bufferData(gl.ARRAY_BUFFER, 6 * 4, gl.STATIC_DRAW);
                  gl.bufferSubData(gl.ARRAY_BUFFER, 0, verts, 2, 6);
                  gl.enableVertexAttribArray(0);
                  gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);

                  const mat = new Float32Array(20);
                  mat[2 + 0] = 1; mat[2 + 5] = 1; mat[2 + 10] = 1; mat[2 + 15] = 1;
                  const vec = new Float32Array([9, 0, 1, 0, 1, 9]);
                  const iv = new Int32Array([7, 1, 2, 3, 4]);
                  const uv = new Uint32Array([8, 9, 5, 6, 7, 8]);
                  gl.uniformMatrix4fv(gl.getUniformLocation(p, "uM"), false, mat, 2, 16);
                  gl.uniform4fv(gl.getUniformLocation(p, "uC"), vec, 1, 4);
                  gl.uniform4iv(gl.getUniformLocation(p, "uI"), iv, 1, 4);
                  gl.uniform4uiv(gl.getUniformLocation(p, "uU"), uv, 2, 4);
                  gl.drawArrays(gl.TRIANGLES, 0, 3);
                  const pxTyped = new Uint8Array(4);
                  gl.readPixels(4, 4, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, pxTyped);

                  // Plain JS array fallback with offset/length.
                  gl.uniform4fv(gl.getUniformLocation(p, "uC"), [0, 1, 0, 0, 1, 0], 1, 4);
                  gl.drawArrays(gl.TRIANGLES, 0, 3);
                  const pxArray = new Uint8Array(4);
                  gl.readPixels(4, 4, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, pxArray);

                  // Large offset/length values must record INVALID_VALUE without overflowing.
                  gl.uniform4fv(gl.getUniformLocation(p, "uC"), vec, 2, Number.MAX_SAFE_INTEGER);
                  const overflowErr1 = gl.getError();
                  gl.bufferSubData(gl.ARRAY_BUFFER, 0, verts, Number.MAX_SAFE_INTEGER, 4);
                  const overflowErr2 = gl.getError();
                  gl.bufferSubData(gl.ARRAY_BUFFER, 0, verts, 2, Number.MAX_SAFE_INTEGER);
                  const overflowErr3 = gl.getError();

                  // Non-zero byteOffset subarray uploads must read strictly inside the view.
                  const backing = new ArrayBuffer(32 * 4);
                  const fullF32 = new Float32Array(backing);
                  fullF32.fill(99);
                  fullF32[4 + 0] = 1; fullF32[4 + 5] = 1; fullF32[4 + 10] = 1; fullF32[4 + 15] = 1;
                  fullF32[4 + 1] = 0; fullF32[4 + 2] = 0; fullF32[4 + 3] = 0;
                  fullF32[4 + 4] = 0; fullF32[4 + 6] = 0; fullF32[4 + 7] = 0;
                  fullF32[4 + 8] = 0; fullF32[4 + 9] = 0; fullF32[4 + 11] = 0;
                  fullF32[4 + 12] = 0; fullF32[4 + 13] = 0; fullF32[4 + 14] = 0;
                  fullF32[22] = 0; fullF32[23] = 0; fullF32[24] = 1; fullF32[25] = 1;
                  const matSub = new Float32Array(backing, 4 * 4, 16);
                  const vecSub = new Float32Array(backing, 22 * 4, 4);
                  gl.uniformMatrix4fv(gl.getUniformLocation(p, "uM"), false, matSub);
                  gl.uniform4fv(gl.getUniformLocation(p, "uC"), vecSub);
                  gl.drawArrays(gl.TRIANGLES, 0, 3);
                  const pxSub = new Uint8Array(4);
                  gl.readPixels(4, 4, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, pxSub);

                  // DataView slice upload into bufferSubData + ArrayBuffer non-zero offset rejection.
                  const dv = new DataView(verts.buffer, 2 * 4, 6 * 4);
                  gl.bufferSubData(gl.ARRAY_BUFFER, 0, dv);
                  const abErr = (() => {
                    gl.bufferSubData(gl.ARRAY_BUFFER, 0, verts.buffer, 1, 0);
                    return gl.getError() === gl.INVALID_VALUE;
                  })();

                  // Resizable ArrayBuffer views are rejected for fixed-length WebGL buffer/uniform APIs.
                  let resizableUniformThrew = false;
                  let resizableBufferThrew = false;
                  try {
                    const rab = new ArrayBuffer(16 * 4, { maxByteLength: 32 * 4 });
                    const rview = new Float32Array(rab);
                    try { gl.uniformMatrix4fv(gl.getUniformLocation(p, "uM"), false, rview); }
                    catch (e) { resizableUniformThrew = e instanceof TypeError; }
                    try { gl.bufferSubData(gl.ARRAY_BUFFER, 0, rview); }
                    catch (e) { resizableBufferThrew = e instanceof TypeError; }
                  } catch {}

                  // Clearing the active program must invalidate cached uniform program state.
                  const locC = gl.getUniformLocation(p, "uC");
                  gl.useProgram(null);
                  gl.uniform4fv(locC, vecSub);
                  const noProgErr = gl.getError() === gl.INVALID_OPERATION;

                  document.title = [
                    Array.from(pxTyped).join(","),
                    Array.from(pxArray).join(","),
                    Array.from(pxSub).join(","),
                    overflowErr1 === gl.INVALID_VALUE,
                    overflowErr2 === gl.INVALID_VALUE,
                    overflowErr3 === gl.INVALID_VALUE,
                    abErr,
                    resizableUniformThrew,
                    resizableBufferThrew,
                    noProgErr,
                    gl.getError()
                  ].join("|");
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "0,255,0,255|255,0,0,255|0,0,255,255|true|true|true|true|true|true|true|0")
    }

    @Test func compressedTextureUploadsPropagateConversionErrorsInOrder() async throws {
        let page = Page(
            html: """
                <script>
                  const gl = document.createElement("canvas").getContext("webgl2");
                  const data = new Uint8Array(16);
                  const order = [];
                  const error = new Error("level");
                  const level = { valueOf() { order.push("level"); throw error; } };
                  const offset = { valueOf() { order.push("offset"); return 0; } };
                  try {
                    gl.compressedTexImage3D(gl.TEXTURE_3D, level, 0, 2, 2, 1, 0, data, offset);
                  } catch (e) { order.push(e === error); }
                  try {
                    gl.compressedTexSubImage3D(gl.TEXTURE_3D, level, 0, 0, 0, 2, 2, 1, 0, data, offset);
                  } catch (e) { order.push(e === error); }
                  document.title = order.join(",");
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "level,true,level,true")
    }

    @Test func webgl1GatesBlendMinMaxBehindExtBlendMinMax() async throws {
        let page = Page(
            html: """
                <canvas id="c1" width="4" height="4"></canvas>
                <canvas id="c2" width="4" height="4"></canvas>
                <script>
                  const gl1 = document.getElementById("c1").getContext("webgl");
                  const supported = gl1.getSupportedExtensions();
                  const listed = supported.includes("EXT_blend_minmax");
                  gl1.blendEquation(0x8007);
                  const beforeSingle = gl1.getError();
                  gl1.blendEquationSeparate(0x8006, 0x8008);
                  const beforeSeparate = gl1.getError();

                  const ext = gl1.getExtension("EXT_blend_minmax");
                  const constantsOk = ext !== null && ext.MIN_EXT === 0x8007 && ext.MAX_EXT === 0x8008;
                  gl1.blendEquation(ext.MIN_EXT);
                  const afterSingle = gl1.getError();
                  gl1.blendEquationSeparate(ext.MAX_EXT, ext.MIN_EXT);
                  const afterSeparate = gl1.getError();

                  const gl2 = document.getElementById("c2").getContext("webgl2");
                  gl2.blendEquation(gl2.MIN);
                  const gl2Err = gl2.getError();

                  document.title = [
                    listed,
                    beforeSingle === gl1.INVALID_ENUM,
                    beforeSeparate === gl1.INVALID_ENUM,
                    constantsOk,
                    afterSingle === gl1.NO_ERROR,
                    afterSeparate === gl1.NO_ERROR,
                    gl2Err === gl2.NO_ERROR,
                  ].join("|");
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|true|true|true|true|true|true")
    }
}

private final class WebGLTestImageProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "image/svg+xml"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let svg = """
            <svg xmlns="http://www.w3.org/2000/svg" width="2" height="2">
              <rect width="2" height="2" fill="#00ff00"/>
            </svg>
            """
        client?.urlProtocol(self, didLoad: Data(svg.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
