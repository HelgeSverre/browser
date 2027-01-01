import Foundation
import JavaScript
import Networking
import Synchronization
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

    @Test(arguments: [false, true])
    func abortAndReadChainingDiscardStaleNotifications(overrun: Bool) async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  const reader = new FileReader(), log = [];
                  reader.onabort = () => {
                    log.push(reader.readyState, reader.result, reader.error.name);
                    reader.readAsText(new Blob(["next"]));
                  };
                  reader.onloadstart = () => queueMicrotask(() => log.push("start"));
                  reader.onload = () => {
                    log.push(reader.result);
                    if (reader.result === "next") {
                      document.title = reader.result;
                      work();
                      reader.readAsDataURL(new Blob([]));
                    }
                  };
                  reader.onloadend = () => { log.push("end"); document.title = log.join("|"); };
                  reader.readAsText(new Blob(["old"]));
                  reader.abort();
                  log.push(reader.readyState, reader.error);
                  setTimeout(() => { document.title += "|timer"; }, 0);
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        // Ready reads can share a frame. If a handler consumes it, an
        // older timer gets a turn before the next read.
        let clock = Mutex(ContinuousClock.now)
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        let context = try #require(page.scripts?.context)
        context.setHostFunction("work") { _ in
            if overrun { clock.withLock { $0 += .milliseconds(30) } }
            return .undefined
        }
        let completed = "2||AbortError|1||start|next|start|data:application/octet-stream;base64,|end"
        _ = try await page.runDueTask(session: session)
        let first = overrun ? "next" : completed
        #expect(page.title == first)
        _ = try await page.runDueTask(session: session)
        #expect(page.title == first + "|timer")
        if overrun {
            _ = try await page.runDueTask(session: session)
            #expect(page.title == completed)
        }
        #expect(page.diagnostics.isEmpty)
    }

    @Test func aQueuedReadKeepsTheReaderAliveUntilItsEventsFinish() throws {
        let context = JSContext()
        let events = EventInterfaces(context: context)
        let timers = ScriptTimers(now: { .now })
        defer { withExtendedLifetime(events) { context.invalidate() } }
        let streams = ScriptStreams.install(in: context)
        _ = ScriptBlob.install(in: context, streams: streams)
        ScriptFileReader.install(in: context, events: events, timers: timers, isWindow: true)
        weak var reader: JSObject?
        context.setHostFunction("track") { args in
            if case .object(let object) = args.first { reader = object }
            return .undefined
        }
        try autoreleasepool {
            try context.evaluate(
                """
                let complete = false;
                (() => {
                  const reader = new FileReader();
                  track(reader);
                  reader.onload = () => complete = reader.result === "ok";
                  reader.addEventListener("loadend", () => reader.result);
                  reader.readAsText(new Blob(["ok"]));
                })()
                """
            )
            context.collectCycles()
            #expect(reader != nil)
            while timers.isDue { try timers.runNext(in: context) }
            #expect(try context.evaluate("complete").description == "true")
        }
        context.collectCycles()
        #expect(reader == nil)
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
