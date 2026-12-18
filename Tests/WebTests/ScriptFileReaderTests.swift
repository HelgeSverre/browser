import Foundation
import Networking
import Testing

@testable import Web

@Suite("FileReader")
struct ScriptFileReaderTests {
    @Test func progressAndCompletionRespectTheReadingState() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  const reader = new FileReader();
                  const log = [typeof FileReaderSync, reader instanceof EventTarget, reader.readyState];
                  for (const type of ["loadstart", "progress", "load", "loadend"]) {
                    reader.addEventListener(type, e => {
                      if (e.target !== reader || !(e instanceof ProgressEvent) || e.bubbles || e.cancelable) return;
                      log.push(e.type, reader.readyState, e.loaded, e.total, reader.result);
                      if (type === "loadend") document.title = log.join("|");
                    });
                  }
                  const blob = new Blob([new Uint8Array([128])], {type: "text/plain;charset=windows-1252"});
                  reader.readAsText(blob, "unknown");
                  try { reader.readAsText(blob); } catch (error) { log.push(error.name); }
                  queueMicrotask(() => log.push(reader.readyState));
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "undefined|true|0|InvalidStateError|1|loadstart|1|0|1||progress|1|1|1||load|2|1|1|€|loadend|2|1|1|€"
        )
    }

    @Test func abortAndReadChainingDiscardStaleNotifications() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  const reader = new FileReader(), log = [];
                  reader.onabort = () => {
                    log.push(reader.readyState, reader.result, reader.error.name);
                    reader.readAsText(new Blob(["next"]));
                  };
                  reader.onloadstart = () => log.push("start");
                  reader.onload = () => {
                    log.push(reader.result);
                    if (reader.result === "next") reader.readAsDataURL(new Blob([]));
                  };
                  reader.onloadend = () => { log.push("end"); document.title = log.join("|"); };
                  reader.readAsText(new Blob(["old"]));
                  reader.abort();
                  log.push(reader.readyState, reader.error);
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "2||AbortError|1||start|next|start|data:application/octet-stream;base64,|end")
    }

    @Test func workerSyncReadsUseTheSameBytesAndTextDecoding() async {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let result = await worker.run(
            """
            const reader = new FileReaderSync();
            const file = new File([new Uint8Array([255, 254, 90, 0])], "a", {type: "A/B"});
            const bytes = new Uint8Array(reader.readAsArrayBuffer(file));
            bytes[2] = 0;
            [reader.readAsText(file, "utf-8"), reader.readAsBinaryString(file).charCodeAt(0),
             reader.readAsDataURL(file), new Uint8Array(reader.readAsArrayBuffer(file))[2]].join("|")
            """
        )
        #expect(result == .value("Z|255|data:a/b;base64,//5aAA==|90"))
    }
}
