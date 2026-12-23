import CoreGraphics
import Foundation
import Networking
import Testing

@testable import Web

@Suite struct OffscreenCanvasTests {
    private let url = URL(string: "https://example.test/")!

    /// Loads the page and runs its tasks until a script sets the title.
    private func title(
        of html: String,
        worker: String = "",
        check: (Page) throws -> Void = { _ in }
    ) async throws -> String {
        let page = Page(html: html, url: url)
        defer { page.close() }
        page.workerScriptLoader = { _ in worker }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await waitForResult(on: page, session: session) {
            $0.title != url.absoluteString || !$0.diagnostics.isEmpty
        }
        #expect(page.diagnostics.isEmpty)
        #expect(page.console.snapshot.isEmpty)
        try check(page)
        return page.title
    }

    @Test func offscreenAndWorkerCanvasesDrawTheSamePixelsAsAnElement() async throws {
        let draw = """
            function draw(canvas) {
              const ctx = canvas.getContext('2d');
              const gradient = ctx.createLinearGradient(0, 0, 40, 0);
              gradient.addColorStop(0, 'red');
              gradient.addColorStop(1, 'blue');
              ctx.fillStyle = gradient;
              ctx.fillRect(0, 0, 40, 10);
              ctx.save();
              ctx.translate(20, 20);
              ctx.rotate(0.5);
              ctx.strokeStyle = '#0a0';
              ctx.stroke(new Path2D('M-8 0 L8 0 L0 8 Z'));
              ctx.restore();
              ctx.fillStyle = 'black';
              ctx.font = '12px sans-serif';
              ctx.fillText('Ag', 2, 38);
              ctx.putImageData(new ImageData(new Uint8ClampedArray([1, 2, 3, 255]), 1, 1), 39, 39);
              return ctx.getImageData(0, 0, 40, 40).data.join();
            }
            """
        let result = try await title(
            of: """
                <script>
                  \(draw)
                  const element = document.createElement('canvas');
                  element.width = element.height = 40;
                  const expected = draw(element);
                  const inDocument = draw(new OffscreenCanvas(40, 40)) === expected;
                  new Worker('worker.js').onmessage = ({ data }) => {
                    document.title = [inDocument, data === expected, new Set(expected.split(',')).size > 20];
                  };
                </script>
                """,
            worker: draw + "postMessage(draw(new OffscreenCanvas(40, 40)));"
        )
        #expect(result == "true,true,true")
    }

    @Test func contextsAndSizesFollowTheCanvas() async throws {
        let result = try await title(
            of: """
                <script>
                  const results = [];
                  const fails = (name, body) => {
                    try { body(); results.push(name + ' passed'); } catch (error) { results.push(error.name); }
                  };
                  const canvas = new OffscreenCanvas(4.9, 2);
                  const ctx = canvas.getContext('2d');
                  results.push(canvas.width, canvas instanceof EventTarget, ctx.canvas === canvas);
                  results.push(ctx instanceof OffscreenCanvasRenderingContext2D);
                  results.push(canvas.getContext('2d') === ctx, canvas.getContext('webgl'));
                  ctx.fillRect(0, 0, 4, 2);
                  ctx.lineWidth = 5;
                  canvas.width = 4;
                  results.push(ctx.lineWidth, ctx.getImageData(0, 0, 1, 1).data[3]);
                  fails('negative size', () => new OffscreenCanvas(-1, 1));
                  fails('infinite size', () => { canvas.height = Infinity; });
                  fails('unknown context', () => canvas.getContext('other'));
                  const line = Object.getOwnPropertyDescriptor(CanvasRenderingContext2D.prototype, 'lineWidth');
                  fails('element accessor', () => line.get.call(ctx));
                  const target = new OffscreenCanvas(1, 1).getContext('2d');
                  fails('empty source', () => target.drawImage(new OffscreenCanvas(0, 1), 0, 0));
                  document.title = results.join();
                </script>
                """
        )
        #expect(
            result
                == "4,true,true,true,true,,1,0,TypeError,TypeError,TypeError,TypeError,InvalidStateError"
        )
    }

    @Test func pixelsLeaveAsBitmapsAndBlobs() async throws {
        let result = try await title(
            of: """
                <script>
                  (async () => {
                    const results = [];
                    const canvas = new OffscreenCanvas(2, 1);
                    try { canvas.transferToImageBitmap(); } catch (error) { results.push(error.name); }
                    const ctx = canvas.getContext('2d');
                    ctx.fillStyle = '#102030';
                    ctx.fillRect(0, 0, 2, 1);
                    const pixel = source => {
                      const target = new OffscreenCanvas(1, 1).getContext('2d');
                      target.drawImage(source, 0, 0);
                      return [...target.getImageData(0, 0, 1, 1).data].join('/');
                    };
                    const png = await canvas.convertToBlob();
                    const jpeg = await canvas.convertToBlob({ type: 'image/jpeg', quality: 0.5 });
                    results.push(png instanceof Blob, png.type, jpeg.type);
                    results.push(pixel(await createImageBitmap(png)), pixel(await createImageBitmap(canvas)));
                    const bitmap = canvas.transferToImageBitmap();
                    // The canvas gets a new bitmap, but the context keeps its state.
                    results.push(bitmap.width, pixel(bitmap), pixel(canvas), ctx.fillStyle);
                    results.push(await new OffscreenCanvas(0, 1).convertToBlob().catch(error => error.name));
                    document.title = results.join();
                  })();
                </script>
                """
        )
        #expect(
            result == "InvalidStateError,true,image/png,image/jpeg,16/32/48/255,16/32/48/255,"
                + "2,16/32/48/255,0/0/0/0,#102030,IndexSizeError"
        )
    }

    @Test func transferDetachesTheCanvas() async throws {
        let result = try await title(
            of: """
                <script>
                  const results = [];
                  const fails = body => {
                    try { body(); results.push('passed'); } catch (error) { results.push(error.name); }
                  };
                  const worker = new Worker('worker.js');
                  const canvas = new OffscreenCanvas(3, 2);
                  fails(() => structuredClone(canvas));
                  worker.postMessage({ canvas }, [canvas]);
                  results.push(canvas.width);
                  fails(() => canvas.getContext('2d'));
                  fails(() => structuredClone(canvas, { transfer: [canvas] }));
                  const used = new OffscreenCanvas(1, 1);
                  used.getContext('2d');
                  fails(() => structuredClone(used, { transfer: [used] }));
                  worker.onmessage = ({ data }) => document.title = [...results, data];
                </script>
                """,
            worker: """
                onmessage = ({ data, ports }) =>
                  postMessage([data.canvas instanceof OffscreenCanvas, data.canvas.width, ports.length].join());
                """
        )
        #expect(result == "DataCloneError,0,InvalidStateError,DataCloneError,InvalidStateError,true,3,0")
    }

    @Test(arguments: [false, true])
    func aPlaceholderShowsTheFramesOfItsOffscreenCanvas(inWorker: Bool) async throws {
        let draw = """
            function draw(canvas) {
              const ctx = canvas.getContext('2d');
              canvas.width = 8;
              ctx.fillStyle = 'rgb(10, 20, 30)';
              ctx.fillRect(0, 0, 8, 2);
            }
            """
        let result = try await title(
            of: """
                <canvas width="4" height="2"></canvas>
                <script>
                  \(draw)
                  const element = document.querySelector('canvas'), results = [];
                  const pixel = () => {
                    const target = new OffscreenCanvas(1, 1).getContext('2d');
                    target.drawImage(element, 0, 0);
                    return target.getImageData(0, 0, 1, 1).data.join('/');
                  };
                  const canvas = element.transferControlToOffscreen();
                  for (const body of [
                    () => element.getContext('2d'), () => element.transferControlToOffscreen(),
                    () => { element.width = 9; },
                  ]) try { body(); } catch (error) { results.push(error.name); }
                  if (\(inWorker)) new Worker('worker.js').postMessage(canvas, [canvas]);
                  else draw(canvas);
                  // Nothing shows before the task that drew it has ended.
                  results.push(pixel());
                  (function wait() {
                    if (pixel() === '0/0/0/0') return setTimeout(wait, 1);
                    document.title = [...results, pixel(), element.width];
                  })();
                </script>
                """,
            worker: draw + "onmessage = ({ data }) => draw(data);"
        ) { page in
            // The frame's size replaces the natural size from the attributes.
            let element = try #require(page.document.descendants.first { $0.tag == "canvas" })
            let layout = page.layout(viewport: CGSize(width: 100, height: 100))
            #expect(layout.frames[ObjectIdentifier(element)]?.size == CGSize(width: 8, height: 2))
        }
        let error = "InvalidStateError"
        #expect(result == "\(error),\(error),\(error),0/0/0/0,10/20/30/255,4")
    }

    @Test func webGLDrawsWithoutAnElementInDocumentsAndWorkers() async throws {
        let draw = """
            function draw() {
              const canvas = new OffscreenCanvas(2, 2), gl = canvas.getContext('webgl2');
              gl.clearColor(1, 0, 0, 1);
              gl.clear(gl.COLOR_BUFFER_BIT);
              const copy = new OffscreenCanvas(1, 1).getContext('2d');
              copy.drawImage(canvas.transferToImageBitmap(), 0, 0);
              const texture = canvas.getContext('webgl2').createTexture();
              return [gl.canvas === canvas, texture instanceof WebGLTexture,
                copy.getImageData(0, 0, 1, 1).data.join('/')].join();
            }
            """
        let result = try await title(
            of: """
                <script>
                  \(draw)
                  const here = draw();
                  new Worker('worker.js').onmessage = ({ data }) => document.title = [here, data];
                </script>
                """,
            worker: draw + "postMessage(draw());"
        )
        #expect(result == "true,true,255/0/0/255,true,true,255/0/0/255")
    }

    @Test func aCanvasAndItsContextLiveAndDieTogether() throws {
        let document = Page(html: "<body></body>", url: url).document
        let bridge = ScriptBridge(
            document: document,
            authorSheets: DocumentStyleSheets(document: document),
            url: url,
            policy: ScriptPolicy(documentURL: url, headerValues: []),
            now: { .now },
            focus: DocumentFocus(document: document),
            computedStyle: { _, _ in [:] }
        )
        weak var canvas: AnyObject?
        bridge.context.setHostFunction("track") { arguments in
            if case .object(let object) = arguments.first { canvas = object }
            return .undefined
        }
        try autoreleasepool {
            try bridge.evaluate(
                """
                (() => {
                  const canvas = new OffscreenCanvas(1, 1);
                  canvas.label = 'kept';
                  globalThis.ctx = canvas.getContext('2d');
                  ctx.fillStyle = ctx.createLinearGradient(0, 0, 1, 0);
                  ctx.fillStyle.owner = ctx;
                  track(canvas);
                })();
                """
            )
        }
        bridge.context.collectCycles()
        #expect(try bridge.context.evaluate("ctx.canvas.label").description == "kept")
        try autoreleasepool { try bridge.evaluate("ctx = null") }
        bridge.context.collectCycles()
        #expect(canvas == nil)
    }
}
