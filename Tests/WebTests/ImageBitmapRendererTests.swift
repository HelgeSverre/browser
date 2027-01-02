import CoreGraphics
import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite struct ImageBitmapRendererTests {
    private let url = URL(string: "https://example.test/")!

    @Test func toBlobEncodesTheCurrentPixelsInALaterTask() async throws {
        let page = Page(
            html: """
                <canvas width=2 height=1></canvas><script>
                  (async () => {
                    const canvas = document.querySelector('canvas'), ctx = canvas.getContext('2d');
                    const results = [];
                    ctx.fillStyle = '#102030';
                    ctx.fillRect(0, 0, 2, 1);
                    let called = false;
                    const png = await new Promise(resolve => {
                      results.push(canvas.toBlob(blob => { called = true; resolve(blob); }));
                      ctx.clearRect(0, 0, 2, 1);
                      results.push(called);
                      queueMicrotask(() => results.push(called));
                    });
                    const target = document.createElement('canvas').getContext('2d');
                    target.drawImage(await createImageBitmap(png), 0, 0);
                    results.push(png.type, target.getImageData(1, 0, 1, 1).data.join('/'));
                    const jpeg = await new Promise(resolve => canvas.toBlob(resolve, 'image/jpeg', 0.5));
                    const other = await new Promise(resolve => canvas.toBlob(resolve, 'text/plain'));
                    canvas.width = 0;
                    const empty = await new Promise(resolve => canvas.toBlob(resolve));
                    results.push(jpeg.type, other.type, empty);
                    try { canvas.toBlob(null); } catch (error) { results.push(error.name); }
                    document.title = results.join('|');
                  })();
                </script>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await waitForResult(on: page, session: session) {
            $0.title != url.absoluteString || !$0.diagnostics.isEmpty
        }
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "|false|false|image/png|16/32/48/255|image/jpeg|image/png||TypeError")
    }

    @Test func transferredBitmapsReplaceTheCanvasPixels() async throws {
        let script = """
            function run(make) {
              const results = [];
              const fails = body => { try { body(); } catch (error) { results.push(error.name); } };
              const bitmap = (color, width = 3) => {
                const source = new OffscreenCanvas(width, 2), ctx = source.getContext('2d');
                ctx.fillStyle = color;
                ctx.fillRect(0, 0, width, 1);
                return source.transferToImageBitmap();
              };
              const canvas = make();
              const pixels = () => {
                const target = new OffscreenCanvas(4, 2).getContext('2d');
                target.drawImage(canvas, 0, 0);
                return [target.getImageData(2, 0, 1, 1).data.join('/'), target.getImageData(0, 1, 1, 1).data.join('/')];
              };
              const renderer = canvas.getContext('bitmaprenderer');
              results.push(renderer instanceof ImageBitmapRenderingContext, renderer.canvas === canvas);
              results.push(canvas.getContext('bitmaprenderer') === renderer, canvas.getContext('2d'));
              const red = bitmap('red');
              results.push(renderer.transferFromImageBitmap(red), red.width, canvas.width, ...pixels());
              fails(() => renderer.transferFromImageBitmap(red));
              fails(() => renderer.transferFromImageBitmap());
              fails(() => renderer.transferFromImageBitmap({}));
              canvas.width = 8;
              results.push(pixels()[0]);
              renderer.transferFromImageBitmap(null);
              results.push(pixels()[0]);
              const opaque = make();
              const black = opaque.getContext('bitmaprenderer', { alpha: false });
              black.transferFromImageBitmap(bitmap('rgba(255, 0, 0, 0.2)'));
              const target = new OffscreenCanvas(1, 2).getContext('2d');
              target.drawImage(opaque, 0, 0);
              results.push(target.getImageData(0, 0, 1, 1).data.join('/'), target.getImageData(0, 1, 1, 1).data.join('/'));
              return results.join();
            }
            """
        let page = Page(
            html: """
                <script>
                  \(script)
                  const element = () => {
                    const canvas = document.createElement('canvas');
                    canvas.width = canvas.height = 2;
                    return canvas;
                  };
                  const results = [run(element), run(() => new OffscreenCanvas(2, 2))];
                  new Worker('worker.js').onmessage = ({ data }) => document.title = [...results, data].join('|');
                </script>
                """,
            url: url
        )
        defer { page.close() }
        page.workerScriptLoader = { _ in script + "postMessage(run(() => new OffscreenCanvas(2, 2)));" }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await waitForResult(on: page, session: session) {
            $0.title != url.absoluteString || !$0.diagnostics.isEmpty
        }
        #expect(page.diagnostics.isEmpty)
        let expected =
            "true,true,true,,,0,2,255/0/0/255,0/0/0/0,InvalidStateError,TypeError,TypeError,"
            + "255/0/0/255,0/0/0/0,51/0/0/255,0/0/0/255"
        #expect(page.title.split(separator: "|").map(String.init) == [expected, expected, expected])
    }

    @Test func aTransferredBitmapDeterminesTheNaturalSize() async throws {
        let page = Page(
            html: """
                <style>canvas { display: block }</style>
                <canvas width=2 height=2></canvas><canvas width=2 height=2></canvas><script>
                  const [first, second] = document.querySelectorAll('canvas');
                  const source = new OffscreenCanvas(6, 4);
                  source.getContext('2d');
                  first.getContext('bitmaprenderer').transferFromImageBitmap(source.transferToImageBitmap());
                  // An offscreen canvas passes its bitmap and size on to its placeholder and to images.
                  const canvas = second.transferControlToOffscreen();
                  const renderer = canvas.getContext('bitmaprenderer');
                  renderer.transferFromImageBitmap(source.transferToImageBitmap());
                  const taken = canvas.transferToImageBitmap();
                  renderer.transferFromImageBitmap(taken);
                  setTimeout(() => document.title = [first.width, canvas.width, taken.width].join());
                </script>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        let size = CGSize(width: 100, height: 100)
        try await page.prepare(session: session, viewport: .init(size: size))
        try await waitForResult(on: page, session: session) {
            $0.title != url.absoluteString || !$0.diagnostics.isEmpty
        }
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "2,2,0")
        let context = try #require(page.scripts).context
        let widths = try context.evaluate(
            """
            (() => {
              const output = first.getContext('bitmaprenderer');
              const width = () => first.getBoundingClientRect().width;
              const before = width();
              output.transferFromImageBitmap(null);
              const reset = width();
              output.transferFromImageBitmap(source.transferToImageBitmap());
              return [before, reset, width()].join();
            })()
            """
        )
        #expect(widths.description == "6,2,6")
        let elements = page.document.descendants.filter { $0.tag == "canvas" }
        let layout = page.layout(viewport: size)
        #expect(
            elements.compactMap { layout.frames[ObjectIdentifier($0)]?.size }
                == [CGSize(width: 6, height: 4), CGSize(width: 6, height: 4)]
        )
    }
}
