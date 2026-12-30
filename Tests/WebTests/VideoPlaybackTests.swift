import CoreGraphics
import DOM
import Foundation
import Networking
import Synchronization
import Testing

@testable import Web

@Suite struct VideoPlaybackTests {
    @Test func videoOutputRouteCarriesIntoNewPlaybackAndResetsToDefault() async throws {
        let page = Page(
            html: "<video src='clip.mp4'></video>",
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let bridge = try #require(page.scripts)
        let output = RecordingVideo()
        bridge.video.makeOutput = { _, _, _, callback in
            output.notify = callback
            return output
        }
        let node = try #require(page.document.descendants.first { $0.tag == "video" })
        let element = bridge.video.element(for: node)
        try bridge.video.setOutputRoutingID("output-route", for: element)
        try bridge.video.load(element, in: bridge)
        try await drain(page, session)
        #expect(output.outputDeviceID == "output-route")

        try bridge.video.setOutputRoutingID(nil, for: element)
        #expect(output.outputDeviceID == nil)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func playbackWaitsForOutputAndKeepsElementAndTabMuteSeparate() async throws {
        let page = Page(
            html: """
                <video preload="none" src="a.mp4"></video>
                <script>
                const v = document.querySelector("video");
                v.play().catch(e => document.title = e.name + "/");
                v.addEventListener("playing", () => document.title += "playing/");
                v.onseeked = () => document.title += v.currentTime + "/";
                v.onended = () => document.title += v.ended;
                document.onkeydown = () => {
                  if (v.paused) Promise.all([v.play(), v.play()]).then(() => document.title += "ready/");
                  else v.currentTime = 2;
                };
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        let bridge = try #require(page.scripts)
        let output = RecordingVideo()
        bridge.video.makeOutput = { url, _, _, callback in
            #expect(url.lastPathComponent == "a.mp4")
            output.notify = callback
            return output
        }
        #expect(page.title == "NotAllowedError/")
        try await activate(page, session)
        try await drain(page, session)
        #expect(page.title == "NotAllowedError/" && !page.isPlayingAudio)
        output.notify?(.ready(duration: 4, naturalSize: CGSize(width: 32, height: 24), hasAudio: true))
        output.notify?(.playing)
        try await drain(page, session)
        #expect(page.title == "NotAllowedError/playing/ready/")
        #expect(page.isAudible && !output.muted)
        page.toggleAudioMute()
        #expect(!page.isAudible && output.muted && page.isPlayingAudio)
        try await activate(page, session)
        try await drain(page, session)
        #expect(page.title.hasSuffix("2/"))
        output.notify?(.ended)
        try await drain(page, session)
        #expect(page.title.hasSuffix("2/true") && !page.isPlayingAudio)
        page.close()
        #expect(output.stopped)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func mutedAutoplayDiscardsAnOldCompletionAfterSourceReplacement() async throws {
        let page = Page(
            html: """
                <video autoplay muted src="first.mp4"></video>
                <script>
                const v = document.querySelector("video");
                v.onplaying = () => document.title += "started/";
                v.onerror = () => document.title += "failed/";
                document.onkeydown = () => { v.src = "second.mp4"; };
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let bridge = try #require(page.scripts)
        var outputs: [RecordingVideo] = []
        bridge.video.makeOutput = { _, _, _, callback in
            let output = RecordingVideo()
            output.notify = callback
            outputs.append(output)
            return output
        }
        try await drain(page, session)
        let first = try #require(outputs.first)
        #expect(first.muted && !first.playing)
        try await activate(page, session)
        try await drain(page, session)
        let second = try #require(outputs.last)
        #expect(first.stopped && second !== first && !second.playing)
        first.notify?(.failed)
        second.notify?(.ready(duration: 2, naturalSize: CGSize(width: 40, height: 20), hasAudio: true))
        second.notify?(.playing)
        try await drain(page, session)
        #expect(page.title == "started/" && !page.isAudible)
        #expect(page.diagnostics.isEmpty)
    }

    /// A frame's scripts run before its page joins the tab's audio.
    @Test(arguments: [true, false])
    func videoInALoadingFrameStaysSilentUntilTheTabControlsIt(isTabMuted: Bool) async throws {
        let url = URL(string: "https://example.test/")!
        let page = Page(html: "", url: url)
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        if isTabMuted { page.toggleAudioMute() }
        try await activate(page, session)

        var context = page.inlineFrameContext.descendant(
            embeddedBy: url,
            sandboxedOrigin: false,
            allowsForms: true,
            allowedNavigation: .unrestricted,
            sessionStorage: page.sessionStorage
        )
        context.window = WindowIdentity(embedder: page.windowDocument)
        let child = Page(
            html: "<video preload=none src=clip.mp4></video>",
            url: url,
            scripting: true,
            navigationContext: .sameSite,
            inlineFrameContext: context
        )
        defer { child.close() }
        let hints = try #require(page.framePolicy?.network?.clientHints)
        try await child.prepare(
            response: Response(data: Data(), url: url, status: 200, mimeType: "text/html"),
            hintContainer: hints.policy?.container(allow: "autoplay", src: url, sandboxed: false),
            session: session,
            viewport: nil,
            screen: nil,
            network: DocumentNetwork(navigation: nil, hints: hints),
            timeOrigin: .now
        )
        let bridge = try #require(child.scripts)
        let output = RecordingVideo()
        bridge.video.makeOutput = { _, _, _, callback in
            output.notify = callback
            return output
        }
        _ = try bridge.context.evaluate("document.querySelector('video').play()")
        try await drain(child, session)
        output.notify?(.ready(duration: 4, naturalSize: CGSize(width: 32, height: 24), hasAudio: true))
        output.notify?(.playing)
        try await drain(child, session)
        #expect(output.playing && output.muted)
        #expect(!page.isPlayingAudio)

        page.audio.attachDescendant(child.audio)
        #expect(output.playing && output.muted == isTabMuted)
        #expect(page.isPlayingAudio && page.isAudible == !isTabMuted)
        page.toggleAudioMute()
        #expect(output.muted == !isTabMuted)
    }

    @Test func activationInsideAFrameAllowsASilentStreamWithoutDelegation() async throws {
        let page = Page(
            html: """
                <iframe allow="autoplay 'none'" srcdoc="<video></video><script>
                const video = document.querySelector('video');
                video.srcObject = new MediaStream();
                const play = () => {
                  video.play().catch(error => { document.title += error.name + '/'; });
                  document.title += video.paused + '/';
                };
                play();
                document.onkeydown = () => setTimeout(play);
                </script>"></iframe>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let deadline = ContinuousClock.now + .seconds(10)
        while page.inlineFrames.values.first?.page.title.contains("Error") != true, .now < deadline {
            if try await page.runDueTask(session: session) == nil {
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        let frame = try #require(page.inlineFrames.values.first).page
        #expect(frame.title == "true/NotAllowedError/")
        try await activate(page, session, in: frame)
        while frame.title == "true/NotAllowedError/", .now < deadline {
            if try await page.runDueTask(session: session) == nil {
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        try await drain(page, session)
        #expect(frame.title == "true/NotAllowedError/false/")
    }

    @Test(arguments: ["innerHTML", "insertAdjacentHTML"])
    func insertedVideoSelectsItsSourceWithoutAScriptReference(method: String) async throws {
        let page = Page(
            html: """
                <main></main><script>
                document.onkeydown = () => {
                  const box = document.querySelector("main");
                  const movie = '<video src="clip.mp4" muted autoplay></video>';
                  if ("\(method)" === "innerHTML") box.innerHTML = movie;
                  else box.insertAdjacentHTML("beforeend", movie);
                };
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let output = RecordingVideo()
        let bridge = try #require(page.scripts)
        bridge.video.makeOutput = { _, _, _, callback in
            output.notify = callback
            return output
        }
        try await activate(page, session)
        try await drain(page, session)
        output.notify?(.ready(duration: 3, naturalSize: CGSize(width: 32, height: 24), hasAudio: false))
        try await drain(page, session)
        #expect(output.muted && output.playing)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func nativePlaybackArmsTheRetainedVideoBeforeItsPlayingEventRuns() async throws {
        let page = Page(
            html: """
                <video muted autoplay src="clip.mp4" style="width: 32px"></video>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let output = RecordingVideo()
        let bridge = try #require(page.scripts)
        bridge.video.makeOutput = { _, _, _, callback in
            output.notify = callback
            return output
        }

        try await drain(page, session)
        output.notify?(.ready(duration: 3, naturalSize: CGSize(width: 32, height: 16), hasAudio: false))

        while !output.playing {
            _ = try #require(try await page.runDueTask(session: session))
        }

        let sample = page.layout(viewport: CGSize(width: 80, height: 60)).displayList.sampled(at: .now)
        #expect(sample.needsFrame)
        #expect(sample.videoFrames.contains { $0 === Self.frame })
        #expect(page.diagnostics.isEmpty)
    }

    @Test(arguments: [UInt64(0), 3])
    func aNativeFrameDrivesQualityAndVideoFrameCallbacksWithoutAPaint(coalesced: UInt64) async throws {
        let page = Page(
            html: """
                <video muted autoplay src="clip.mp4" style="width: 32px"></video>
                <script>
                const video = document.querySelector('video');
                video.requestVideoFrameCallback((_, metadata) => {
                  const quality = video.getVideoPlaybackQuality();
                  document.title = `${metadata.mediaTime}/${metadata.presentedFrames}/${quality.totalVideoFrames}/${quality.droppedVideoFrames}`;
                });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let output = RecordingVideo()
        let bridge = try #require(page.scripts)
        bridge.video.makeOutput = { _, _, _, callback in
            output.notify = callback
            return output
        }

        try await drain(page, session)
        output.counts = VideoFrameCounts(dropped: 2, coalesced: coalesced)
        output.notify?(.ready(duration: 3, naturalSize: CGSize(width: 32, height: 16), hasAudio: false))
        while !output.playing { _ = try #require(try await page.runDueTask(session: session)) }
        output.notify?(.playing)
        try await drain(page, session)

        #expect(page.title == "0/1/\(3 + coalesced)/2")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func pausedVideoKeepsTheFallbackInsteadOfShowingNativePreroll() async throws {
        let page = Page(
            html: "<video src=\"clip.mp4\" style=\"width: 32px\"></video>",
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let output = RecordingVideo()
        let bridge = try #require(page.scripts)
        bridge.video.makeOutput = { _, _, _, callback in
            output.notify = callback
            return output
        }

        try await drain(page, session)
        output.notify?(.ready(duration: 3, naturalSize: CGSize(width: 32, height: 16), hasAudio: false))
        _ = try #require(try await page.runDueTask(session: session))

        let video = try #require(page.document.descendants.first { $0.tag == "video" })
        let layout = page.layout(viewport: CGSize(width: 80, height: 60))
        #expect(layout.frames[ObjectIdentifier(video)]?.height == 16)
        let sample = layout.displayList.sampled(at: .now)
        #expect(!sample.videoFrames.isEmpty)
        #expect(!output.playing)
        #expect(!sample.needsFrame)
        #expect(!sample.videoFrames.contains { $0 === Self.frame })
        #expect(page.diagnostics.isEmpty)
    }

    @Test func pausedSeekCanReplaceTheInitialFallbackFrame() async throws {
        let page = Page(
            html: """
                <video src="clip.mp4" style="width: 32px"></video>
                <script>
                const video = document.querySelector("video");
                document.onkeydown = () => { video.currentTime = 1; };
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let output = RecordingVideo()
        let bridge = try #require(page.scripts)
        bridge.video.makeOutput = { _, _, _, callback in
            output.notify = callback
            return output
        }

        try await drain(page, session)
        output.notify?(.ready(duration: 3, naturalSize: CGSize(width: 32, height: 16), hasAudio: false))
        _ = try #require(try await page.runDueTask(session: session))
        try await activate(page, session)

        let sample = page.layout(viewport: CGSize(width: 80, height: 60)).displayList.sampled(at: .now)
        #expect(!output.playing)
        #expect(!sample.needsFrame)
        #expect(sample.videoFrames.contains { $0 === Self.frame })
        #expect(page.diagnostics.isEmpty)
    }

    private func activate(_ page: Page, _ session: BrowserSession, in target: Page? = nil) async throws {
        let input = DocumentInput(
            documentID: ObjectIdentifier((target ?? page).document),
            action: .key(KeyboardEventDetails(key: "Enter", code: "Enter"), down: true)
        )
        _ = try await page.runDueTask(session: session, input: input)
    }

    private func drain(_ page: Page, _ session: BrowserSession) async throws {
        while let deadline = page.nextTaskDeadline, deadline <= .now {
            _ = try #require(try await page.runDueTask(session: session))
        }
    }

    fileprivate static let frame: CGImage = {
        let context = CGContext(
            data: nil,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        return context.makeImage()!
    }()
}

private final class RecordingVideo: VideoPlayback {
    private final class Flag: Sendable {
        let value = Mutex(false)
    }

    var notify: (@Sendable (VideoOutputEvent) -> Void)?
    private final class FrameState: Sendable {
        let clock = Mutex(0.0)
        let lastFrameTime = Mutex<Double?>(nil)
        let counts = Mutex<VideoFrameCounts?>(nil)
    }
    private let frames = FrameState()
    var currentTime: Double {
        get { frames.clock.withLock { $0 } }
        set { frames.clock.withLock { $0 = newValue } }
    }
    var duration: Double? = 4
    var muted = false
    var volume = 1.0
    var playbackRate = 1.0
    var outputDeviceID: String?
    var buffered: [ClosedRange<Double>] = []
    private let nativePlaying = Flag()
    var playing: Bool { nativePlaying.value.withLock { $0 } }
    var stopped = false
    var counts: VideoFrameCounts? {
        get { frames.counts.withLock { $0 } }
        set { frames.counts.withLock { $0 = newValue } }
    }
    var playbackStateSource: @Sendable () -> Bool {
        let flag = nativePlaying
        return { flag.value.withLock { $0 } }
    }
    var frameSource: @Sendable () -> VideoPlaybackFrame? {
        let frames = frames
        return {
            let time = frames.clock.withLock { $0 }
            return frames.lastFrameTime.withLock { previous in
                guard previous != time else { return nil }
                previous = time
                return VideoPlaybackFrame(image: VideoPlaybackTests.frame, presentationTime: time)
            }
        }
    }
    var frameCountsSource: @Sendable () -> VideoFrameCounts? {
        let frames = frames
        return { frames.counts.withLock { $0 } }
    }
    func copyFrame() -> VideoPlaybackFrame? { frameSource() }
    func setOutputDevice(_ routingID: String?) throws { outputDeviceID = routingID }

    func play() -> Bool {
        nativePlaying.value.withLock { $0 = true }
        return true
    }

    func pause() { nativePlaying.value.withLock { $0 = false } }

    func seek(to seconds: Double) {
        currentTime = seconds
        notify?(.seeked)
    }

    func stop() {
        nativePlaying.value.withLock { $0 = false }
        stopped = true
    }
}
