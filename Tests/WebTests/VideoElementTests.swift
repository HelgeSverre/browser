import Foundation
import HTML
import Networking
import Testing

@testable import Web

@Suite struct VideoElementTests {
    @Test func sourceSelectionKeepsAnExplicitEmptySourceAndSkipsUnsupportedCandidates() throws {
        let document = HTMLParser.parse(
            """
            <video src=""><source src="usable.mp4" type="video/mp4">
            <source src="skip.bin" type="application/octet-stream"><source src="playlist.m3u8"></video>
            """
        )
        let node = try #require(document.descendants.first { $0.tag == "video" })
        let element = VideoElement(node)
        let base = URL(string: "https://example.test/path/")!

        #expect(element.sources(relativeTo: base).isEmpty)
        let firstKey = element.sourceKey
        node.removeAttribute("src")
        #expect(
            element.sources(relativeTo: base).map(\.absoluteString) == [
                "https://example.test/path/usable.mp4"
            ]
        )
        #expect(element.sourceKey != firstKey)
    }

    @Test func nativeMediaSupportRejectsManifestAndUnknownTypes() {
        #expect(VideoElement.canPlayType("application/vnd.apple.mpegurl") == "")
        #expect(VideoElement.canPlayType("application/octet-stream") == "")
        #expect(["maybe", "probably"].contains(VideoElement.canPlayType("video/mp4")))
    }

    @Test func videoInheritsMediaMembersAndReflectsVideoAttributes() async throws {
        let page = Page(
            html: """
                <video></video>
                <script>
                const video = document.querySelector("video");
                const inherited = video instanceof HTMLVideoElement &&
                  video instanceof HTMLMediaElement &&
                  typeof HTMLMediaElement.prototype.play === "function" &&
                  typeof HTMLMediaElement.prototype.pause === "function" &&
                  typeof HTMLMediaElement.prototype.canPlayType === "function" &&
                  video.NETWORK_EMPTY === 0 && video.HAVE_ENOUGH_DATA === 4;
                video.width = 640; video.height = 360;
                video.playsInline = true; video.muted = true; video.volume = 0.25;
                const playable = ["maybe", "probably"].includes(video.canPlayType("video/mp4"));
                const audioType = HTMLMediaElement.prototype.canPlayType.call(
                  document.createElement("audio"), "audio/mp4");
                const audio = document.createElement("audio");
                let audioMediaMembers = true;
                try {
                  void audio.readyState; void audio.networkState; void audio.seeking;
                  void audio.duration; void audio.buffered.length; void audio.currentSrc;
                  audio.preload = "metadata"; audio.controls = true; audio.autoplay = true;
                  audio.defaultMuted = true; audio.volume = 0.5; audio.playbackRate = 0;
                  audio.currentTime = 0; HTMLMediaElement.prototype.load.call(audio);
                  HTMLMediaElement.prototype.pause.call(audio);
                } catch (error) { audioMediaMembers = false; }
                video.poster = "data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==";
                let handlerRan = false;
                video.onplay = () => handlerRan = true;
                video.dispatchEvent(new Event("play"));
                let rejected = false;
                let unsupportedRate = false, invalidTime = false;
                try { video.volume = 2; } catch (error) { rejected = error.name === "IndexSizeError"; }
                try { video.playbackRate = -1; } catch (error) { unsupportedRate = error.name === "NotSupportedError"; }
                try { video.currentTime = NaN; } catch (error) { invalidTime = error.name === "TypeError"; }
                video.playbackRate = 0;
                if (inherited && playable && video.error === null &&
                    video.width === 640 && video.height === 360 &&
                    video.videoWidth === 0 && video.videoHeight === 0 &&
                    video.poster.startsWith("data:image/gif") && typeof audioType === "string" &&
                    video.playsInline && video.muted && video.volume === 0.25 && video.playbackRate === 0 &&
                    handlerRan && rejected && unsupportedRate && invalidTime && audioMediaMembers)
                  document.title = "media-video";
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "media-video")
    }
}
