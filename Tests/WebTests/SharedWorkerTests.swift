import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite("Shared workers")
struct SharedWorkerTests {
    private func waitUntil(
        timeout: Duration = .seconds(5),
        condition: () throws -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while true {
            if try condition() { return }
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for shared worker condition")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func drain(_ pages: [Page], session: BrowserSession, until done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !done() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for pages to settle")
                return
            }
            for page in pages {
                if let scripts = page.scripts {
                    scripts.workers?.startPending(session: session)
                    while (try? scripts.workers?.deliverNext()) == true {}
                }
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func sameOriginDocumentsShareStateAcrossPortsWhileDistinctNamesAndOriginsStayIsolated()
        async throws
    {
        let session = BrowserSession()
        let workerSource: WorkerScriptLoader = { url in
            """
            let count = 0;
            const peers = [];
            const checks = [
                self instanceof SharedWorkerGlobalScope,
                self instanceof WorkerGlobalScope,
                self instanceof EventTarget,
                typeof self.postMessage === "undefined",
                typeof self.onmessage === "undefined",
                typeof self.SharedWorker === "undefined",
                self.name,
            ].join(":");
            self.onconnect = event => {
                const port = event.ports[0];
                const eventOk = event instanceof MessageEvent
                    && event.type === "connect"
                    && event.source === port
                    && event.ports.length === 1
                    && Object.isFrozen(event.ports)
                    && event.data === null;
                peers.push(port);
                port.onmessage = msg => {
                    count += msg.data.delta;
                    port.postMessage({
                        count,
                        peerCount: peers.length,
                        checks,
                        eventOk,
                        url: "\(url.path)",
                    });
                };
            };
            """
        }

        let originA1 = Page(
            html: """
                <script>
                const w = new SharedWorker("/counter.js", "shared");
                w.port.onmessage = e => {
                    const d = e.data;
                    document.title = [d.count, d.peerCount, d.checks, d.eventOk].join("|");
                };
                w.port.postMessage({ delta: 2 });
                </script>
                """,
            url: URL(string: "https://alpha.example.test/one")!
        )
        originA1.workerScriptLoader = workerSource
        let originA2 = Page(
            html: """
                <script>
                const w = new SharedWorker("/counter.js", { name: "shared" });
                w.port.onmessage = e => {
                    const d = e.data;
                    document.title = [d.count, d.peerCount, d.checks, d.eventOk].join("|");
                };
                w.port.postMessage({ delta: 5 });
                </script>
                """,
            url: URL(string: "https://alpha.example.test/two")!
        )
        originA2.workerScriptLoader = workerSource
        let distinctName = Page(
            html: """
                <script>
                const w = new SharedWorker("/counter.js", "other");
                w.port.onmessage = e => {
                    const d = e.data;
                    document.title = [d.count, d.peerCount, d.checks, d.eventOk].join("|");
                };
                w.port.postMessage({ delta: 10 });
                </script>
                """,
            url: URL(string: "https://alpha.example.test/three")!
        )
        distinctName.workerScriptLoader = workerSource
        let originB = Page(
            html: """
                <script>
                const w = new SharedWorker("/counter.js", "shared");
                w.port.onmessage = e => {
                    const d = e.data;
                    document.title = [d.count, d.peerCount, d.checks, d.eventOk].join("|");
                };
                w.port.postMessage({ delta: 100 });
                </script>
                """,
            url: URL(string: "https://beta.example.test/one")!
        )
        originB.workerScriptLoader = workerSource

        defer {
            originA1.close()
            originA2.close()
            distinctName.close()
            originB.close()
        }

        // Prepare originA1 first and wait for its reply so order is deterministic.
        try await originA1.prepare(session: session)
        try await drain([originA1], session: session) { originA1.title.contains("|") }
        #expect(originA1.title == "2|1|true:true:true:true:true:true:shared|true")

        // Connect originA2 to the same shared worker: count accumulates 2 + 5 = 7, peerCount = 2.
        try await originA2.prepare(session: session)
        try await drain([originA1, originA2], session: session) { originA2.title.contains("|") }
        #expect(originA2.title == "7|2|true:true:true:true:true:true:shared|true")

        // Different name and different origin each receive isolated shared workers.
        try await distinctName.prepare(session: session)
        try await originB.prepare(session: session)
        try await drain([distinctName, originB], session: session) {
            distinctName.title.contains("|") && originB.title.contains("|")
        }
        #expect(distinctName.title == "10|1|true:true:true:true:true:true:other|true")
        #expect(originB.title == "100|1|true:true:true:true:true:true:shared|true")
    }

    @Test func sharedWorkerBroadcastsAcrossConnectedClientsAndSupportsCloseAndRestart() async throws {
        let session = BrowserSession()
        let loader: WorkerScriptLoader = { _ in
            """
            const clients = [];
            let seq = 0;
            self.addEventListener("connect", event => {
                const port = event.ports[0];
                clients.push(port);
                port.addEventListener("message", msg => {
                    if (msg.data === "close") {
                        port.postMessage("closing:" + (++seq));
                        self.close();
                        return;
                    }
                    seq += 1;
                    for (const peer of clients) peer.postMessage(msg.data + ":" + seq);
                });
                port.start();
            });
            """
        }

        let page1 = Page(
            html: """
                <script>
                const received = [];
                const w = new SharedWorker("/hub.js", "hub");
                w.port.onmessage = e => {
                    received.push(e.data);
                    document.title = received.join(",");
                };
                w.port.postMessage("hi");
                </script>
                """,
            url: URL(string: "https://hub.example.test/a")!
        )
        page1.workerScriptLoader = loader
        let page2 = Page(
            html: """
                <script>
                const received = [];
                const w = new SharedWorker("/hub.js", "hub");
                w.port.onmessage = e => {
                    received.push(e.data);
                    document.title = received.join(",");
                };
                w.port.postMessage("yo");
                </script>
                """,
            url: URL(string: "https://hub.example.test/b")!
        )
        page2.workerScriptLoader = loader

        defer {
            page1.close()
            page2.close()
        }

        try await page1.prepare(session: session)
        try await drain([page1], session: session) { page1.title == "hi:1" }
        try await page2.prepare(session: session)
        try await drain([page1, page2], session: session) {
            page1.title == "hi:1,yo:2" && page2.title == "yo:2"
        }
        #expect(page1.title == "hi:1,yo:2")
        #expect(page2.title == "yo:2")

        // Closing the worker from inside via self.close() drops it so a fresh client starts at seq 0.
        let closer = Page(
            html: """
                <script>
                const w = new SharedWorker("/hub.js", "hub");
                w.port.onmessage = e => { document.title = e.data; };
                w.port.postMessage("close");
                </script>
                """,
            url: URL(string: "https://hub.example.test/c")!
        )
        closer.workerScriptLoader = loader
        defer { closer.close() }
        try await closer.prepare(session: session)
        try await drain([page1, page2, closer], session: session) { closer.title == "closing:3" }
        #expect(closer.title == "closing:3")

        // Wait briefly for worker close callback to evict the registry entry, then reconnect fresh.
        try await Task.sleep(for: .milliseconds(30))
        let fresh = Page(
            html: """
                <script>
                const w = new SharedWorker("/hub.js", "hub");
                w.port.onmessage = e => { document.title = e.data; };
                w.port.postMessage("fresh");
                </script>
                """,
            url: URL(string: "https://hub.example.test/d")!
        )
        fresh.workerScriptLoader = loader
        defer { fresh.close() }
        try await fresh.prepare(session: session)
        try await drain([fresh], session: session) { fresh.title == "fresh:1" }
        #expect(fresh.title == "fresh:1")
    }

    @Test func sharedWorkerValidatesArgumentsOriginOptionsAndReportsStartupErrors() async throws {
        let session = BrowserSession()
        let failingLoader: WorkerScriptLoader = { url in
            if url.path == "/broken.js" {
                throw URLError(.fileDoesNotExist)
            }
            return """
                self.onconnect = e => {
                    const p = e.ports[0];
                    p.onmessage = m => p.postMessage("ok:" + m.data);
                };
                """
        }

        let page = Page(
            html: """
                <script>
                function errName(fn) {
                    try { fn(); return "none"; } catch (e) { return e.name; }
                }

                const ok = new SharedWorker("/ok.js", { name: "opts", type: "classic" });
                const portGetter = Object.getOwnPropertyDescriptor(SharedWorker.prototype, "port").get;
                const errors = [
                    errName(() => SharedWorker("/ok.js")),
                    errName(() => new SharedWorker()),
                    errName(() => new SharedWorker("http://[::1")),
                    errName(() => new SharedWorker("https://other.example.test/ok.js")),
                    errName(() => new SharedWorker("/ok.js", { name: "opts", type: "module" })),
                    errName(() => portGetter.call({})),
                ];

                const broken = new SharedWorker("/broken.js", "bad");
                const errorEvents = [];
                broken.onerror = () => errorEvents.push("on");
                broken.addEventListener("error", () => {
                    errorEvents.push("ev");
                    document.title = [
                        ok instanceof SharedWorker,
                        ok instanceof EventTarget,
                        ok.port instanceof MessagePort,
                        SharedWorker.length === 1,
                        ...errors,
                        errorEvents.join(","),
                    ].join("|");
                });
                </script>
                """,
            url: URL(string: "https://validate.example.test/index.html")!
        )
        page.workerScriptLoader = failingLoader
        defer { page.close() }
        try await page.prepare(session: session)
        try await drain([page], session: session) { page.title.contains("|") }
        #expect(
            page.title
                == "true|true|true|true|TypeError|TypeError|SyntaxError|SecurityError|SecurityError|TypeError|on,ev"
        )
    }

    @Test func sharedWorkerSupportsModuleType() async throws {
        let session = BrowserSession()
        let loader: WorkerScriptLoader = { _ in
            """
            let n = 10;
            self.onconnect = event => {
                const port = event.ports[0];
                port.onmessage = msg => {
                    n += msg.data;
                    port.postMessage(n);
                };
            };
            """
        }

        let p1 = Page(
            html: """
                <script>
                const w = new SharedWorker("/mod.js", { name: "m", type: "module" });
                w.port.onmessage = e => { document.title = String(e.data); };
                w.port.postMessage(5);
                </script>
                """,
            url: URL(string: "https://module.example.test/1")!
        )
        p1.workerScriptLoader = loader
        let p2 = Page(
            html: """
                <script>
                const w = new SharedWorker("/mod.js", { name: "m", type: "module" });
                w.port.onmessage = e => { document.title = String(e.data); };
                w.port.postMessage(7);
                </script>
                """,
            url: URL(string: "https://module.example.test/2")!
        )
        p2.workerScriptLoader = loader
        defer {
            p1.close()
            p2.close()
        }

        try await p1.prepare(session: session)
        try await drain([p1], session: session) { p1.title == "15" }
        try await p2.prepare(session: session)
        try await drain([p1, p2], session: session) { p2.title == "22" }
        #expect(p1.title == "15")
        #expect(p2.title == "22")
    }
}
