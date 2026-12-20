import Foundation
import Networking
import Testing

@testable import Web

@Suite struct MediaSourceTests {
    @Test func opensAnAssignedSourceAndDeliversOrderedSourceBufferEvents() async throws {
        let page = Page(
            html: """
                <video></video>
                <script>
                const media = new MediaSource(), video = document.querySelector("video");
                const events = [];
                const supported = MediaSource.isTypeSupported('video/mp4; codecs="avc1.4d401f"');
                media.addEventListener("sourceopen", () => {
                  events.push("open");
                  const buffer = media.addSourceBuffer('video/mp4; codecs="avc1.4d401f"');
                  for (const type of ["updatestart", "update", "updateend"])
                    buffer.addEventListener(type, () => events.push(type + ":" + buffer.updating));
                  buffer.addEventListener("updateend", () => media.endOfStream());
                  buffer.appendBuffer(new Uint8Array([0, 0, 0, 8, 102, 114, 101, 101]));
                });
                media.addEventListener("sourceended", () => document.title = [supported, events.join(",")].join("/"));
                video.src = URL.createObjectURL(media);
                </script>
                """,
            url: try #require(URL(string: "https://example.test/"))
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        while page.title.isEmpty, let deadline = page.nextTaskDeadline, deadline <= .now {
            _ = try await page.runDueTask(session: session)
        }
        #expect(page.title == "true/open,updatestart:true,update:false,updateend:false")
        #expect(page.diagnostics.isEmpty)
    }
}
