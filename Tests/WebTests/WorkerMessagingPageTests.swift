import Foundation
import Networking
import Testing

@testable import Web

@Suite("Worker owner tasks")
struct WorkerMessagingPageTests {
    @Test(arguments: ["frames.js", "relay.js"])
    func workerAnimationCallbacksShareOneTimestampAndDrainJobsBetweenCalls(_ entry: String) async throws {
        let page = Page(
            html: """
                <script>
                  const worker = new Worker('\(entry)');
                  worker.onmessage = event => document.title = event.data;
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        page.workerScriptLoader = { url in
            if url.path == "/relay.js" {
                return "new Worker('frames.js', { type: 'module' }).onmessage = e => postMessage(e.data)"
            }
            return """
                const order = [], before = performance.now();
                const marker = new Error('expected');
                self.onerror = (message, file, line, column, error) => {
                  if (error === marker) order.push('caught');
                  return true;
                };
                let first;
                setTimeout(() => order.push('timer'), 0);
                requestAnimationFrame(function(time) {
                  'use strict';
                  if (this === undefined && time >= before && time <= performance.now()) first = time;
                  queueMicrotask(() => { cancelAnimationFrame(String(later)); order.push('job'); });
                  requestAnimationFrame(next => {
                    if (next > first) order.push('next');
                    close();
                    postMessage(order.join());
                  });
                  requestAnimationFrame(() => console.error('after close'));
                  throw marker;
                });
                const later = requestAnimationFrame(() => order.push('canceled'));
                requestAnimationFrame(time => { if (time === first) order.push('same'); });
                """
        }
        try await run(page, until: "timer,caught,job,same,next")
        #expect(page.console.snapshot.isEmpty)
    }

    @Test func terminatingAWorkerStopsFramesInItsChildren() async throws {
        let page = Page(
            html: """
                <script>
                  const parentWorker = new Worker('parent.js');
                  const channel = new BroadcastChannel('signal');
                  channel.onmessage = () => {
                    parentWorker.terminate();
                    channel.postMessage('stop');
                    requestAnimationFrame(() => requestAnimationFrame(() => document.title = 'done'));
                  };
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        page.workerScriptLoader = { url in
            if url.path == "/parent.js" { return "new Worker('child.js')" }
            // The broadcast and the console both bypass the terminated owner's mailbox.
            return """
                const channel = new BroadcastChannel('signal');
                let stopped = false;
                channel.onmessage = () => stopped = true;
                function tick() {
                  if (stopped) console.error('late');
                  else requestAnimationFrame(tick);
                }
                requestAnimationFrame(() => {
                  channel.postMessage('ready');
                  requestAnimationFrame(tick);
                });
                """
        }
        try await run(page, until: "done")
        #expect(page.console.snapshot.isEmpty)
    }

    @Test(arguments: ["classic", "module"])
    func workerChildrenOwnTheirGlobalsAndReceiveTransferredPorts(_ type: String) async throws {
        let page = Page(
            html: """
                <script>
                  const worker = new Worker("jobs/relay.js");
                  worker.onmessage = e => document.title = e.data;
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        page.workerScriptLoader = { url in
            switch url.path {
            case "/jobs/relay.js":
                return """
                    self.marker = true;
                    const child = new Worker("echo.js", {name: "inner", type: "\(type)"});
                    const {port1, port2} = new MessageChannel();
                    port1.postMessage(9);
                    child.postMessage(port2, [port2]);
                    child.onmessage = e => {
                      close();
                      postMessage([e.isTrusted, e.data].join());
                    };
                    """
            case "/jobs/echo.js":
                return """
                    onmessage = e => {
                      e.data.onmessage = message => {
                        close();
                        postMessage([name, typeof marker, message.data].join());
                      };
                    };
                    """
            default: throw URLError(.badURL)
            }
        }
        try await run(page, until: "true,inner,undefined,9")
    }

    @Test func broadcastsAreRestrictedToTheSameSessionAndPartition() async throws {
        let session = BrowserSession()
        let url = URL(string: "https://a.example.test/")!
        let other = URL(string: "https://b.example.test/")!
        for (owner, address, ancestors, sandboxed, expected) in [
            (session, url, [URL](), false, true),
            (BrowserSession(), url, [], false, false),
            (session, other, [], false, false),
            (session, url, [other], false, false),
            (session, url, [other, url], false, false),
            (session, url, [], true, false),
        ] {
            let receiver = Page(
                html: """
                    <title>waiting</title><script>
                      new BroadcastChannel('topic').onmessage = e => {
                        document.title = [e.origin, e.data, e.isTrusted].join();
                      };
                    </script>
                    """,
                url: address,
                scripting: true,
                navigationContext: .sameSite,
                inlineFrameContext: InlineFrameContext(ancestorURLs: ancestors, sandboxedOrigin: sandboxed)
            )
            defer { receiver.close() }
            try await receiver.prepare(session: owner)
            let sender = Page(
                html: "<script>new BroadcastChannel('topic').postMessage(7)</script>",
                url: url
            )
            try await sender.prepare(session: session)
            sender.close()
            #expect(receiver.title == "waiting")
            _ = try await receiver.runDueTask(session: owner)
            #expect(receiver.title == (expected ? "https://a.example.test,7,true" : "waiting"))
            #expect(receiver.diagnostics.isEmpty && sender.diagnostics.isEmpty)
        }
    }

    @Test func broadcastsCloneForEachListenerAndRespectWorkerShutdown() async throws {
        let page = Page(
            html: """
                <script>
                  const a = new BroadcastChannel('data'), b = new BroadcastChannel('data');
                  const output = [];
                  a.onmessage = e => {
                    if (e.data === 'ready') {
                      const value = {count: 4};
                      a.postMessage(value);
                      value.count++;
                    } else {
                      output.push(e.data.count);
                      e.data.count = 0;
                    }
                  };
                  b.addEventListener('message', e => {
                    if (e.data === 'ready') return;
                    if (e.data.count === 4) { b.close(); return; }
                    output.push(e.data.count);
                  });
                  new BroadcastChannel('data').onmessage = e => {
                    if (e.data !== 'ready' && e.data.count !== 4)
                      document.title = output.concat(e.data.count, e.origin, e.isTrusted).join();
                  };
                  new Worker('relay.js');
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        page.workerScriptLoader = { _ in
            """
            const channel = new BroadcastChannel('data');
            channel.onmessage = e => {
                channel.postMessage({count: e.data.count + 1});
                close();
                channel.postMessage({count: -1});
            };
            channel.postMessage('ready');
            """
        }
        try await run(page, until: "5,5,https://example.test,true")
    }

    @Test func imageDataUsesReceivingRealmAndSurvivesAWorkerRoundTrip() async throws {
        let page = Page(
            html: """
                <script>
                  const worker = new Worker("pixels.js");
                  const pixels = new ImageData(1, 2);
                  pixels.data[5] = 17;
                  worker.onmessage = e => {
                    const [result, view, error] = e.data;
                    document.title = [result instanceof ImageData, result.data === view,
                      result.width, result.height, view[5], pixels.data[5], error].join();
                  };
                  worker.postMessage(pixels);
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        page.workerScriptLoader = { _ in
            """
            onmessage = ({data}) => {
              if (!(data instanceof ImageData)) return;
              let error;
              try { new ImageData(0, 1); } catch (e) { error = e.name; }
              const view = data.data;
              view[5]++;
              const result = new ImageData(view, data.width);
              postMessage([result, view, error], [view.buffer]);
            };
            """
        }
        try await run(page, until: "true,true,1,2,18,17,IndexSizeError")
    }

    @Test func workerAndDocumentShareBlobURLsAndRevocations() async throws {
        let page = Page(
            html: """
                <script>
                  const worker = new Worker("worker.js");
                  const u = URL.createObjectURL(new Blob(["hello"]));
                  worker.onmessage = async e => {
                    try { await fetch(u); } catch (error) {
                      document.title = error.name + "/" + await (await fetch(e.data)).text();
                    }
                  };
                  worker.postMessage(u);
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        page.workerScriptLoader = { _ in
            """
            onmessage = async e => {
              const text = await (await fetch(e.data)).text();
              URL.revokeObjectURL(e.data);
              postMessage(URL.createObjectURL(new Blob([text, "!"])));
            };
            """
        }
        try await run(page, until: "TypeError/hello!")
    }

    @Test func workerFetchesDataURLs() async throws {
        let page = Page(
            html: """
                <script>
                  const worker = new Worker("worker.js");
                  worker.onmessage = event => document.title = event.data;
                  worker.postMessage("data:text/plain;base64,d29ya2Vy");
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        page.workerScriptLoader = { _ in
            """
            onmessage = async event => {
              const response = await fetch(event.data);
              postMessage([response.status, response.statusText, response.type,
                response.headers.get("content-type"), await response.text()].join("|"));
            };
            """
        }
        try await run(page, until: "200|OK|basic|text/plain|worker")
    }

    private func run(_ page: Page, until title: String) async throws {
        let session = BrowserSession()
        try await page.prepare(session: session)
        let end = ContinuousClock.now + .seconds(2)
        while page.title != title, ContinuousClock.now < end {
            if try await page.runDueTask(session: session) == nil {
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        #expect(page.title == title)
        #expect(page.diagnostics.isEmpty)
    }

    @Test(arguments: [
        ("https://example.test/", true), ("http://example.test/", false),
        ("http://127.9.8.7:8000/", true), ("http://[::1]/", true),
        ("http://127.0.0.1%00example.test/", false), ("http://127.0.0.1.example.test/", false),
        ("file:///tmp/page.html", true), ("file://%FF/page.html", false),
        ("file://remote.test/page.html", false),
    ])
    func cryptoExposesRandomUUIDOnlyInSecureContexts(address: String, secure: Bool) async throws {
        let page = Page(
            html: """
                <script>
                  const c = crypto;
                  window.crypto = null;
                  function rejects(action) {
                    try { action(); } catch (e) { return e instanceof TypeError; }
                    return false;
                  }
                  if (c === window.crypto && c instanceof Crypto && rejects(() => new Crypto()) &&
                      Object.prototype.toString.call(c) === "[object Crypto]" &&
                      c.getRandomValues(new Uint8Array(1)).length === 1 &&
                      rejects(() => c.getRandomValues.call({}, new Uint8Array(1))) &&
                      rejects(() => c.getRandomValues())) {
                    if (isSecureContext) {
                      const first = c.randomUUID();
                      if (/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(first)
                          && first !== c.randomUUID() && rejects(() => c.randomUUID.call({})))
                        document.title = "secure";
                    } else if (!("randomUUID" in c)) document.title = "insecure";
                  }
                </script>
                """,
            url: try #require(URL(string: address))
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == (secure ? "secure" : "insecure"))
    }

    @Test func randomValuesAcceptsOnlyIntegerViewsAndRespectsByteRanges() async {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let result = await worker.run(
            """
            const bytes = new Uint8Array(40).fill(0xaa);
            const view = new Uint16Array(bytes.buffer, 4, 16);
            function error(input) {
              try { crypto.getRandomValues(input); } catch (e) { return e.name; }
            }
            const valid = [Int8Array, Uint8Array, Uint8ClampedArray, Int16Array, Uint16Array,
              Int32Array, Uint32Array, BigInt64Array, BigUint64Array].every(kind => {
                const value = new kind(1);
                return crypto.getRandomValues(value) === value;
              });
            const invalid = [new DataView(bytes.buffer), new Float16Array(2),
              new Float32Array(2), new Float64Array(8193)];
            [valid, invalid.every(item => error(item) === "TypeMismatchError"),
              error(bytes.buffer), error(new Uint32Array(16385)),
              crypto.getRandomValues(new Uint8Array(65536)).length,
              crypto.getRandomValues(view) === view, Array.from(bytes).slice(0, 4).every(x => x === 0xaa),
              Array.from(bytes).slice(36).every(x => x === 0xaa), Array.from(view).some(x => x !== 0xaaaa)].join();
            """
        )
        #expect(result == .value("true,true,TypeError,QuotaExceededError,65536,true,true,true,true"))
    }

    @Test(arguments: ["http", "https"])
    func nestedDocumentsAndTheirWorkersRequireSecureAncestors(_ scheme: String) async throws {
        let parent = URL(string: "https://parent.test/")!
        let frame = InlineFrameContext(
            ancestorURLs: [parent, URL(string: "\(scheme)://outer.test/")!],
            sandboxedOrigin: false
        )
        let page = Page(
            html: """
                <script>
                  const worker = new Worker("task.js");
                  worker.onmessage = e => document.title = [typeof crypto.randomUUID, e.data].join();
                </script>
                """,
            url: URL(string: "https://child.test/")!,
            scripting: true,
            navigationContext: .sameSite,
            inlineFrameContext: frame
        )
        defer { page.close() }
        page.workerScriptLoader = { _ in
            """
            postMessage(isSecureContext && self.crypto instanceof Crypto
              ? typeof crypto.randomUUID() : typeof crypto.randomUUID);
            """
        }
        try await run(page, until: scheme == "https" ? "function,string" : "undefined,undefined")
    }

    @Test(arguments: ["classic", "module"])
    func workerConsoleSharesTheDocumentStream(_ type: String) async throws {
        let page = Page(
            html: """
                <script>
                  const worker = new Worker('task.js', {type: '\(type)'});
                  worker.onmessage = e => { console.log(e.data); document.title = 'done'; };
                </script>
                """,
            url: URL(string: "https://example.test/page")!
        )
        defer { page.close() }
        page.workerScriptLoader = { _ in
            """
            console.log('old');
            console.clear();
            console.info('starting', 2);
            setTimeout(function finish() {
              console.debug({ toString() { throw 1; } });
              console.warn('warning');
              console.error('error');
              console.assert(false, 'check');
              console.trace();
              setTimeout(() => console.log('late'));
              close();
              postMessage('finished');
            });
            """
        }
        try await run(page, until: "done")
        let entries = page.console.snapshot
        #expect(entries.allSatisfy { $0.origin == .console })
        #expect(entries.map(\.level) == [.info, .debug, .warn, .error, .error, .log, .log])
        #expect(
            entries.map(\.text) == [
                "starting 2", "[Object]", "warning", "error", "Assertion failed: check", "Trace", "finished",
            ]
        )
        #expect(entries.first?.position == .init(address: "https://example.test/task.js", line: 3, column: 1))
        let frame = try #require(entries.first { $0.text == "Trace" }?.frames.first)
        #expect(frame.functionName == "finish")
        #expect(frame.position?.line == 9)
        #expect(entries.last?.position?.address == "https://example.test/page")
    }

    @Test(arguments: ["jobs.js", "relay.js"])
    func onlyUncanceledErrorsReachTheOwnerConsole(_ entry: String) async throws {
        let page = Page(
            html: """
                <script>
                  const worker = new Worker('\(entry)');
                  worker.onerror = e => { if (e.message.includes('job')) e.preventDefault() };
                  worker.onmessage = e => document.title = e.data;
                </script>
                """,
            url: URL(string: "https://example.invalid/document")!
        )
        defer { page.close() }
        page.workerScriptLoader = { url in
            if url.path == "/relay.js" {
                return "new Worker('jobs.js').onmessage = e => postMessage(e.data)"
            }
            return """
                queueMicrotask(() => { throw new Error('job') });
                setTimeout(() => { throw new Error('timer') });
                setTimeout(() => postMessage('finished'));
                """
        }
        try await run(page, until: "finished")
        let errors = page.console.snapshot.filter { $0.level == .error }
        #expect(errors.count == 1)
        #expect(errors.first?.text.contains("timer") == true)
        #expect(errors.first?.position?.address == "https://example.invalid/jobs.js")
        #expect(errors.first?.position?.line == 2)
    }

    @Test(arguments: ["classic", "module"])
    func runtimeErrorsCanBeCanceledAtEachTargetAndDoNotStopDelivery(_ type: String) async throws {
        let page = Page(
            html: """
                <script>
                  const worker = new Worker('reply.js', {type: '\(type)'});
                  const seen = [];
                  worker.onmessage = event => { document.title = seen.concat(event.data).join() };
                  worker.onerror = event => {
                    seen.push(event.error === null && event.message.includes('outside') ? 'worker' : 'bad');
                  };
                  window.onerror = (message, file, line, column, error) => {
                    seen.push(error === null && message.includes('outside') ? 'window' : 'bad');
                    return true;
                  };
                  worker.postMessage(1);
                  worker.postMessage(2);
                </script>
                """,
            url: URL(string: "https://example.invalid/document")!
        )
        defer { page.close() }
        page.workerScriptLoader = { _ in
            """
            const marker = new Error('local');
            let local = false;
            self.addEventListener('error', e => { if (e.error === marker) local = e.target === self });
            self.onerror = (message, file, line, column, error) => error === marker;
            self.onmessage = e => {
              if (e.data === 1) throw new Error('outside');
              postMessage(local ? 'handled' : 'bad');
            };
            throw marker;
            """
        }
        try await run(page, until: "worker,window,handled")
        #expect(!page.console.snapshot.contains { $0.level == .error })
    }

    @Test func workerDispatchesUnhandledPromiseRejectionWithItsPromiseAndReason() async throws {
        let page = Page(
            html: """
                <script>
                  const worker = new Worker('rejection.js');
                  worker.onmessage = event => document.title = event.data;
                </script>
                """,
            url: URL(string: "https://example.invalid/document")!
        )
        defer { page.close() }
        page.workerScriptLoader = { _ in
            """
            const pending = Promise.reject('reason');
            self.onunhandledrejection = event => {
              event.preventDefault();
              postMessage([event.type, event.reason, event.promise === pending].join('/'));
            };
            """
        }

        try await run(page, until: "unhandledrejection/reason/true")
        #expect(page.console.snapshot.isEmpty)
    }

    @Test func workerDoesNotDispatchRejectionHandledInTheSameTurn() async throws {
        let page = Page(
            html: """
                <script>
                  const worker = new Worker('caught.js');
                  worker.onmessage = event => document.title = event.data;
                </script>
                """,
            url: URL(string: "https://example.invalid/document")!
        )
        defer { page.close() }
        page.workerScriptLoader = { _ in
            """
            self.onunhandledrejection = () => postMessage('unhandled');
            self.onrejectionhandled = () => postMessage('handled');
            Promise.reject('caught').catch(() => {});
            postMessage('done');
            """
        }

        try await run(page, until: "done")
        #expect(page.console.snapshot.isEmpty)
    }

    @Test func workerNotifiesWhenAReportedRejectionIsHandledLater() async throws {
        let page = Page(
            html: """
                <script>
                  const worker = new Worker('late.js');
                  worker.onmessage = event => document.title = event.data;
                </script>
                """,
            url: URL(string: "https://example.invalid/document")!
        )
        defer { page.close() }
        page.workerScriptLoader = { _ in
            """
            const pending = Promise.reject('reason');
            self.onunhandledrejection = event => {
              event.preventDefault();
              setTimeout(() => pending.catch(() => {}));
            };
            self.onrejectionhandled = event => {
              postMessage([event.type, event.reason, event.promise === pending].join('/'));
            };
            """
        }

        try await run(page, until: "rejectionhandled/reason/true")
        #expect(page.console.snapshot.isEmpty)
    }

    @Test func workerReportsAnUncanceledPromiseRejectionToItsOwnerConsole() async throws {
        let page = Page(
            html: """
                <script>
                  const worker = new Worker('reported.js');
                  worker.onmessage = event => document.title = event.data;
                </script>
                """,
            url: URL(string: "https://example.invalid/document")!
        )
        defer { page.close() }
        page.workerScriptLoader = { _ in
            """
            Promise.reject(new Error('reported'));
            postMessage('done');
            """
        }

        try await run(page, until: "done")
        let rejection = try #require(page.console.snapshot.last)
        #expect(rejection.origin == .exception)
        #expect(rejection.errorClass == "Error")
        #expect(rejection.message == "reported")
    }

    @Test func unsupportedOwnerMessageDataThrowsDataCloneError() async throws {
        let page = Page(
            html: """
                <script>
                  const worker = new Worker('reply.js');
                  try { worker.postMessage(() => {}); }
                  catch (error) { document.title = error.name; }
                </script>
                """,
            url: URL(string: "https://example.invalid/document")!
        )
        page.workerScriptLoader = { _ in "" }

        try await page.prepare(session: BrowserSession())

        #expect(page.title == "DataCloneError")
    }

    @Test func pageDeliversWorkerMessagesInOrderThroughItsTaskQueue() async throws {
        let page = Page(
            html: """
                <script>
                  const worker = new Worker('reply.js');
                  const values = [];
                  const removed = event => values.push('removed');
                  worker.addEventListener('message', removed);
                  worker.removeEventListener('message', removed);
                  worker.onmessage = event => {
                    if (event.data.ready) values.push('ready');
                    else values.push(event.data.value);
                    if (values.length === 3) document.title = values.join(',');
                  };
                  worker.postMessage({ value: 'first' });
                  worker.postMessage({ value: 'second' });
                </script>
                """,
            url: URL(string: "https://example.invalid/document")!
        )
        let gate = AsyncStream.makeStream(of: Void.self)
        defer { page.close() }
        page.workerScriptLoader = { _ in
            for await _ in gate.stream { break }
            return """
                const decoder = new TextDecoder();
                const encoder = new TextEncoder();
                postMessage({ ready: true });
                self.onmessage = event => {
                  const bytes = encoder.encode(event.data.value);
                  postMessage({ value: decoder.decode(bytes) + '!' });
                };
                """
        }
        let session = BrowserSession()
        try await page.prepare(session: session)

        let wake = AsyncStream.makeStream(of: Void.self)
        let pending = page.observeTasks(wake.continuation)
        #expect(pending.fetching && pending.deadline == nil)
        gate.continuation.yield()
        gate.continuation.finish()

        let end = ContinuousClock.now + .seconds(2)
        while page.title != "ready,first!,second!", ContinuousClock.now < end {
            if try await page.runDueTask(session: session) == nil {
                try await Task.sleep(for: .milliseconds(1))
            }
        }

        #expect(page.title == "ready,first!,second!")
        #expect(page.diagnostics.isEmpty)
    }
}
