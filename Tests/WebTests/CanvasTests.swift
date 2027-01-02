import Foundation
import Graphics
import ImageIO
import Networking
import Testing

@testable import Web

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
            let update = try #require(try await page.runDueTask(session: session))
            #expect(update.needsLayout == !painted)
            if painted { #expect(update.needsPaint) }
            let list = page.layout(viewport: CGSize(width: 360, height: 100)).displayList
            #expect(list.commands.contains { if case .image = $0 { true } else { false } } == painted)
        }
        #expect(page.title == "300x1")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func canvasPaintReusesGeometryAndPresentsLatestPixels() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  main { container-type: inline-size; }
                  @container (width > 0px) { canvas { color: black; } }
                </style>
                <main><canvas id=bitmap width=2 height=1></canvas><canvas id=text width=48 height=24></canvas></main>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 120, height: 80)))
        let context = try #require(try page.scriptRealm(using: session)).context

        // Establish the geometry cache before observing paint-only canvas changes.
        _ = try context.evaluate("document.querySelector('#bitmap').getBoundingClientRect().width")
        let trace = ForcedLayoutTrace()
        page.forcedLayoutTrace = trace
        let result = try context.evaluate(
            """
            (() => {
              const bitmap = document.querySelector('#bitmap').getContext('2d');
              bitmap.fillStyle = '#ff0000';
              bitmap.fillRect(0, 0, 1, 1);
              bitmap.fillStyle = '#0000ff';
              bitmap.fillRect(1, 0, 1, 1);

              const text = document.querySelector('#text').getContext('2d');
              text.font = '20px sans-serif';
              text.textAlign = 'start';
              const span = () => {
                const data = text.getImageData(0, 0, 48, 24).data;
                let first = 48;
                for (let x = 0; x < 48; x++) {
                  for (let y = 0; y < 24; y++) if (data[(y * 48 + x) * 4 + 3]) first = Math.min(first, x);
                }
                return first;
              };
              text.fillText('I', 24, 20);
              text.fillText('I', 28, 20);
              window.__canvasText = { text, span, ltr: span() };
              return window.__canvasText.ltr;
            })()
            """
        ).description
        let ltr = try #require(Int(result), Comment(rawValue: result))

        // Repeated bitmap-only draws do not invalidate the established geometry.
        #expect(trace.count == 0)
        let rtl = try context.evaluate(
            """
            (() => {
              document.documentElement.style.direction = 'rtl';
              const {text, span} = window.__canvasText;
              text.clearRect(0, 0, 48, 24);
              text.fillText('I', 24, 20);
              return span();
            })()
            """
        ).description
        let rtlStart = try #require(Int(rtl), Comment(rawValue: rtl))
        #expect(rtlStart < ltr)

        func presentedBitmap() throws -> CGImage {
            let images = page.layout(viewport: CGSize(width: 120, height: 80)).displayList.commands.compactMap
            {
                command -> CGImage? in
                guard case .image(let image, _, _) = command else { return nil }
                return image
            }
            return try #require(images.first)
        }
        func bytes(_ bitmap: CGImage) throws -> [UInt8] {
            let bytes = try #require(bitmap.dataProvider?.data) as Data
            return Array(bytes[..<8])
        }
        let retainedBitmap = try presentedBitmap()
        #expect(try bytes(retainedBitmap) == [255, 0, 0, 255, 0, 0, 255, 255])
        _ = try context.evaluate(
            """
            const bitmap = document.querySelector('#bitmap').getContext('2d');
            bitmap.fillStyle = '#00ff00';
            bitmap.fillRect(0, 0, 2, 1);
            """
        )
        #expect(try bytes(retainedBitmap) == [255, 0, 0, 255, 0, 0, 255, 255])
        #expect(try bytes(presentedBitmap()) == [0, 255, 0, 255, 0, 255, 0, 255])
        #expect(page.diagnostics.isEmpty)
    }

    @Test func repeatedSpriteDrawsKeepSnapshotsAndDrawingStateIndependent() async throws {
        let page = Page(
            html: """
                <canvas id=source width=2 height=1></canvas>
                <canvas id=destination width=4 height=4></canvas>
                <canvas id=snapshot width=4 height=4></canvas>
                <script>
                  const source = document.querySelector('#source').getContext('2d');
                  source.fillStyle = 'red'; source.fillRect(0, 0, 1, 1);
                  source.fillStyle = 'blue'; source.fillRect(1, 0, 1, 1);
                  const destination = document.querySelector('#destination').getContext('2d');
                  const snapshot = document.querySelector('#snapshot').getContext('2d');
                  const sprite = document.querySelector('#source');
                  const pixel = (context, x, y) => Array.from(context.getImageData(x, y, 1, 1).data).join(',');
                  destination.drawImage(sprite, 0, 0, 1, 1, 0, 0, 2, 2);
                  destination.globalAlpha = .5;
                  destination.drawImage(sprite, 1, 0, 1, 1, 2, 0, 2, 2);
                  snapshot.drawImage(destination.canvas, 0, 0);
                  destination.save();
                  destination.beginPath(); destination.rect(0, 2, 1, 1); destination.clip();
                  destination.drawImage(sprite, 0, 0, 1, 1, 0, 2, 2, 2);
                  destination.restore();
                  destination.globalAlpha = 1;
                  destination.drawImage(sprite, 1, 0, 1, 1, 2, 2, 2, 2);
                  const kept = [pixel(snapshot, 0, 0), pixel(snapshot, 3, 0)].join('|');
                  const current = [pixel(destination, 1, 3), pixel(destination, 3, 3)].join('|');
                  document.title = kept + ';' + current;
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "255,0,0,255|0,0,255,128;0,0,0,0|0,0,255,255")
    }

    @Test(arguments: [false, true], [false, true])
    func canvasAndPositionedStylesShareThePresentedLayout(applyTask: Bool, selector: Bool) async throws {
        let session = BrowserSession()
        let rule = selector ? #"main[aria-valuenow="90"] i { width:16px }"# : ""
        let page = Page(
            html: """
                <!doctype html><style>
                body { margin:0 }
                canvas { display:block }
                main { position:relative; width:100px; height:20px }
                b, i { position:absolute; top:0; height:20px }
                b { left:0; width:100%; background:green; clip-path:inset(0 100% 0 0) }
                i { left:0; width:8px; background:blue }
                i::before { content:''; position:absolute; left:-3px; top:12px; width:14px; height:4px; background:red }
                \(rule)
                </style>
                <canvas width=2 height=1></canvas><main role=slider><b></b><i></i></main>
                <script>
                void document.fonts.ready;
                const surface = document.querySelector('canvas').getContext('2d');
                const track = document.querySelector('main');
                const fill = document.querySelector('b'), handle = document.querySelector('i');
                function change(n, color) {
                  surface.fillStyle = color;
                  surface.fillRect(0, 0, 2, 1);
                  handle.style.left = n + 'px';
                  fill.style.clipPath = 'inset(0 ' + (100 - n) + '% 0 0)';
                  track.setAttribute('aria-valuenow', n);
                  if (n === 90 && !\(selector)) handle.style.width = '16px';
                }
                </script>
                """,
            url: url
        )
        defer { page.close() }
        let size = CGSize(width: 140, height: 64)
        try await page.prepare(session: session, viewport: .init(size: size))
        let track = try #require(page.document.descendants.first { $0.tag == "main" })
        let handle = try #require(page.document.descendants.first { $0.tag == "i" })
        let fill = try #require(page.document.descendants.first { $0.tag == "b" })
        let initial = page.makeLayout(viewport: size)
        _ = initial.paint(scroll: 0)
        var layout = Optional(initial)
        for (value, color) in [(20, "red"), (60, "blue"), (90, "red")] {
            let update = try #require(
                try await page.evaluateConsole(
                    "change(\(value), '\(color)')",
                    in: page.console,
                    session: session
                )
            )
            if applyTask {
                let changed = update.applyLayout(to: &layout)
                #expect(changed)
                if value != 90 {
                    let retained = layout === initial
                    #expect(retained)
                }
            }
            if !applyTask || layout == nil {
                layout = page.makeLayout(viewport: size)
            }
            let current = try #require(layout)
            if !applyTask, value != 90 {
                let retained = current === initial
                #expect(retained)
            }
            let frame = current.paint(scroll: 0)
            let images = frame.displayList.commands.compactMap { command -> Data? in
                guard case .image(let bitmap, _, _) = command else { return nil }
                return bitmap.dataProvider?.data as Data?
            }
            let pixels = try #require(images.first)
            #expect(Array(pixels.prefix(4)) == (color == "red" ? [255, 0, 0, 255] : [0, 0, 255, 255]))
            let fresh = page.buildLayout(viewport: size, scale: 1, scrollbarStyle: .overlay).paint(scroll: 0)
            let freshPixels = fresh.displayList.commands.compactMap { command -> Data? in
                guard case .image(let bitmap, _, _) = command else { return nil }
                return bitmap.dataProvider?.data as Data?
            }
            #expect(freshPixels.first == pixels)
            #expect(frame.frames == fresh.frames)
            #expect(frame.hitRegions.map(\.rect) == fresh.hitRegions.map(\.rect))
            #expect(track["aria-valuenow"] == String(value))
            #expect(frame.frames[ObjectIdentifier(handle)]?.width == (value == 90 ? 16 : 8))
            let regions = page.inputRegions(in: frame)
            func target(_ x: Int) -> ObjectIdentifier? {
                regions.last { $0.contains(CGPoint(x: x, y: 9)) }?.nodeID
            }
            #expect(target(value - 2) == ObjectIdentifier(fill))
            #expect(target(value + 2) == ObjectIdentifier(handle))
            if value != 90 { #expect(target(value + 12) == ObjectIdentifier(track)) }
        }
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
              try {
                const track = c.captureStream().getVideoTracks()[0];
                results.push(track.readyState);
                track.stop();
              } catch (error) { results.push(error.name); }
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
        let denied = "SecurityError|SecurityError|SecurityError|SecurityError|0,0,0,0"
        #expect(page.title == "255,0,0,128|255,0,0,128|live|0,0,0,0|0,0,0,0|\(denied)|\(denied)")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func fullHeightCanvasFillsPreserveFractionalEdgesAndIndependentRows() async throws {
        let page = Page(
            html: """
                <script>
                  function check(w,h) {
                    function surface() {
                      const c = document.createElement('canvas');
                      c.width = w; c.height = h;
                      return c.getContext('2d');
                    }
                    const a = surface(), b = surface(), copy = surface();
                    const bytes = g => g.getImageData(0,0,w,h).data.join();
                    const equal = () => bytes(a) === bytes(b);
                    for (const g of [a,b]) {
                      g.fillStyle = 'lime';
                      g.fillRect(0,0,w,h);
                      g.scale(2,2);
                      g.clearRect(0,0,w/2,h/2);
                      // The control paints the same rectangles under an explicit clip.
                      if (g === b) {
                        g.beginPath(); g.rect(0,0,w/2,h/2); g.clip();
                      }
                      g.globalAlpha = 0.75;
                      g.fillStyle = 'red'; g.fillRect(.125,0,2.25,h/2);
                      g.fillStyle = 'blue'; g.fillRect(1.5,-1,w/2,h);
                    }
                    if (!equal() || a.getImageData(1,h-1,1,1).data[3] !== 191) return false;
                    const before = bytes(a);
                    copy.drawImage(a.canvas,0,0);
                    for (const g of [a,b]) {
                      g.clearRect(0,0,w/2,h/2);
                      g.fillRect(0,0,w/2,h/2);
                      g.clearRect(0,.5,w/2,.5);
                    }
                    if (!equal() || bytes(copy) !== before || a.getImageData(1,1,1,1).data[3]) return false;
                    for (const g of [a,b]) {
                      g.clearRect(0,0,w/2,h/2);
                      g.fillRect(.25,0,1,h/2);
                      g.putImageData(copy.getImageData(0,0,2,1),0,h-1);
                    }
                    return equal();
                  }
                  document.title = [check(9,7),check(16,4)].join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,true")
    }

    @Test func canvas2DDrawingStateTransformsPathsAndClipRenderAccurately() async throws {
        let page = Page(
            html: """
                <canvas width=60 height=40></canvas>
                <script>
                  const c = document.querySelector("canvas");
                  const ctx = c.getContext("2d");
                  const px = (x, y) => Array.from(ctx.getImageData(x, y, 1, 1).data).join(",");

                  // Background fill + invalid style values ignored
                  ctx.fillStyle = "#eeeeee";
                  ctx.fillStyle = "not-a-color";
                  ctx.lineWidth = -5;
                  ctx.globalAlpha = 2;
                  ctx.lineCap = "invalid";
                  ctx.lineJoin = "invalid";
                  ctx.globalCompositeOperation = "invalid";
                  ctx.fillRect(0, 0, 60, 40);

                  // Save/restore + translate + scale + clip
                  ctx.save();
                  ctx.translate(10, 5);
                  ctx.scale(2, 2);
                  ctx.beginPath();
                  ctx.rect(0, 0, 10, 10);
                  ctx.clip();
                  ctx.fillStyle = "#005cba";
                  ctx.fillRect(0, 0, 20, 20);
                  ctx.restore();

                  // Clear a region inside the blue square
                  ctx.clearRect(12, 7, 4, 4);

                  // Path stroke + arc (clockwise in Y-down: 0..PI/2 fills bottom-right quadrant)
                  ctx.strokeStyle = "#d93025";
                  ctx.lineWidth = 4;
                  ctx.lineJoin = "round";
                  ctx.beginPath();
                  ctx.moveTo(5, 34);
                  ctx.lineTo(55, 34);
                  ctx.stroke();

                  ctx.fillStyle = "#00aa00";
                  ctx.beginPath();
                  ctx.moveTo(45, 15);
                  ctx.arc(45, 15, 10, 0, Math.PI / 2, false);
                  ctx.closePath();
                  ctx.fill();

                  // Resize resets state stack and transform
                  const beforeReset = [
                    ctx.fillStyle, ctx.lineWidth, ctx.globalAlpha, ctx.lineCap, ctx.lineJoin,
                    px(1, 1), px(18, 12), px(34, 12), px(14, 9), px(30, 34), px(50, 20), px(50, 10)
                  ].join("|");
                  ctx.save();
                  ctx.translate(20, 20);
                  ctx.fillStyle = "#ff0000";
                  c.width = 10;
                  ctx.fillRect(0, 0, 10, 10);
                  const afterReset = [ctx.fillStyle, ctx.lineWidth, px(1, 1)].join("|");
                  document.title = beforeReset + "||" + afterReset;
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        let parts = page.title.components(separatedBy: "||")
        #expect(parts.count == 2)
        let before = parts[0].components(separatedBy: "|")
        #expect(before[0] == "#00aa00")
        #expect(before[1] == "4")
        #expect(before[2] == "1")
        #expect(before[3] == "butt")
        #expect(before[4] == "round")
        #expect(before[5] == "238,238,238,255")  // background
        #expect(before[6] == "0,92,186,255")  // transformed + clipped blue square (10..30, 5..25)
        #expect(before[7] == "238,238,238,255")  // outside clip stays background
        #expect(before[8] == "0,0,0,0")  // cleared rect
        #expect(before[9] == "217,48,37,255")  // red stroked path
        #expect(before[10] == "0,170,0,255")  // arc bottom-right quadrant (clockwise in Y-down)
        #expect(before[11] == "238,238,238,255")  // arc top-right untouched
        #expect(parts[1] == "#000000|1|0,0,0,255")
    }

    @Test func ellipseBuildsRotatedAndPartialCanvasPaths() async throws {
        let page = Page(
            html: """
                <canvas width=48 height=32></canvas>
                <script>
                  const ctx = document.querySelector("canvas").getContext("2d");
                  const alpha = (x, y) => ctx.getImageData(x, y, 1, 1).data[3];
                  const errors = [];
                  const check = action => { try { action(); } catch (error) { errors.push(error.name); } };

                  ctx.fillStyle = "#007000";
                  ctx.beginPath();
                  ctx.ellipse(12, 12, 8, 3, Math.PI / 2, 0, Math.PI * 2);
                  ctx.fill();

                  ctx.strokeStyle = "#aa0000";
                  ctx.lineWidth = 1;
                  ctx.beginPath();
                  ctx.moveTo(24, 24);
                  ctx.ellipse(30, 24, 6, 4, 0, 0, Math.PI / 2);
                  ctx.stroke();

                  ctx.save();
                  ctx.translate(28, 4);
                  ctx.fillStyle = "#0000aa";
                  ctx.beginPath();
                  ctx.ellipse(4, 4, 3, 2, 0, 0, Math.PI * 2, true);
                  ctx.fill();
                  ctx.restore();

                  ctx.beginPath();
                  ctx.ellipse(1, 1, 0, 3, 0, 0, Math.PI * 2);
                  ctx.stroke();
                  check(() => ctx.ellipse(0, 0, -1, 1, 0, 0, 1));
                  check(() => ctx.ellipse(0, 0, 1, -1, 0, 0, 1));
                  check(() => ctx.ellipse(0, 0, 1, 1, 0, 0, Infinity));
                  document.title = [
                    alpha(12, 4) > 0,
                    alpha(4, 12) === 0,
                    alpha(30, 24) > 0,
                    alpha(36, 24) > 0,
                    alpha(32, 8) > 0,
                    errors.join(",")
                  ].join("|");
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|true|true|true|true|IndexSizeError,IndexSizeError")
    }

    @Test func reusablePathsCopyAndTransformAtPaintTime() async throws {
        let page = Page(
            html: """
                <canvas width="48" height="18"></canvas>
                <script>
                  const p = new Path2D("M1 1h6v6h-6Z");
                  const copy = new Path2D(p);
                  p.rect(10, 1, 5, 5);
                  copy.addPath(copy, {m41: 9});
                  const c = document.querySelector("canvas").getContext("2d");
                  c.rect(1, 10, 4, 4);
                  c.translate(20, 0);
                  c.fill(copy);
                  const pixel = (x, y) => c.getImageData(x, y, 1, 1).data[3];
                  const result = [pixel(23, 3), pixel(32, 3), pixel(41, 3),
                                  c.isPointInPath(3, 12), c.isPointInPath(p, 22, 3)];
                  c.clip(copy);
                  copy.rect(18, 1, 5, 5);
                  c.resetTransform();
                  c.clearRect(0, 0, 48, 18);
                  c.fillRect(0, 0, 48, 18);
                  result.push(pixel(31, 4), pixel(40, 4), c.isPointInPath(p, 12, 3),
                              c.isPointInPath(copy, 19, 3), c.isPointInPath(p, 19, 3));
                  document.title = result.join("|");
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "255|255|0|true|true|255|0|true|true|false")
    }

    @Test func pathQueriesUseCanvasCoordinatesAndDrawingRules() async throws {
        let page = Page(
            html: """
                <canvas></canvas>
                <script>
                  const c = document.querySelector("canvas").getContext("2d");
                  const p = new Path2D();
                  p.rect(0, 0, 12, 12);
                  p.rect(2, 2, 6, 6);
                  const result = [c.isPointInPath(p, 5, 5), c.isPointInPath(p, 5, 5, "evenodd"),
                                  c.isPointInPath(p, 12, 6), c.isPointInPath(p, NaN, 0)];
                  const line = new Path2D();
                  line.moveTo(0, 5);
                  line.lineTo(18, 5);
                  c.scale(2, 3);
                  const matrix = c.getTransform();
                  matrix.a = 7;
                  result.push(matrix instanceof DOMMatrix, matrix.a, c.getTransform().a);
                  c.setLineDash([3, 2]);
                  c.lineWidth = 2;
                  result.push(c.isPointInStroke(line, 3, 17), c.isPointInStroke(line, 8, 15),
                              c.isPointInStroke(line, 3, 19));
                  c.stroke(line);
                  result.push(c.getImageData(3, 15, 1, 1).data[3], c.getImageData(8, 15, 1, 1).data[3]);
                  document.title = result.join("|");
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|false|true|false|true|7|2|true|false|false|255|0")
    }

    @Test func pathArgumentsValidateBrandsAndMatrixAliases() async throws {
        let page = Page(
            html: """
                <canvas></canvas>
                <script>
                  const ctx = document.querySelector("canvas").getContext("2d");
                  const p = new Path2D();
                  p.rect(0, 0, 4, 4);
                  const out = new Path2D();
                  const errors = [];
                  function check(f) { try { f(); } catch (e) { errors.push(e.name); } }
                  check(() => Path2D());
                  check(() => p.addPath({}));
                  check(() => p.addPath(p, {a: 2, m11: 4}));
                  check(() => Path2D.prototype.rect.call(ctx, 0, 0, 1, 1));
                  check(() => ctx.stroke({}));
                  check(() => p.arcTo(1, 2, 4, 6, -1));
                  check(() => p.roundRect(0, 0, 9, 9, []));
                  out.addPath(p, {e: 5, f: Infinity});
                  out.addPath(p, {a: 2, m11: 2, get is2D() { throw new Error(); }});
                  errors.push(ctx.isPointInPath(out, 6, 2), ctx.isPointInPath(out, 8.5, 2));
                  document.title = errors.join(",");
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "TypeError,TypeError,TypeError,TypeError,TypeError,IndexSizeError,RangeError,true,false"
        )
    }

    @Test func canvasTextUsesFontAndTextStateForFillAndStroke() async throws {
        let page = Page(
            html: """
                <canvas width=64 height=24></canvas>
                <script>
                  const ctx = document.querySelector("canvas").getContext("2d");
                  const alpha = (x = 0, width = 64) => {
                    const bytes = ctx.getImageData(x, 0, width, 24).data;
                    let total = 0;
                    for (let index = 3; index < bytes.length; index += 4) total += bytes[index];
                    return total;
                  };
                  const defaults = [ctx.font, ctx.textAlign, ctx.textBaseline].join("|");
                  ctx.save();
                  const width = font => { ctx.font = font; return ctx.measureText("Wide").width; };
                  const keyword = width("x-large serif") === width("24px serif");
                  ctx.font = "bold italic 16px/20px serif, sans-serif";
                  const font = ctx.font;
                  ctx.textAlign = "right";
                  ctx.textBaseline = "top";
                  ctx.textAlign = "invalid";
                  ctx.textBaseline = "invalid";
                  ctx.font = "not a font";
                  const accepted = [ctx.font === font && font.includes("16px"), ctx.textAlign, ctx.textBaseline].join("|");
                  ctx.fillStyle = "#ff0000";
                  ctx.fillText("Wide", 24, 0, 12);
                  const filled = alpha();
                  const aligned = alpha(12, 12) > 0 && alpha(0, 10) === 0;
                  ctx.strokeStyle = "#0000ff";
                  ctx.strokeText("A", 50, 0);
                  const stroked = alpha();
                  ctx.fillText("A", 62, 0, 0);
                  ctx.strokeText("A", 62, 0, -1);
                  const zeroMaximumWidth = alpha();
                  ctx.restore();
                  document.title = [defaults, accepted, keyword, aligned, stroked > filled,
                    zeroMaximumWidth === stroked, ctx.textAlign, ctx.textBaseline].join("|");
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "10px sans-serif|start|alphabetic|true|right|top|true|true|true|true|start|alphabetic"
        )
    }

    @Test func canvasMeasureTextReturnsFontMetricsIndependentOfPaintingTransform() async throws {
        let page = Page(
            html: """
                <canvas></canvas>
                <script>
                  const ctx = document.querySelector("canvas").getContext("2d");
                  const failures = [];
                  function check(name, condition) { if (!condition) failures.push(name); }
                  const names = [
                    "width", "actualBoundingBoxLeft", "actualBoundingBoxRight",
                    "fontBoundingBoxAscent", "fontBoundingBoxDescent",
                    "actualBoundingBoxAscent", "actualBoundingBoxDescent",
                    "emHeightAscent", "emHeightDescent", "hangingBaseline",
                    "alphabeticBaseline", "ideographicBaseline"
                  ];
                  const single = ctx.measureText("M");
                  const wide = ctx.measureText("MMMM");
                  const controls = ctx.measureText("\\t\\n");
                  const spaces = ctx.measureText("  ");
                  const empty = ctx.measureText("");
                  ctx.scale(3, 2);
                  const transformed = ctx.measureText("M");
                  ctx.textAlign = "right";
                  const right = ctx.measureText("M");
                  ctx.textAlign = "center";
                  const center = ctx.measureText("M");
                  ctx.textAlign = "start";
                  ctx.direction = "rtl";
                  const rtlStart = ctx.measureText("M");
                  ctx.direction = "inherit";
                  document.querySelector("canvas").style.direction = "rtl";
                  const inheritedStart = ctx.measureText("M");
                  document.querySelector("canvas").style.direction = "ltr";
                  ctx.textBaseline = "top";
                  const top = ctx.measureText("M");
                  ctx.textBaseline = "hanging";
                  const hanging = ctx.measureText("M");
                  ctx.textBaseline = "middle";
                  const middle = ctx.measureText("M");
                  ctx.textBaseline = "ideographic";
                  const ideographic = ctx.measureText("M");
                  ctx.textBaseline = "bottom";
                  const bottom = ctx.measureText("M");
                  ctx.textBaseline = "alphabetic";
                  var receiver = false;
                  try { Object.getPrototypeOf(ctx).measureText.call({}, "M"); }
                  catch (error) { receiver = error.name === "TypeError"; }
                  var missingArgument = false;
                  try { ctx.measureText(); }
                  catch (error) { missingArgument = error.name === "TypeError"; }
                  check("interface", single.constructor === TextMetrics);
                  for (const name of names) check("metric." + name, Number.isFinite(single[name]));
                  check("width.grows", wide.width > single.width);
                  check("width.empty", empty.width === 0);
                  for (const [label, m] of [["alpha", single], ["top", top], ["hanging", hanging],
                      ["middle", middle], ["ideo", ideographic], ["bottom", bottom]]) {
                    check("em.height." + label, Math.abs(m.emHeightAscent + m.emHeightDescent - 10) < 0.001);
                  }
                  check("em.top", Math.abs(top.emHeightAscent) < 0.001 && Math.abs(top.emHeightDescent - 10) < 0.001);
                  check("em.bottom", Math.abs(bottom.emHeightDescent) < 0.001 && Math.abs(bottom.emHeightAscent - 10) < 0.001);
                  check("em.middle", Math.abs(middle.emHeightAscent - 5) < 0.001 && Math.abs(middle.emHeightDescent - 5) < 0.001);
                  check("baseline.zeros",
                    Math.abs(single.alphabeticBaseline) < 0.001 &&
                    Math.abs(hanging.hangingBaseline) < 0.001 &&
                    Math.abs(ideographic.ideographicBaseline) < 0.001);
                  check("font.baseline", single.fontBoundingBoxDescent === -single.ideographicBaseline);
                  check("controls.normalize", controls.width === spaces.width);
                  check("transform.independent", transformed.width === single.width);
                  check("right.left", right.actualBoundingBoxLeft > single.actualBoundingBoxLeft);
                  check("right.right", right.actualBoundingBoxRight < single.actualBoundingBoxRight);
                  check("center", center.actualBoundingBoxLeft > single.actualBoundingBoxLeft &&
                    center.actualBoundingBoxRight < single.actualBoundingBoxRight);
                  check("rtl.start", rtlStart.actualBoundingBoxLeft === right.actualBoundingBoxLeft &&
                    rtlStart.actualBoundingBoxRight === right.actualBoundingBoxRight);
                  check("inherit.direction", inheritedStart.actualBoundingBoxLeft === right.actualBoundingBoxLeft &&
                    inheritedStart.actualBoundingBoxRight === right.actualBoundingBoxRight);
                  check("baseline.top", top.actualBoundingBoxAscent < single.actualBoundingBoxAscent &&
                    top.actualBoundingBoxDescent > single.actualBoundingBoxDescent && top.alphabeticBaseline < 0);
                  check("receiver", receiver);
                  check("required.text", missingArgument);
                  document.title = failures.join(",") || "pass";
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "pass")
    }

    @Test func drawImageRespectsTransformsAndToDataURLHandlesEncodingZeroAndTaint() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CanvasImageProtocol.self]
        let session = BrowserSession(configuration: config)
        let page = Page(
            html: """
                <img id=cross src="https://other.test/pixel">
                <canvas id=src width=4 height=4></canvas>
                <canvas id=dst width=20 height=20></canvas>
                <canvas id=zero width=0 height=10></canvas>
                """,
            url: url
        )
        try await page.prepare(session: session)
        _ = try await page.evaluateConsole(
            """
            const src = document.getElementById("src");
            const sctx = src.getContext("2d");
            sctx.fillStyle = "#102030";
            sctx.fillRect(0, 0, 4, 4);

            const dst = document.getElementById("dst");
            const dctx = dst.getContext("2d");
            dctx.save();
            dctx.translate(6, 4);
            dctx.scale(2, 2);
            dctx.globalAlpha = 1;
            dctx.imageSmoothingEnabled = false;
            dctx.drawImage(src, 0, 0);
            dctx.restore();

            const inside = Array.from(dctx.getImageData(10, 8, 1, 1).data).join(",");
            const outside = Array.from(dctx.getImageData(2, 2, 1, 1).data).join(",");
            const png = dst.toDataURL();
            const zero = document.getElementById("zero").toDataURL();

            dctx.drawImage(document.getElementById("cross"), 0, 0);
            let tainted = "none";
            try { dst.toDataURL(); } catch (e) { tainted = e.name; }
            try { dst.toBlob(() => {}); } catch (e) { tainted += e.name; }
            dst.setAttribute("data-png", png);
            document.title = [inside, outside, png.startsWith("data:image/png;base64,"), zero, tainted].join("|");
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "16,32,48,255|0,0,0,0|true|data:,|SecurityErrorSecurityError")
        let dstNode = try #require(page.document.descendants.first { $0["id"] == "dst" })
        let encoded = try #require(dstNode["data-png"])
        let prefix = "data:image/png;base64,"
        #expect(encoded.hasPrefix(prefix))
        let pngData = try #require(Data(base64Encoded: String(encoded.dropFirst(prefix.count))))
        let source = try #require(CGImageSourceCreateWithData(pngData as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(decoded.width == 20 && decoded.height == 20)
    }

    @Test func gradientStylesRetainLiveStopsAndUseThePaintTransform() async throws {
        let page = Page(
            html: """
                <canvas width=16 height=8></canvas>
                <script>
                  const ctx = document.querySelector("canvas").getContext("2d");
                  const pixel = (x, y) => Array.from(ctx.getImageData(x, y, 1, 1).data).join(",");
                  const g = ctx.createLinearGradient(0, 0, "8", 0);
                  g.addColorStop(1, "blue");
                  g.addColorStop(0, "red");
                  ctx.fillStyle = g;
                  ctx.fillRect(0, 0, 8, 2);
                  ctx.save();
                  ctx.fillStyle = "black";
                  ctx.restore();
                  g.addColorStop(0.5, "red");
                  g.addColorStop(0.5, "blue");
                  ctx.fillRect(0, 2, 8, 2);

                  // A sheared gradient has a different boundary on each row.
                  ctx.setTransform(1, 0, 1, 1, 0, 0);
                  ctx.strokeStyle = g;
                  ctx.lineWidth = 2;
                  ctx.beginPath();
                  ctx.moveTo(0, 6);
                  ctx.lineTo(8, 6);
                  ctx.stroke();

                  const flat = ctx.createLinearGradient(1, 1, 1, 1);
                  flat.addColorStop(0, "lime");
                  ctx.resetTransform();
                  ctx.fillStyle = flat;
                  ctx.fillRect(0, 2, 8, 2);
                  const solid = ctx.createLinearGradient(0, 0, 1, 0);
                  solid.addColorStop(0.5, "lime");
                  ctx.fillStyle = solid;
                  ctx.fillRect(8, 0, 4, 2);

                  const checks = {
                    identity: g instanceof CanvasGradient && ctx.strokeStyle === g,
                    original: ctx.getImageData(4, 0, 1, 1).data[0] > 0,
                    saved: pixel(3, 2) === "255,0,0,255" && pixel(4, 2) === "0,0,255,255",
                    shear: pixel(8, 5) === "255,0,0,255" && pixel(11, 6) === "0,0,255,255",
                    srgb: pixel(10, 0) === "0,255,0,255"
                  };
                  document.title = Object.keys(checks).filter(key => !checks[key]).join(",") || "pass";
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "pass")
    }

    @Test func radialGradientsExtendTheirStopsAndIgnoreIdenticalCircles() async throws {
        let page = Page(
            html: """
                <canvas width=16 height=4></canvas>
                <script>
                  const ctx = document.querySelector("canvas").getContext("2d");
                  const pixel = x => Array.from(ctx.getImageData(x, 1, 1, 1).data).join(",");
                  const g = ctx.createRadialGradient(2, 1, 1, 3, 1, 4);
                  g.addColorStop(0, "red");
                  g.addColorStop(1, "blue");
                  ctx.translate(2, 0);
                  ctx.fillStyle = g;
                  ctx.fillRect(0, 0, 14, 4);
                  const same = ctx.createRadialGradient(1, 0, 2, 1, 0, 2);
                  same.addColorStop(0, "lime");
                  ctx.fillStyle = same;
                  ctx.fillRect(0, 0, 14, 4);
                  document.title = [g instanceof CanvasGradient, pixel(0), pixel(4), pixel(11)].join("|");
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|0,0,0,0|255,0,0,255|0,0,255,255")
    }

    @Test func gradientArgumentConversionsPrecedeStopValidation() async throws {
        let page = Page(
            html: """
                <canvas></canvas>
                <script>
                  const ctx = document.querySelector("canvas").getContext("2d");
                  const g = ctx.createLinearGradient(0, 0, 5, 0);
                  const errors = [];
                  function check(action) {
                    try { action(); } catch (error) { errors.push(error.name); }
                  }
                  check(() => ctx.createLinearGradient(1, 0, 1, Infinity));
                  check(() => ctx.createRadialGradient(0, 0, -1, 0, 0, NaN));
                  check(() => ctx.createRadialGradient(0, 0, 1, 0, 0, -2));
                  check(() => g.addColorStop(NaN, "red"));
                  check(() => g.addColorStop(-1, "red"));
                  check(() => g.addColorStop(0, "not-a-color"));
                  check(() => g.addColorStop(2, { toString() { throw new RangeError(); } }));
                  document.title = errors.join(",");
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title == "TypeError,TypeError,IndexSizeError,TypeError,IndexSizeError,SyntaxError,RangeError"
        )
    }

    @Test func patternsAndLineDashesRenderAndRespectStateStack() async throws {
        let page = Page(
            html: """
                <canvas id=tile width=2 height=2></canvas>
                <canvas id=out width=12 height=12></canvas>
                <script>
                  const tile = document.getElementById("tile");
                  const tctx = tile.getContext("2d");
                  tctx.fillStyle = "#ff0000";
                  tctx.fillRect(0, 0, 1, 1);
                  tctx.fillStyle = "#0000ff";
                  tctx.fillRect(1, 0, 1, 1);
                  tctx.fillRect(0, 1, 1, 1);
                  tctx.fillStyle = "#00ff00";
                  tctx.fillRect(1, 1, 1, 1);

                  const out = document.getElementById("out");
                  const ctx = out.getContext("2d");
                  const pat = ctx.createPattern(tile, "repeat");
                  const patDefault = ctx.createPattern(tile, null);
                  let invalid = "none";
                  try { ctx.createPattern(tile, "bogus"); } catch (e) { invalid = e.name; }

                  ctx.save();
                  ctx.fillStyle = pat;
                  const sameRef = ctx.fillStyle === pat;
                  ctx.fillRect(0, 0, 6, 4);
                  pat.setTransform({ a: 1, b: 0, c: 0, d: 1, e: 1, f: 0 });
                  ctx.fillRect(6, 0, 4, 4);
                  ctx.restore();
                  const restoredColor = ctx.fillStyle;

                  ctx.setLineDash([2, 2]);
                  ctx.lineDashOffset = 0;
                  ctx.strokeStyle = "#112233";
                  ctx.lineWidth = 1;
                  ctx.beginPath();
                  ctx.moveTo(0, 8.5);
                  ctx.lineTo(10, 8.5);
                  ctx.stroke();

                  ctx.setLineDash([3]);
                  const doubled = ctx.getLineDash().join(",");
                  ctx.setLineDash([-1, 2]);
                  const afterInvalidDash = ctx.getLineDash().join(",");

                  const px = (x, y) => Array.from(ctx.getImageData(x, y, 1, 1).data).join(",");
                  document.title = [
                    pat instanceof CanvasPattern,
                    patDefault instanceof CanvasPattern,
                    invalid,
                    sameRef,
                    restoredColor,
                    px(0, 0),
                    px(1, 0),
                    px(2, 0),
                    px(7, 0),
                    px(1, 8),
                    px(3, 8),
                    doubled,
                    afterInvalidDash
                  ].join("|");
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "true|true|SyntaxError|true|#000000|255,0,0,255|0,0,255,255|255,0,0,255|255,0,0,255|17,34,51,255|0,0,0,0|3,3|3,3"
        )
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
