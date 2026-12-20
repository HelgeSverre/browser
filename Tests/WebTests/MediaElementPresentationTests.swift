import CoreVideo
import Foundation
import Networking
import Testing
import WebRTC

@testable import Web

@Suite("Media element stream presentation")
struct MediaElementPresentationTests {
    @Test func videoSourceObjectRetainsAMediaStreamAndClearsWithNull() async throws {
        let page = Page(
            html: """
                <video></video>
                <script>
                const video = document.querySelector("video");
                const stream = new MediaStream();
                video.srcObject = stream;
                const retained = video.srcObject === stream;
                video.srcObject = null;
                document.title = [retained, video.srcObject === null].join(",");
                </script>
                """,
            url: URL(string: "https://media.example.test/")!
        )
        defer { page.close() }

        try await page.prepare(session: BrowserSession())

        #expect(page.title == "true,true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func remoteVideoFramesReachTheBoundPresentationSurface() async throws {
        let page = Page(
            html: "<script>void 0;</script><video></video>",
            url: URL(string: "https://media.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())

        let bridge = try #require(page.scripts)
        let trackObject = try ScriptMedia.makeRemoteTrack(kind: .video, in: bridge)
        let streamObject = try ScriptMedia.makeRemoteStream(
            tracks: [trackObject],
            in: bridge.context,
            events: bridge.events
        )
        bridge.context.setHostFunction("remoteStream") { _ in .object(streamObject) }
        _ = try bridge.context.evaluate("document.querySelector('video').srcObject = remoteStream()")

        let track = try #require(trackObject.hostState as? ScriptMediaTrack)
        let sink = track.makeIncomingFrameSink()
        let buffer = try makePixelBuffer(width: 2, height: 1)
        sink.deliver(
            .video(
                RTCVideoFrame(
                    pixelBuffer: buffer,
                    timestamp: try RTCMediaTime(value: 0, timescale: 90_000)
                )
            )
        )

        let update = bridge.mediaPresentation.deliver(before: nil)
        let video = try #require(page.document.descendants.first { $0.tag == "video" })
        let image = try #require(bridge.mediaPresentation.image(for: video))
        #expect(update.didPresent)
        #expect(update.sizeChanged)
        #expect(image.bitmap.width == 2)
        #expect(image.bitmap.height == 1)
    }

    private func makePixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
            &buffer
        )
        guard status == kCVReturnSuccess, let buffer else { throw WebRTCCodecError.native(status: status) }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            throw WebRTCCodecError.malformedAccessUnit
        }
        base.initializeMemory(as: UInt8.self, repeating: 0, count: CVPixelBufferGetDataSize(buffer))
        return buffer
    }
}
