import CoreVideo
import Foundation
import Networking
import Testing
import WebRTC

@testable import Web

@Suite("Canvas media capture")
struct CanvasCaptureTests {
    @Test(arguments: [false, true], [false, true])
    func canvasFramesDeliverPaintedPixelsToTheSender(manual: Bool, headless: Bool) async throws {
        let page = Page(
            html: "<canvas width=1 height=1></canvas><script>void 0</script>",
            url: URL(string: "https://canvas.example.test/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let bridge = try #require(page.scripts)
        let value = try bridge.context.evaluate(
            """
            const canvas = document.querySelector("canvas");
            const ctx = canvas.getContext("2d");
            const track = canvas.captureStream(\(manual ? "0" : "")).getVideoTracks()[0];
            function paint(color) { ctx.fillStyle = color; ctx.fillRect(0, 0, 1, 1); }
            track;
            """
        )
        let (owner, track) = try ScriptMediaTrack.require(value)
        let (pixels, signal) = AsyncStream<[UInt8]>.makeStream()
        track.setOutgoingFrameHandler(for: owner) { frame in
            guard case .video(let video) = frame else { return }
            let buffer = video.pixelBuffer
            guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
            signal.yield(
                Array(UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt8.self), count: 4))
            )
        }
        defer { track.stop() }
        if headless {
            let result = try await page.automationEvaluate(
                expression: """
                    (async () => {
                      for (const color of ['red', 'green', 'blue']) {
                        if (color === 'blue') track.requestFrame();
                        paint(color);
                        await new Promise(resolve => setTimeout(resolve, 10));
                      }
                    })()
                    """,
                awaitPromise: true,
                session: session
            )
            #expect(result.exceptionDetails == nil)
        } else {
            for script in ["paint('red')", "paint('green')", "track.requestFrame(); paint('blue')"] {
                _ = try bridge.context.evaluate(script)
                bridge.canvases.didPresentFrame()
            }
        }
        let timeout = Task {
            try await Task.sleep(for: eventWaitLimit)
            signal.finish()
        }
        defer { timeout.cancel() }
        var iterator = pixels.makeAsyncIterator()
        let first = await iterator.next()
        let next = await iterator.next()
        #expect(first == [0, 0, 255, 255])
        #expect(next == (manual ? [255, 0, 0, 255] : [0, 128, 0, 255]))
        #expect(page.diagnostics.isEmpty)
    }

    @Test func canvasCaptureCreatesTheWebIDLSpecializedTrackAndRetainsItsCanvas() async throws {
        let page = Page(
            html: """
                <canvas width=4 height=2></canvas>
                <script>
                const canvas = document.querySelector('canvas');
                const stream = canvas.captureStream(0);
                const track = stream.getVideoTracks()[0];
                const clone = track.clone();
                let negative;
                try { canvas.captureStream(-1); } catch (error) { negative = error.name; }
                track.requestFrame();
                track.stop();
                document.title = [
                  stream.getTracks().length,
                  track instanceof CanvasCaptureMediaStreamTrack,
                  track.canvas === canvas,
                  clone.canvas === canvas,
                  track.readyState,
                  Object.keys(track.getSettings()).join(','),
                  negative
                ].join('|');
                </script>
                """,
            url: URL(string: "https://canvas.example.test/")!
        )
        defer { page.close() }

        try await page.prepare(session: BrowserSession())

        #expect(page.title == "1|true|true|true|ended||NotSupportedError")
        #expect(page.diagnostics.isEmpty)
    }
}
