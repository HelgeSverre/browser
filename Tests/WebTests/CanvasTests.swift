import Foundation
import Graphics
import Networking
import Testing
import Web

@Suite struct CanvasTests {
    private let url = URL(string: "https://example.org/")!

    @Test func canvasUsesNaturalDimensionsAndScalesToCSSWidth() async throws {
        let page = Page(
            html: """
                <style>canvas{display:block}#small{width:24px}</style>
                <canvas>fallback</canvas><canvas id=small width=" +6px" height=3></canvas>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        let result = page.layout(viewport: CGSize(width: 180, height: 240))
        let elements = page.document.descendants.filter { $0.tag == "canvas" }
        #expect(
            elements.compactMap { result.frames[ObjectIdentifier($0)]?.size } == [
                CGSize(width: 300, height: 150), CGSize(width: 24, height: 12),
            ]
        )
    }

    @Test func canvasRedrawAndDimensionResetKeepTheContext() async throws {
        let page = Page(
            html: """
                <canvas width=4 height=2></canvas>
                <script>
                  const c = document.querySelector("canvas");
                  const ctx = c.getContext("2d");
                  const p = ctx.createImageData(-1, 1);
                  p.data[3] = 255;
                  const blank = ctx.createImageData(p);
                  if (ctx.canvas === c && c.getContext("other") === null &&
                      p.data instanceof Uint8ClampedArray && blank.data[3] === 0 &&
                      p.width === 1 && p.height === 1 && p.data.length === 4) {
                    setTimeout(() => ctx.putImageData(p, 4, 0), 0);
                    setTimeout(() => ctx.putImageData(p, 1, 0), 0);
                    setTimeout(() => c.setAttribute("WIDTH", "4"), 0);
                    setTimeout(() => {
                      ctx.putImageData(p, 0, 0);
                      c.height = 1;
                      c.removeAttribute("width");
                      if (c.getContext("2d") === ctx) document.title = c.width + "x" + c.height;
                    }, 0);
                  }
                </script>
                """,
            url: url
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        #expect(try await page.runDueTask(session: session)?.needsLayout == false)
        for painted in [true, false, false] {
            try #require(try await page.runDueTask(session: session)?.needsLayout == true)
            let list = page.layout(viewport: CGSize(width: 360, height: 100)).displayList
            #expect(list.commands.contains { if case .image = $0 { true } else { false } } == painted)
        }
        #expect(page.title == "300x1")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func imageDataClipsDirtyWritesAndReadsIndependentStraightAlphaRows() async throws {
        let page = Page(
            html: """
                <canvas width=2 height=2></canvas><script>
                  const ctx = document.querySelector("canvas").getContext("2d");
                  const bytes = new Uint8ClampedArray(28).subarray(4);
                  const image = new ImageData(bytes, 3);
                  bytes.set([20,30,40,255, 255,0,0,128, 210,80,10,255,
                             50,60,70,255, 0,255,0,255, 42,43,44,0]);
                  ctx.putImageData(image, -1, 0, 3, 2, -2, -2);
                  bytes.fill(0);
                  const copy = ctx.getImageData(2.5, 2, -3, -2);
                  const row = Array.from(copy.data.slice(0, 12)).join();
                  copy.data.fill(1);
                  document.title = [image.data === bytes, image.height, copy.width, copy.colorSpace,
                    copy.pixelFormat, row, Array.from(ctx.getImageData(0,0,2,2).data).join()].join("|");
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(
            page.title
                == "true|2|3|srgb|rgba-unorm8|0,0,0,0,255,0,0,128,210,80,10,255|255,0,0,128,210,80,10,255,0,255,0,255,0,0,0,0"
        )
        #expect(page.diagnostics.isEmpty)
    }

    @Test func canvasRejectsInvalidSizesAndForgedImageData() async throws {
        let page = Page(
            html: """
                <script>
                  const ctx = document.createElement("canvas").getContext("2d");
                  const errors = [];
                  function check(f) { try { f() } catch (e) { errors.push(e.name); } }
                  check(() => ctx.createImageData(0, 4));
                  check(() => ctx.createImageData(-2147483648, 2147483647));
                  check(() => ctx.createImageData(Infinity, 1));
                  check(() => ctx.putImageData({data: []}, 0, 0));
                  const image = ctx.createImageData(2, 2);
                  const data = image.data.buffer;
                  structuredClone(data, {transfer: [data]});
                  check(() => ctx.putImageData(image, 0, 0));
                  check(() => ctx.getImageData(0, 0, 1, 0));
                  check(() => ctx.getImageData(0, 0, Infinity, 1));
                  check(() => new ImageData(image.data, 2));
                  check(() => new ImageData(new Uint8ClampedArray(3), 1));
                  check(() => new ImageData(new Uint8ClampedArray(4), 2));
                  document.title = errors.join(" ");
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(
            page.title
                == "IndexSizeError RangeError TypeError TypeError InvalidStateError IndexSizeError TypeError InvalidStateError InvalidStateError IndexSizeError"
        )
        #expect(page.diagnostics.isEmpty)
    }

    @Test func clonedImageDataSharesItsClonedViewAndTransfersOnlyTheBuffer() async throws {
        let page = Page(
            html: """
                <script>
                  const data = new Uint8ClampedArray(12).subarray(4);
                  const image = new ImageData(data, 2);
                  data[3] = 21;
                  Object.defineProperty(image, 'data', { get() { throw Error(); } });
                  const copy = structuredClone([image, data, image, data.buffer]);
                  const clone = copy[0];
                  clone.data[3] = 9;
                  const checks = [clone instanceof ImageData, clone !== image, clone === copy[2],
                    clone.data === copy[1], clone.data.buffer === copy[3], clone.data.byteOffset, data[3]];
                  const moved = structuredClone({ data, image }, { transfer: [data.buffer] });
                  checks.push(moved.image.data === moved.data, moved.data[3], data.byteLength);
                  try { structuredClone(image); } catch (e) { checks.push(e.name); }
                  try { structuredClone(clone, {transfer:[clone]}); } catch (e) { checks.push(e.name); }
                  document.title = checks.join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "true,true,true,true,true,4,21,true,21,0,DataCloneError,DataCloneError")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func canvasReadbackTracksImageRedirectsAndResetsWithTheBitmap() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CanvasImageProtocol.self]
        let session = BrowserSession(configuration: config)
        let page = Page(
            html: """
                <img src="/pixel"><img src="/redirect"><img src="https://other.test/pixel">
                <canvas width=1 height=1></canvas>
                """,
            url: url
        )
        try await page.prepare(session: session)
        _ = try await page.evaluateConsole(
            """
            const c = document.querySelector("canvas"), ctx = c.getContext("2d");
            const results = [];
            function read(source = ctx) {
              try { return Array.from(source.getImageData(0, 0, 1, 1).data).join(); }
              catch (error) { return error.name; }
            }
            for (const img of document.querySelectorAll("img")) {
              ctx.drawImage(img, 0, 0);
              const copy = document.createElement('canvas').getContext('2d');
              copy.drawImage(c, 0, 0, 1, 1, 0, 0, 1, 1);
              results.push(read(), read(copy));
              ctx.putImageData(ctx.createImageData(1, 1), 0, 0);
              results.push(read());
              c.width = c.width;
              results.push(read());
            }
            document.title = results.join("|");
            """,
            in: page.console,
            session: session
        )
        let denied = "SecurityError|SecurityError|SecurityError|0,0,0,0"
        #expect(page.title == "255,0,0,128|255,0,0,128|0,0,0,0|0,0,0,0|\(denied)|\(denied)")
        #expect(page.diagnostics.isEmpty)
    }
}

private final class CanvasImageProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        let destination: String? =
            switch url.path {
            case "/redirect": "https://other.test/back"
            case "/back": "https://example.org/pixel"
            default: nil
            }
        let headers = destination.map { ["Location": $0] } ?? ["Content-Type": "image/svg+xml"]
        let response = HTTPURLResponse(
            url: url,
            statusCode: destination == nil ? 200 : 302,
            httpVersion: nil,
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if destination == nil {
            let svg = """
                <svg xmlns="http://www.w3.org/2000/svg" width="1" height="1">
                  <rect width="1" height="1" fill="red" fill-opacity="0.5"/>
                </svg>
                """
            client?.urlProtocol(self, didLoad: Data(svg.utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}
