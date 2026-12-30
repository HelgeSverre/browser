import CoreVideo
import Foundation
import Networking
import Synchronization
import Testing
import WebRTC

@testable import Web

@Suite("Media element stream presentation")
struct MediaElementPresentationTests {

    private final class LocalVideoSource: ScriptMediaRawFrameSource, @unchecked Sendable {
        private let lock = NSLock()
        private var handlers: [UUID: (RTCTrackRawFrame) -> Void] = [:]

        var videoSettings: ScriptVideoSettings? {
            .init(width: 2, height: 1, frameRate: 30)
        }

        var handlerCount: Int { lock.withLock { handlers.count } }

        func stop() {
            lock.withLock { handlers.removeAll() }
        }

        func configureVideo(_ settings: ScriptVideoSettings) throws {
            throw ScriptMediaCaptureError.notReadable
        }

        func addRawFrameHandler(_ handler: @escaping (RTCTrackRawFrame) -> Void) -> UUID {
            let identifier = UUID()
            lock.withLock { handlers[identifier] = handler }
            return identifier
        }

        func removeRawFrameHandler(_ identifier: UUID) {
            _ = lock.withLock { handlers.removeValue(forKey: identifier) }
        }

        func emit(_ pixelBuffer: CVPixelBuffer) throws {
            let frame = RTCVideoFrame(
                pixelBuffer: pixelBuffer,
                timestamp: try RTCMediaTime(value: 0, timescale: 90_000)
            )
            let handlers = lock.withLock { Array(handlers.values) }
            for handler in handlers { handler(.video(frame)) }
        }
    }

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

    @Test func slowDocumentTurnsDoNotStarveOtherPlayers() async throws {
        let clock = Mutex(ContinuousClock.now)
        let page = Page(
            html: "<script>void 0;</script><audio muted autoplay></audio><audio muted autoplay></audio>",
            url: URL(string: "https://media.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession(), now: { clock.withLock { $0 } })
        let bridge = try #require(page.scripts)
        let audio = try ScriptMedia.makeRemoteTrack(kind: .audio, in: bridge)
        let stream = try ScriptMedia.makeStream(tracks: [audio], in: bridge.context, events: bridge.events)
        bridge.context.setHostFunction("remoteStream") { _ in .object(stream) }
        _ = try bridge.context.evaluate(
            """
            const updated = new Set();
            for (const player of document.querySelectorAll('audio')) {
                player.addEventListener('timeupdate', () => updated.add(player));
                player.srcObject = remoteStream();
            }
            """
        )
        bridge.checkpoint()
        let track = try #require(audio.hostState as? ScriptMediaTrack)
        let pcm = try RTCPCMFrame(samples: [0], sampleRate: 48000, channelCount: 1)
        track.makeIncomingFrameSink().deliver(.audio(pcm, timestamp: 0))
        let presentation = bridge.mediaPresentation
        _ = try presentation.deliver(before: nil, in: bridge)
        // Both timers are overdue on each turn. The oldest deadline must
        // advance so later frame notifications get a turn as well.
        for _ in 0..<2 {
            clock.withLock { $0 += .seconds(1) }
            let deadline = try #require(presentation.nextDeadline)
            _ = try presentation.deliver(before: deadline, in: bridge)
        }
        #expect(try bridge.context.evaluate("updated.size").description == "2")
    }

    @Test func addingAnAudibleTrackRechecksPlaybackPermission() async throws {
        let page = Page(
            html: "<script>void 0;</script><video autoplay></video>",
            url: URL(string: "https://media.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        let bridge = try #require(page.scripts)
        let video = try ScriptMedia.makeRemoteTrack(kind: .video, in: bridge)
        let audio = try ScriptMedia.makeRemoteTrack(kind: .audio, in: bridge)
        let stream = try ScriptMedia.makeStream(tracks: [video], in: bridge.context, events: bridge.events)
        bridge.context.setHostFunction("remoteStream") { _ in .object(stream) }
        bridge.context.setHostFunction("remoteAudio") { _ in .object(audio) }
        _ = try bridge.context.evaluate(
            "const player = document.querySelector('video'); player.srcObject = remoteStream()"
        )
        bridge.checkpoint()
        #expect(try bridge.context.evaluate("player.paused").description == "false")
        _ = try bridge.context.evaluate("remoteStream().addTrack(remoteAudio())")
        bridge.checkpoint()
        #expect(try bridge.context.evaluate("player.paused").description == "true")
    }

    @Test(arguments: ["audio", "video"])
    func audioOnlyStreamStartsOnPCMAndPauses(tag: String) async throws {
        let clock = Mutex(ContinuousClock.now)
        let page = Page(
            html: "<script>void 0;</script><\(tag) muted></\(tag)>",
            url: URL(string: "https://media.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession(), now: { clock.withLock { $0 } })
        let bridge = try #require(page.scripts)
        let output = TestWebAudioOutput()
        bridge.audio.makeWebAudioOutput = { _ in output }
        let object = try ScriptMedia.makeRemoteTrack(kind: .audio, in: bridge)
        let stream = try ScriptMedia.makeStream(tracks: [object], in: bridge.context, events: bridge.events)
        let track = try #require(object.hostState as? ScriptMediaTrack)
        let sink = track.makeIncomingFrameSink()
        bridge.context.setHostFunction("remoteStream") { _ in .object(stream) }
        _ = try bridge.context.evaluate(
            """
            const player = document.querySelector('audio,video');
            player.srcObject = remoteStream();
            player.play().then(() => document.title = 'playing', e => document.title = e.name);
            """
        )
        bridge.checkpoint()
        let pcm = try RTCPCMFrame(samples: [16384, -16384], sampleRate: 48000, channelCount: 1)
        sink.deliver(.audio(pcm, timestamp: 0))
        _ = try bridge.mediaPresentation.deliver(before: nil, in: bridge)
        bridge.checkpoint()
        #expect(page.title == "playing")
        clock.withLock { $0 += .seconds(1) }
        let state = try bridge.context.evaluate(
            "[player.srcObject === remoteStream(), player.paused, player.readyState, player.currentTime].join()"
        )
        #expect(state.description == "true,false,4,1")
        #expect(output.frames.isEmpty)
        bridge.audio.activated = true
        _ = try bridge.context.evaluate("player.volume = 0.5; player.muted = false")
        sink.deliver(.audio(pcm, timestamp: 1))
        #expect(output.frames.first?.samples == [0.25, -0.25])
        _ = try bridge.context.evaluate("player.pause()")
        sink.deliver(.audio(pcm, timestamp: 2))
        #expect(output.frames.count == 1)
        clock.withLock { $0 += .seconds(1) }
        #expect(
            try bridge.context.evaluate("[player.paused,player.currentTime].join()").description == "true,1"
        )
        _ = try bridge.context.evaluate("player.srcObject = null")
        #expect(output.stopped)
        #expect(
            try bridge.context.evaluate("[player.srcObject === null,player.readyState].join()").description
                == "true,0"
        )
    }

    @Test(arguments: [false, true])
    func remoteVideoFramesReachTheBoundPresentationSurface(addAfterBinding: Bool) async throws {
        let page = Page(
            html: "<script>void 0;</script><video></video>",
            url: URL(string: "https://media.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())

        let bridge = try #require(page.scripts)
        let trackObject = try ScriptMedia.makeRemoteTrack(kind: .video, in: bridge)
        let streamObject = try ScriptMedia.makeStream(
            tracks: addAfterBinding ? [] : [trackObject],
            in: bridge.context,
            events: bridge.events
        )
        bridge.context.setHostFunction("remoteStream") { _ in .object(streamObject) }
        _ = try bridge.context.evaluate("document.querySelector('video').srcObject = remoteStream()")
        if addAfterBinding {
            bridge.context.setHostFunction("remoteTrack") { _ in .object(trackObject) }
            _ = try bridge.context.evaluate("remoteStream().addTrack(remoteTrack())")
            bridge.checkpoint()
        }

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

        let update = try bridge.mediaPresentation.deliver(before: nil, in: bridge)
        let video = try #require(page.document.descendants.first { $0.tag == "video" })
        let image = try #require(bridge.mediaPresentation.image(for: video))
        #expect(update.didPresent)
        #expect(update.sizeChanged)
        #expect(image.bitmap.width == 2)
        #expect(image.bitmap.height == 1)
        let sample = page.layout(viewport: CGSize(width: 320, height: 240)).displayList.sampled(at: .now)
        #expect(sample.videoFrames.contains { $0 === image.bitmap })
    }

    @Test func localVideoFramesReachAndDetachFromTheBoundPresentationSurface() async throws {
        let clock = Mutex(ContinuousClock.now)
        let page = Page(
            html: "<script>void 0;</script><video muted autoplay></video>",
            url: URL(string: "https://media.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession(), now: { clock.withLock { $0 } })

        let bridge = try #require(page.scripts)
        let source = LocalVideoSource()
        let stream = try ScriptMedia.makeLocalStream(kind: .video, source: source, in: bridge)
        bridge.context.setHostFunction("localStream") { _ in .object(stream) }
        _ = try bridge.context.evaluate(
            """
            const video = document.querySelector('video');
            window.mediaEvents = [];
            for (const type of ['play', 'waiting', 'loadedmetadata', 'loadeddata', 'canplay', 'canplaythrough', 'playing', 'pause'])
              video.addEventListener(type, () => window.mediaEvents.push(type));
            video.srcObject = localStream();
            """
        )
        #expect(source.handlerCount == 1)
        bridge.checkpoint()

        let buffer = try makePixelBuffer(width: 2, height: 1)
        try source.emit(buffer)
        let update = try bridge.mediaPresentation.deliver(before: nil, in: bridge)
        let video = try #require(page.document.descendants.first { $0.tag == "video" })
        let image = try #require(bridge.mediaPresentation.image(for: video))
        #expect(update.didPresent)
        #expect(update.sizeChanged)
        #expect(image.bitmap.width == 2)
        #expect(image.bitmap.height == 1)
        let state = try bridge.context.evaluate(
            """
            (() => {
              const video = document.querySelector('video');
              return [video.videoWidth, video.videoHeight, video.readyState,
                      video.networkState, window.mediaEvents.join(',')].join('|');
            })()
            """
        )
        #expect(
            state.description
                == "2|1|4|1|play,waiting,loadedmetadata,loadeddata,canplay,canplaythrough,playing"
        )

        clock.withLock { $0 += .seconds(2) }
        let playingTime = try bridge.context.evaluate("document.querySelector('video').currentTime")
        #expect(try bridge.context.number(playingTime) == 2)
        _ = try bridge.context.evaluate("document.querySelector('video').pause()")
        let pausedTime = try bridge.context.evaluate(
            "[document.querySelector('video').paused, document.querySelector('video').currentTime].join('|')"
        )
        #expect(pausedTime.description == "true|2")
        clock.withLock { $0 += .seconds(2) }
        let heldTime = try bridge.context.evaluate("document.querySelector('video').currentTime")
        #expect(try bridge.context.number(heldTime) == 2)
        _ = try bridge.context.evaluate("document.querySelector('video').play()")
        let resumedTime = try bridge.context.evaluate(
            "[document.querySelector('video').paused, document.querySelector('video').currentTime].join('|')"
        )
        #expect(resumedTime.description == "false|2")

        _ = try bridge.context.evaluate("document.querySelector('video').srcObject = null")
        #expect(source.handlerCount == 0)
        #expect(bridge.mediaPresentation.image(for: video) == nil)
        let cleared = try bridge.context.evaluate(
            """
            (() => {
              const video = document.querySelector('video');
              return [video.videoWidth, video.videoHeight, video.readyState, video.networkState].join('|');
            })()
            """
        )
        #expect(cleared.description == "0|0|0|0")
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
