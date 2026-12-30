import CoreGraphics
import Foundation
import ImageIO
import Networking
import Testing

@testable import Web

@Suite struct ImageBitmapTests {
    private let url = URL(string: "https://example.org/")!

    /// Build a tiny synthetic 2x2 PNG:
    /// top-left: red (255,0,0,255), top-right: green (0,255,0,255),
    /// bottom-left: blue (0,0,255,255), bottom-right: yellow (255,255,0,255).
    private static func makeSyntheticPNGData() throws -> Data {
        let pixels: [UInt8] = [
            255, 0, 0, 255, 0, 255, 0, 255,
            0, 0, 255, 255, 255, 255, 0, 255,
        ]
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
        let format = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )
        let image = try #require(
            CGImage(
                width: 2,
                height: 2,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: 8,
                space: space,
                bitmapInfo: format,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        )
        let output = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        return output as Data
    }

    @Test func createImageBitmapSupportsBlobImageDataCanvasCropFlipResizeAndClose() async throws {
        let pngBase64 = try Self.makeSyntheticPNGData().base64EncodedString()
        let page = Page(
            html: """
                <canvas id="src" width="2" height="2"></canvas>
                <canvas id="dst" width="2" height="2"></canvas>
                <script>
                  (async () => {
                    const checks = [];
                    try { new ImageBitmap(); checks.push("constructed"); } catch (e) { checks.push(e.name); }

                    const bin = atob("\(pngBase64)");
                    const bytes = new Uint8Array(bin.length);
                    for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
                    const blob = new Blob([bytes], { type: "image/png" });
                    const fromBlob = await createImageBitmap(blob);
                    checks.push(fromBlob instanceof ImageBitmap, fromBlob.width, fromBlob.height);

                    const dst = document.getElementById("dst");
                    const dctx = dst.getContext("2d");
                    dctx.drawImage(fromBlob, 0, 0);
                    checks.push(Array.from(dctx.getImageData(0, 0, 2, 2).data).join(","));

                    // Invalid and empty blob bytes reject with InvalidStateError.
                    for (const bad of [new Blob([]), new Blob(["not an image"], { type: "image/png" })]) {
                      try { await createImageBitmap(bad); checks.push("unexpected"); }
                      catch (e) { checks.push(e.name); }
                    }

                    // Zero crop dimensions reject with RangeError.
                    try { await createImageBitmap(fromBlob, 0, 0, 0, 1); checks.push("unexpected"); }
                    catch (e) { checks.push(e.name); }

                    // Crop bottom-right 1x1 pixel (yellow) from blob.
                    const cropped = await createImageBitmap(blob, 1, 1, 1, 1);
                    dctx.clearRect(0, 0, 2, 2);
                    dctx.drawImage(cropped, 0, 0);
                    checks.push(cropped.width, cropped.height, Array.from(dctx.getImageData(0, 0, 1, 1).data).join(","));

                    // flipY swaps top row (red, green) and bottom row (blue, yellow).
                    const flipped = await createImageBitmap(fromBlob, { imageOrientation: "flipY" });
                    dctx.clearRect(0, 0, 2, 2);
                    dctx.drawImage(flipped, 0, 0);
                    checks.push(Array.from(dctx.getImageData(0, 0, 2, 2).data).join(","));

                    // Resize with explicit width/height.
                    const resized = await createImageBitmap(fromBlob, { resizeWidth: 4, resizeHeight: 3 });
                    checks.push(resized.width, resized.height);

                    // ImageData source + createPattern.
                    const id = new ImageData(new Uint8ClampedArray([10, 20, 30, 255]), 1, 1);
                    const fromID = await createImageBitmap(id);
                    const pat = dctx.createPattern(fromID, "repeat");
                    dctx.fillStyle = pat;
                    dctx.fillRect(0, 0, 2, 2);
                    checks.push(Array.from(dctx.getImageData(1, 1, 1, 1).data).join(","));

                    // HTMLCanvasElement source snapshots pixels independently.
                    const src = document.getElementById("src");
                    const sctx = src.getContext("2d");
                    sctx.fillStyle = "#123456";
                    sctx.fillRect(0, 0, 2, 2);
                    const fromCanvas = await createImageBitmap(src);
                    sctx.clearRect(0, 0, 2, 2);
                    dctx.clearRect(0, 0, 2, 2);
                    dctx.drawImage(fromCanvas, 0, 0);
                    checks.push(Array.from(dctx.getImageData(0, 0, 1, 1).data).join(","));

                    // close() zeros dimensions and invalidates drawImage / createPattern / createImageBitmap.
                    fromBlob.close();
                    checks.push(fromBlob.width, fromBlob.height);
                    try { dctx.drawImage(fromBlob, 0, 0); checks.push("drew-closed"); } catch (e) { checks.push(e.name); }
                    try { dctx.createPattern(fromBlob, "repeat"); checks.push("pat-closed"); } catch (e) { checks.push(e.name); }
                    try { await createImageBitmap(fromBlob); checks.push("recreated"); } catch (e) { checks.push(e.name); }

                    document.title = checks.join("|");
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
                    "TypeError",
                    "true", "2", "2",
                    "255,0,0,255,0,255,0,255,0,0,255,255,255,255,0,255",
                    "InvalidStateError", "InvalidStateError",
                    "RangeError",
                    "1", "1", "255,255,0,255",
                    "0,0,255,255,255,255,0,255,255,0,0,255,0,255,0,255",
                    "4", "3",
                    "10,20,30,255",
                    "18,52,86,255",
                    "0", "0",
                    "InvalidStateError", "InvalidStateError", "InvalidStateError",
                ].joined(separator: "|")
        )
    }

    @Test func createImageBitmapSupportsHTMLImageElementSource() async throws {
        let pngBase64 = try Self.makeSyntheticPNGData().base64EncodedString()
        let page = Page(
            html: """
                <title>pending</title>
                <img id="ok" src="data:image/png;base64,\(pngBase64)">
                <img id="bad" src="data:image/png;base64,AAAA">
                <canvas id="out" width="2" height="2"></canvas>
                <script>
                  window.addEventListener("load", async () => {
                    const out = [];
                    const img = document.getElementById("ok");
                    const bm = await createImageBitmap(img);
                    out.push(bm.width, bm.height);
                    const ctx = document.getElementById("out").getContext("2d");
                    ctx.drawImage(bm, 0, 0);
                    out.push(Array.from(ctx.getImageData(0, 0, 1, 1).data).join(","));
                    try {
                      await createImageBitmap(document.getElementById("bad"));
                      out.push("unexpected");
                    } catch (e) {
                      out.push(e.name);
                    }
                    document.title = out.join("|");
                  });
                </script>
                """,
            url: url
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        for _ in 0..<20 where page.title == "pending" {
            _ = try await page.runDueTask(session: session)
        }
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "2|2|255,0,0,255|InvalidStateError")
    }

    @Test func imageBitmapStructuredCloneAndTransferDetachSource() async throws {
        let page = Page(
            html: """
                <canvas width="1" height="1"></canvas>
                <script>
                  (async () => {
                    const out = [];
                    const id = new ImageData(new Uint8ClampedArray([9, 80, 170, 255]), 1, 1);
                    const original = await createImageBitmap(id);

                    // Clone leaves original intact and independent.
                    const clone = structuredClone(original);
                    out.push(clone instanceof ImageBitmap, clone !== original, original.width, clone.width);
                    clone.close();
                    out.push(clone.width, original.width);

                    // Transfer detaches original while keeping dimensions and pixels on destination.
                    const moved = structuredClone(original, { transfer: [original] });
                    out.push(original.width, original.height, moved.width, moved.height);
                    const ctx = document.querySelector("canvas").getContext("2d");
                    ctx.drawImage(moved, 0, 0);
                    out.push(Array.from(ctx.getImageData(0, 0, 1, 1).data).join(","));

                    // Cloning or transferring a detached bitmap throws DataCloneError.
                    try { structuredClone(original); out.push("unexpected"); } catch (e) { out.push(e.name); }
                    try { structuredClone(original, { transfer: [original] }); out.push("unexpected"); }
                    catch (e) { out.push(e.name); }

                    document.title = out.join("|");
                  })();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|true|1|1|0|1|0|0|1|1|9,80,170,255|DataCloneError|DataCloneError")
    }

    @Test func imageBitmapIsExposedInDedicatedWorkers() async {
        let worker = DedicatedWorkerRuntime()
        _ = await worker.run(
            """
            let summary = "";
            (async () => {
              const id = new ImageData(new Uint8ClampedArray([1, 2, 3, 255]), 1, 1);
              const bm = await createImageBitmap(id);
              const moved = structuredClone(bm, { transfer: [bm] });
              summary = [moved instanceof ImageBitmap, bm.width, moved.width, moved.height].join(":");
            })();
            """
        )
        let check = await worker.run("summary")
        #expect(check == .value("true:0:1:1"))
    }

    @Test func promiseRejectionEventDispatchesUnhandledAndHandledLifecycle() async throws {
        let page = Page(
            html: """
                <title>pending</title>
                <script>
                  const log = [];
                  // Constructor validation.
                  try { new PromiseRejectionEvent("unhandledrejection"); log.push("no-init"); }
                  catch (e) { log.push(e.name); }
                  try { new PromiseRejectionEvent("unhandledrejection", {}); log.push("no-promise"); }
                  catch (e) { log.push(e.name); }
                  const sample = Promise.resolve("ok");
                  const synthetic = new PromiseRejectionEvent("unhandledrejection", { promise: sample });
                  log.push(
                    synthetic instanceof Event,
                    synthetic instanceof PromiseRejectionEvent,
                    synthetic.promise === sample,
                    synthetic.reason === undefined,
                    synthetic.isTrusted
                  );

                  const reason = { code: 42 };
                  let rejected;
                  window.addEventListener("unhandledrejection", (e) => {
                    log.push(
                      e.type,
                      e instanceof PromiseRejectionEvent,
                      e.isTrusted,
                      e.cancelable,
                      e.promise === rejected,
                      e.reason === reason
                    );
                    e.preventDefault();
                    setTimeout(() => rejected.catch(() => {}), 0);
                  });
                  window.onrejectionhandled = (e) => {
                    log.push(
                      e.type,
                      e instanceof PromiseRejectionEvent,
                      e.isTrusted,
                      e.cancelable,
                      e.promise === rejected,
                      e.reason === reason
                    );
                    document.title = log.join("|");
                  };

                  rejected = Promise.reject(reason);
                </script>
                """,
            url: url
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        // preventDefault() suppressed console/diagnostic reporting of the unhandled rejection.
        #expect(page.console.snapshot.isEmpty)
        #expect(page.diagnostics.isEmpty)
        // The unhandled event precedes the timer that attaches .catch and queues rejectionhandled.
        for _ in 0..<5 where page.title == "pending" {
            _ = try await page.runDueTask(session: session)
        }
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == [
                    "TypeError", "TypeError",
                    "true", "true", "true", "true", "false",
                    "unhandledrejection", "true", "true", "true", "true", "true",
                    "rejectionhandled", "true", "true", "false", "true", "true",
                ].joined(separator: "|")
        )
    }

    @Test func aRejectionHandlerCannotStarveAnAlreadyDueTimer() async throws {
        let page = Page(
            html: """
                <title>order</title>
                <script>
                  onunhandledrejection = e => {
                    e.preventDefault();
                    document.title += e.reason;
                    if (e.reason === "a") Promise.reject("b");
                  };
                  Promise.reject("a");
                  setTimeout(() => document.title += "t", 0);
                </script>
                """,
            url: url
        )
        let session = BrowserSession()
        defer { page.close() }
        try await page.prepare(session: session)
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        #expect(page.title == "ordertab")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func uncanceledUnhandledRejectionStillReportsToConsole() async throws {
        let page = Page(
            html: """
                <title>pending</title>
                <script>
                  window.onunhandledrejection = (e) => {
                    document.title = e.reason;
                  };
                  const handled = Promise.reject("handled");
                  Promise.reject("uncanceled");
                </script>
                <script>
                  queueMicrotask(() => handled.catch(() => {}));
                </script>
                """,
            url: url
        )
        let session = BrowserSession()
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.title == "pending")
        #expect(page.console.snapshot.isEmpty)
        _ = try await page.runDueTask(session: session)
        #expect(page.title == "uncanceled")
        #expect(page.console.snapshot.map(\.message) == ["uncanceled"])
        #expect(page.diagnostics == [.scriptRuntimeFailure])
    }

    @Test func geolocationPositionErrorAndNavigatorGeolocationReportUnavailableAsynchronously() async throws {
        let page = Page(
            html: """
                <title>pending</title>
                <script>
                  const out = [];
                  out.push(
                    GeolocationPositionError.PERMISSION_DENIED,
                    GeolocationPositionError.POSITION_UNAVAILABLE,
                    GeolocationPositionError.TIMEOUT,
                    GeolocationPositionError.prototype.PERMISSION_DENIED,
                    GeolocationPositionError.prototype.POSITION_UNAVAILABLE,
                    GeolocationPositionError.prototype.TIMEOUT
                  );
                  try { new GeolocationPositionError(); out.push("constructed"); } catch (e) { out.push(e.name); }
                  out.push(navigator.geolocation instanceof Geolocation);

                  let syncCheck = "before";
                  navigator.geolocation.getCurrentPosition(
                    () => out.push("unexpected-success"),
                    (err) => {
                      out.push(
                        syncCheck,
                        err instanceof GeolocationPositionError,
                        err.code === GeolocationPositionError.POSITION_UNAVAILABLE,
                        err.message
                      );
                    }
                  );
                  const cancelledWatch = navigator.geolocation.watchPosition(
                    () => out.push("unexpected-watch"),
                    () => out.push("cancelled-fired")
                  );
                  navigator.geolocation.clearWatch(cancelledWatch);
                  const activeWatch = navigator.geolocation.watchPosition(
                    () => out.push("unexpected-watch2"),
                    (err) => {
                      out.push(activeWatch > 0, err instanceof GeolocationPositionError, err.code);
                      document.title = out.join("|");
                    }
                  );
                  syncCheck = "after";
                </script>
                """,
            url: url
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        #expect(page.title == "pending")
        for _ in 0..<10 where page.title == "pending" {
            _ = try await page.runDueTask(session: session)
        }
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "1|2|3|1|2|3|TypeError|true|after|true|true|Geolocation is unavailable|true|true|2"
        )
    }
}
