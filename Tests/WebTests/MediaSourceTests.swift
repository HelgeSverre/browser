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
        defer { page.close() }
        try await page.prepare(session: session)
        while let deadline = page.nextTaskDeadline, deadline <= .now {
            _ = try await page.runDueTask(session: session)
        }
        #expect(page.title == "true/open,updatestart:true,update:false,updateend:false")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func revocationKeepsOnlySelectedAttachmentsAndRemovalInvalidatesBuffers() async throws {
        let page = Page(
            html: """
                <video></video>
                <script>
                const v = document.querySelector("video"), m = new MediaSource();
                const url = URL.createObjectURL(m), another = URL.createObjectURL(m), marks = [];
                marks.push(url !== another, !MediaSource.isTypeSupported('video/mp4; codecs="vp09.00.10.08"'));
                m.onsourceopen = () => {
                  const list = m.sourceBuffers;
                  const a = m.addSourceBuffer('audio/mp4; codecs="mp4a.40.2"');
                  const b = m.addSourceBuffer("video/mp4");
                  marks.push(list.length, list[0] === a);
                  m.removeSourceBuffer(a);
                  marks.push(list.length, list[0] === b, list[1] === undefined);
                  try { a.appendBuffer(new Uint8Array()); } catch (e) { marks.push(e.name); }
                  b.onupdate = () => marks.push("unexpected");
                  b.onabort = () => marks.push("abort");
                  b.onupdateend = () => { v.removeAttribute("src"); v.load(); };
                  b.appendBuffer(new Uint8Array()); b.abort();
                };
                m.onsourceclose = () => document.title = marks.concat(m.readyState, m.sourceBuffers.length).join("/");
                v.src = url;
                URL.revokeObjectURL(url);
                URL.revokeObjectURL(another);
                </script>
                """,
            url: try #require(URL(string: "https://example.test/"))
        )
        let session = BrowserSession()
        defer { page.close() }
        try await page.prepare(session: session)
        while let deadline = page.nextTaskDeadline, deadline <= .now {
            _ = try await page.runDueTask(session: session)
        }
        #expect(page.title == "true/true/2/true/1/true/true/InvalidStateError/abort/closed/0")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func deliversEveryTerminalEventForSuccessiveSourceBufferAppends() async throws {
        let page = Page(
            html: """
                <video></video>
                <script>
                const media = new MediaSource(), video = document.querySelector("video"), events = [];
                let buffer, appended = 0, messages = 0;
                addEventListener("message", () => {
                  if (++messages < 40) postMessage(null, "*");
                });
                media.onsourceopen = () => {
                  buffer = media.addSourceBuffer('video/mp4; codecs="avc1.4d401f"');
                  buffer.onupdatestart = () => events.push("start:" + buffer.updating);
                  buffer.onupdate = () => events.push("update:" + buffer.updating);
                  buffer.onupdateend = () => {
                    events.push("end:" + buffer.updating);
                    if (appended === 0 && messages > 0 && messages < 40) events.push("interleaved");
                    if (++appended < 3) buffer.appendBuffer(new Uint8Array([0, 0, 0, 8, 102, 114, 101, 101]));
                    else media.endOfStream();
                  };
                  postMessage(null, "*");
                  buffer.appendBuffer(new Uint8Array([0, 0, 0, 8, 102, 114, 101, 101]));
                };
                media.onsourceended = () => document.title = events.join(",");
                video.src = URL.createObjectURL(media);
                </script>
                """,
            url: try #require(URL(string: "https://example.test/"))
        )
        let session = BrowserSession()
        defer { page.close() }
        try await page.prepare(session: session)
        while let deadline = page.nextTaskDeadline, deadline <= .now {
            _ = try await page.runDueTask(session: session)
        }
        #expect(
            page.title
                == "start:true,update:false,end:false,interleaved,start:true,update:false,end:false,start:true,update:false,end:false"
        )
        #expect(page.diagnostics.isEmpty)
    }
}
