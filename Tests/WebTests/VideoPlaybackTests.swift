import CoreGraphics
import DOM
import Foundation
import Networking
import Testing

@testable import Web

@Suite struct VideoPlaybackTests {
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

    private func activate(_ page: Page, _ session: BrowserSession) async throws {
        let input = DocumentInput(
            documentID: ObjectIdentifier(page.document),
            action: .key(KeyboardEventDetails(key: "Enter", code: "Enter"), down: true)
        )
        _ = try await page.runDueTask(session: session, input: input)
    }

    private func drain(_ page: Page, _ session: BrowserSession) async throws {
        while let deadline = page.nextTaskDeadline, deadline <= .now {
            _ = try #require(try await page.runDueTask(session: session))
        }
    }
}

private final class RecordingVideo: VideoPlayback {
    var notify: (@Sendable (VideoOutputEvent) -> Void)?
    var currentTime = 0.0
    var duration: Double? = 4
    var muted = false
    var volume = 1.0
    var playbackRate = 1.0
    var buffered: [ClosedRange<Double>] = []
    var playing = false
    var stopped = false
    var frameSource: @Sendable () -> CGImage? { { nil } }
    func copyFrame() -> CGImage? { nil }

    func play() -> Bool {
        playing = true
        return true
    }

    func pause() { playing = false }

    func seek(to seconds: Double) {
        currentTime = seconds
        notify?(.seeked)
    }

    func stop() {
        playing = false
        stopped = true
    }
}
