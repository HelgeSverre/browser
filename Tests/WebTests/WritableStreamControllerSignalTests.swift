import Foundation
import Networking
import Testing

@testable import Web

@Suite("WritableStreamDefaultController signal")
struct WritableStreamControllerSignalTests {
    @Test func abortSignalTracksAbortAndNotControllerError() async throws {
        let page = Page(
            html: """
                <script>
                  (async () => {
                    let errorController;
                    const errored = new WritableStream({
                      start(c) { errorController = c; }
                    });
                    const errorSignal = errorController.signal;
                    errorController.error("failed");

                    let controller, calls = [];
                    const stream = new WritableStream({
                      start(c) { controller = c; },
                      abort(reason) {
                        calls.push(controller.signal.aborted, controller.signal.reason === reason);
                      }
                    });
                    const customReason = {};
                    await stream.abort(customReason);

                    let defaultController, defaultName;
                    const defaultStream = new WritableStream({
                      start(c) { defaultController = c; },
                      abort() { defaultName = defaultController.signal.reason.name; }
                    });
                    await defaultStream.abort();

                    const getter = Object.getOwnPropertyDescriptor(
                      WritableStreamDefaultController.prototype, "signal"
                    ).get;
                    let brand = false;
                    try { getter.call({}); } catch (error) { brand = error instanceof TypeError; }

                    document.title = [
                      errorSignal instanceof AbortSignal,
                      !errorSignal.aborted,
                      calls.join(",") === "true,true",
                      defaultName === "AbortError",
                      brand
                    ].join("|");
                  })();
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|true|true|true|true")
    }

    @Test func signalsAbortAfterStartAndWriteAndDuringPipeTo() async throws {
        let page = Page(
            html: """
                <script>
                  (async () => {
                    let releaseStart, startController, startSeen = false;
                    const delayed = new WritableStream({
                      start(c) {
                        startController = c;
                        return new Promise(resolve => releaseStart = resolve);
                      },
                      abort() { startSeen = startController.signal.aborted; }
                    });
                    const delayedAbort = delayed.abort("start");
                    const duringStart = startController.signal.aborted;
                    releaseStart();
                    await delayedAbort;

                    let releaseWrite, writeController, writeSeen = false;
                    const writing = new WritableStream({
                      start(c) { writeController = c; },
                      write() { return new Promise(resolve => releaseWrite = resolve); },
                      abort() { writeSeen = writeController.signal.aborted; }
                    });
                    const writer = writing.getWriter();
                    await Promise.resolve();
                    const write = writer.write(1);
                    const writeAbort = writer.abort("write");
                    const duringWrite = writeController.signal.aborted;
                    releaseWrite();
                    await write.catch(() => {});
                    await writeAbort;

                    let reentrantController, nestedAbort;
                    const reentrant = new WritableStream({
                      start(c) {
                        reentrantController = c;
                        c.signal.addEventListener("abort", () => {
                          nestedAbort = reentrant.abort("nested");
                        });
                      },
                      abort() {}
                    });
                    const outerAbort = reentrant.abort("outer");
                    await outerAbort;

                    let pipeController, pipeSeen = false;
                    const source = new ReadableStream({ start(c) { c.enqueue(1); } });
                    const target = new WritableStream({
                      start(c) { pipeController = c; },
                      abort() { pipeSeen = pipeController.signal.aborted; }
                    });
                    const aborter = new AbortController();
                    const pipe = source.pipeTo(target, { signal: aborter.signal });
                    aborter.abort("pipe");
                    await pipe.catch(() => {});

                    document.title = [
                      duringStart, startSeen, duringWrite, writeSeen, pipeSeen,
                      reentrantController.signal.reason === "outer", nestedAbort === outerAbort
                    ].every(Boolean) ? "passed" : "failed";
                  })();
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "passed")
    }
}
