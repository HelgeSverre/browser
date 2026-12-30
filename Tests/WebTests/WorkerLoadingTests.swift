import Foundation
import Networking
import Synchronization
import Testing

@testable import Web

@Suite("Worker script loading", .serialized)
struct WorkerLoadingTests {
    private let session = WorkerTransport.session()
    private let document = URL(string: "https://scripts.example.test/dir/page#fragment")!

    private func load(_ script: String, policy: [String] = []) async throws -> Page {
        let page = Page(html: "<script nonce=good>\(script)</script>", url: document)
        try await page.prepare(session: session, policyHeaders: policy)
        return page
    }

    private func drain(_ page: Page, until expected: String) async throws {
        defer { page.close() }
        try await waitForTitle(page, expected)
    }

    private func waitForTitle(_ page: Page, _ expected: String) async throws {
        try await waitForResult(on: page, session: session) {
            $0.title == expected || !$0.diagnostics.isEmpty
        }
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == expected)
    }

    @Test func redirectedClassicImportsShareTheWorkerGlobalAndRunInOrder() async throws {
        let page = try await load(
            """
            document.cookie = "color=red; Path=/";
            const worker = new Worker('start.js', {name: 'alpha', credentials: 'omit'});
            worker.onmessage = e => document.title = e.data;
            """
        )
        try await drain(page, until: "alpha/one/two/one/lib/classic.js")
        let requests = WorkerTransport.requests.withLock { $0 }
        #expect(
            requests.map { $0.url?.path } == [
                "/dir/start.js", "/lib/classic.js", "/lib/one.js", "/lib/two.js", "/lib/one.js",
            ]
        )
        #expect(requests.first?.value(forHTTPHeaderField: "Cookie") == "color=red")
        #expect(
            requests.first?.value(forHTTPHeaderField: "Referer") == "https://scripts.example.test/dir/page"
        )
        #expect(requests.dropFirst().allSatisfy { $0.value(forHTTPHeaderField: "Referer") == nil })
    }

    @Test func opaqueClassicCallbacksMuteTheErrorBeforeEitherRealmObservesIt() async throws {
        let page = try await load(
            """
            const worker = new Worker('listener.js');
            worker.onmessage = e => document.title = e.data;
            worker.onerror = e => {
              e.preventDefault();
              document.title += '/' + [e.message, e.filename, e.lineno, e.colno, e.error === null].join();
            };
            worker.postMessage(0);
            """
        )
        try await drain(page, until: "Script error.,,0,0,true/Script error.,,0,0,true")
    }

    @Test func workerJSONImports() async throws {
        let page = try await load(
            """
            const worker = new Worker('values.js', {type: 'module'});
            worker.onmessage = e => document.title = e.data;
            """
        )
        try await drain(page, until: "7/true")
    }

    @Test func moduleMapIsSharedOnlyInsideOneWorker() async throws {
        await session.setDocumentCookie("color=red; Path=/", for: document)
        let page = try await load(
            """
            for (let i = 0; i < 2; ++i) {
              const worker = new Worker('module.js', {type:'module', credentials:'omit'});
              worker.onmessage = e => document.title += e.data;
            }
            """
        )
        defer { page.close() }
        let result = "1/TypeError/https://scripts.example.test/lib/value.js"
        try await waitForTitle(page, result + result)
        let logs = page.console.snapshot.filter { $0.origin == .console }
        #expect(
            logs.map(\.position?.address)
                == Array(repeating: "https://scripts.example.test/lib/main.js", count: 2)
        )
        let requests = WorkerTransport.requests.withLock { $0 }
        #expect(requests.filter { $0.url?.path == "/lib/value.js" }.count == 2)
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Cookie") == nil })
        #expect(await session.documentCookie(for: document) == "color=red")
    }

    @Test func invalidWorkerArgumentsThrowBeforeAnyRequest() async throws {
        let page = try await load(
            """
            try { new Worker('https://['); } catch (e) {
              if (e instanceof DOMException) document.title = e.name;
            }
            try { new Worker('start.js', { credentials: 'bad' }); } catch (e) {
              document.title += '/' + e.name;
            }
            """
        )
        try await drain(page, until: "SyntaxError/TypeError")
        #expect(WorkerTransport.requests.withLock { $0.isEmpty })
    }

    @Test(arguments: ["include", "same-origin"])
    func moduleDependenciesUseCORSAndRequestedCredentials(_ mode: String) async throws {
        let page = try await load(
            """
            document.cookie = "color=red; Domain=example.test; Path=/";
            const worker = new Worker('remote.js', {type:'module', credentials:'\(mode)'});
            worker.onmessage = e => document.title = e.data;
            """
        )
        try await drain(page, until: "loaded")
        let requests = WorkerTransport.requests.withLock { $0 }
        let remote = try #require(requests.first { $0.url?.path == "/dependency.js" })
        #expect(remote.value(forHTTPHeaderField: "Origin") == "https://scripts.example.test")
        #expect(remote.value(forHTTPHeaderField: "Referer") == "https://scripts.example.test/")
        #expect(remote.value(forHTTPHeaderField: "Cookie") == (mode == "include" ? "color=red" : nil))
        #expect(requests.last?.url?.path == "/nested.js")
        #expect(requests.last?.value(forHTTPHeaderField: "Referer") == nil)
    }

    @Test(arguments: ["classic", "module"])
    func blobWorkerKeepsItsEntryAfterRevocationAndFinishesTheClosingTask(_ mode: String) async throws {
        let page = try await load(
            """
            const source = "onmessage = e => { close(); postMessage([origin, location.origin, " +
              "location.protocol, location.href === e.data, isSecureContext].join()); };";
            const url = URL.createObjectURL(new Blob([source], {type: "text/javascript; charset=utf-8"}));
            const worker = new Worker(url + "#part", {type: "\(mode)"});
            URL.revokeObjectURL(url);
            worker.onmessage = e => document.title = e.data;
            worker.onerror = () => document.title = "error";
            worker.postMessage(url + "#part");
            """,
            policy: ["worker-src 'self'"]
        )
        try await drain(
            page,
            until: "https://scripts.example.test,https://scripts.example.test,blob:,true,true"
        )
        #expect(WorkerTransport.requests.withLock { $0.isEmpty })
    }

    @Test(arguments: ["connect-src 'self'", "connect-src 'none'", "sandbox allow-scripts"])
    func blobWorkerInheritsConnectionPolicyWithoutUsingTheOwnerAsABase(_ policy: String) async throws {
        let page = try await load(
            """
            const code = `
              const original = origin;
              self.origin = "shadow";
              let relative = false;
              try { new Request("./item"); relative = true; } catch {}
              fetch("https://scripts.example.test/api/data").then(r => r.status, e => e.name)
                .then(result => postMessage(relative ? "relative" : [original, origin, result].join("|")));
            `;
            const worker = new Worker(URL.createObjectURL(new Blob([code])));
            worker.onmessage = e => document.title = e.data;
            """,
            policy: [policy]
        )
        let origin = policy == "sandbox allow-scripts" ? "null" : "https://scripts.example.test"
        let allowed = policy == "connect-src 'self'"
        try await drain(page, until: origin + "|shadow" + (allowed ? "|200" : "|TypeError"))
        #expect(
            WorkerTransport.requests.withLock { $0.compactMap { $0.url?.path } }
                == (allowed ? ["/api/data"] : [])
        )
    }

    @Test(arguments: ["blob:", "'self'"])
    func blobWorkerUsesItsOriginAndInheritedPolicyForChildScripts(_ sources: String) async throws {
        let page = try await load(
            """
            const code = `
              const child = new Worker(origin + '/dir/start.js', {name: 'inner'});
              child.onerror = e => postMessage(e.isTrusted && e.target === child ? "blocked" : "bad");
              child.onmessage = e => postMessage(e.data);
            `;
            const worker = new Worker(URL.createObjectURL(new Blob([code])));
            worker.onmessage = e => document.title = e.data;
            """,
            policy: ["worker-src \(sources)"]
        )
        let blocked = sources == "blob:"
        try await drain(page, until: blocked ? "blocked" : "inner/one/two/one/lib/classic.js")
        #expect(WorkerTransport.requests.withLock { $0.isEmpty } == blocked)
    }

    @Test(arguments: ["'unsafe-eval'", "'trusted-types-eval'"])
    func blobWorkerEvalChecksInheritedScriptPolicy(_ keyword: String) async throws {
        let page = try await load(
            """
            const code = `
              const policy = trustedTypes.createPolicy("math", { createScript: text => text });
              try { postMessage(String(eval(policy.createScript("2 * 3")))); }
              catch (e) { postMessage(e.name); }
            `;
            const worker = new Worker(URL.createObjectURL(new Blob([code])));
            worker.onmessage = e => document.title = e.data;
            """,
            policy: ["worker-src blob:; script-src 'unsafe-inline' \(keyword)"]
        )
        // trusted-types-eval only authorizes compilation when Trusted Types are required.
        try await drain(page, until: keyword == "'unsafe-eval'" ? "6" : "EvalError")
    }

    @Test func framesShareBlobURLsAndStartEachOthersRequests() async throws {
        let page = try await load(
            """
            const code = "postMessage('ran')";
            const run = (W, url) => new Promise(done => {
              const worker = new W(url);
              worker.onmessage = e => done(e.data);
              worker.onerror = () => done("failed");
            });
            onload = async () => {
              const url = URL.createObjectURL(new Blob([code]));
              const other = document.body.appendChild(document.createElement("iframe"));
              document.body.appendChild(document.createElement("iframe")).remove();
              await new Promise(done => setTimeout(done));
              const w = other.contentWindow;
              document.title = [
                await run(Worker, url),
                await run(w.Worker, url),
                await run(Worker, URL.createObjectURL(new w.Blob([code]))),
                await run(Worker, w.URL.createObjectURL(new Blob([code]))),
                (await (await w.fetch(url)).text()) === code,
                await new Promise(done => w.setTimeout(done, 0, "resumed"))
              ].join();
            };
            """
        )
        try await drain(page, until: "ran,ran,ran,ran,true,resumed")
    }

    @Test func consoleExplainsWhyAWorkerDidNotStart() async throws {
        let page = try await load(
            """
            const worker = new Worker(URL.createObjectURL(new Blob(["0"])));
            worker.onerror = e => document.title = e.type;
            """,
            policy: ["worker-src 'none'"]
        )
        defer { page.close() }
        try await waitForTitle(page, "error")
        #expect(page.console.snapshot.contains { $0.text.contains("worker did not start: policyRejected") })
    }

    @Test func blobWorkerChecksTypeAndLifetimeBeforeExecution() async throws {
        let page = try await load(
            """
            const script = "postMessage('executed')";
            const url = URL.createObjectURL(new Blob([script], {type: "text/javascript"}));
            URL.revokeObjectURL(url);
            const image = URL.createObjectURL(new Blob([script], {type: "image/png"}));
            const text = URL.createObjectURL(new Blob([script], {type: "text/plain"}));
            for (const worker of [new Worker(url), new Worker(image), new Worker(text, {type:"module"})]) {
              worker.onmessage = e => document.title = e.data;
              worker.onerror = () => document.title += "x";
            }
            """,
            policy: ["worker-src blob:"]
        )
        try await drain(page, until: "xxx")
        #expect(WorkerTransport.requests.withLock { $0.isEmpty })
    }

    @Test(arguments: [
        ("script-src 'nonce-good' 'strict-dynamic'", true),
        ("script-src 'nonce-good' 'strict-dynamic', script-src 'nonce-good' 'self'", true),
        ("script-src 'nonce-good' 'strict-dynamic', worker-src 'none'", false),
        ("script-src 'nonce-good'", false),
        ("script-src-elem 'nonce-good' 'strict-dynamic'; script-src 'none'", false),
        ("script-src 'nonce-good' 'strict-dynamic'; worker-src 'strict-dynamic'", false),
        ("script-src 'nonce-good' 'strict-dynamic'; child-src 'strict-dynamic'", false),
        ("default-src 'nonce-good' 'strict-dynamic'", false),
    ])
    func strictDynamicStartsWorkersOnlyWhenScriptSourcesGovernThem(
        _ policy: String,
        _ allowed: Bool
    ) async throws {
        let page = try await load(
            """
            const code = "value = ''; importScripts(origin + '/lib/one.js'); postMessage(value)";
            for (const path of ['start.js', URL.createObjectURL(new Blob([code]))]) {
              const worker = new Worker(path);
              worker.onmessage = () => document.title += 'm';
              worker.onerror = () => document.title += 'x';
            }
            """,
            policy: [policy]
        )
        try await drain(page, until: allowed ? "mm" : "xx")
        #expect(WorkerTransport.requests.withLock { $0.isEmpty } == !allowed)
    }

    @Test func workerEntryRestrictionsApplyAtEveryHop() async throws {
        let page = try await load(
            """
            const blob = URL.createObjectURL(new Blob(["postMessage(0)"], {type: "text/javascript"}));
            for (const path of [blob, 'blocked.js', 'redirect.js', 'wrong.js', 'https://other.example.test/start.js']) {
              const worker = new Worker(path);
              worker.onerror = () => document.title += 'x';
            }
            """,
            policy: [
                "script-src 'unsafe-inline'; child-src 'none'; worker-src https://scripts.example.test/dir/redirect.js https://scripts.example.test/dir/wrong.js https://other.example.test"
            ]
        )
        try await drain(page, until: "xxxxx")
        #expect(
            WorkerTransport.requests.withLock { $0.compactMap { $0.url?.path }.sorted() } == [
                "/dir/redirect.js", "/dir/wrong.js",
            ]
        )
    }

    @Test func importedThrowsKeepIdentityAndAbortOnlyThatImportList() async throws {
        let page = try await load(
            """
            const worker = new Worker('catch.js');
            worker.onmessage = e => document.title = e.data;
            worker.postMessage(null);
            """
        )
        try await drain(page, until: "same/NetworkError/NetworkError")
        #expect(
            WorkerTransport.requests.withLock { $0.compactMap { $0.url?.path } } == [
                "/dir/catch.js", "/dir/throw.js", "/dir/wrong.js",
            ]
        )
    }

    @Test(arguments: [
        "child-src 'none'; script-src 'self' 'unsafe-inline'", "script-src 'unsafe-inline'",
        "default-src 'none'; script-src-elem 'unsafe-inline'",
    ])
    func workerPolicyFallback(_ policy: String) async throws {
        let page = try await load(
            """
            new Worker('blocked.js').onerror = () => document.title = 'blocked';
            """,
            policy: [policy]
        )
        try await drain(page, until: "blocked")
        #expect(WorkerTransport.requests.withLock { $0.isEmpty })
    }

    @Test func moduleAwaitWorkerError() async throws {
        let page = try await load(
            """
            const worker = new Worker('reject-entry.js', {type:'module'});
            worker.onerror = e => { e.preventDefault(); document.title = 'reported'; };
            """
        )
        try await drain(page, until: "reported")
    }

    @Test func concurrentDynamicImportsReuseStaticBindingsAfterTheCurrentJob() async throws {
        let page = try await load(
            """
            document.cookie = 'key=red; Path=/';
            const worker = new Worker('dynamic.js', {type:'module', credentials:'omit'});
            worker.onmessage = e => document.title = e.data;
            """
        )
        try await drain(page, until: "sync/job/module/1/true/true")
        let requests = WorkerTransport.requests.withLock { $0 }
        #expect(requests.filter { $0.url?.path == "/lib/value.js" }.count == 1)
        #expect(requests.filter { $0.url?.path == "/lib/lazy.js" }.count == 1)
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Cookie") == nil })
        #expect(
            requests.last?.value(forHTTPHeaderField: "Referer")
                == "https://scripts.example.test/lib/importer.js"
        )
    }

    @Test func classicWorkerDynamicImportRejectsFailuresAndRetainsThrownValues() async throws {
        let page = try await load(
            """
            const worker = new Worker('errors.js');
            worker.onmessage = e => document.title = e.data;
            """
        )
        try await drain(page, until: "true/TypeError/TypeError/TypeError")
        let requests = WorkerTransport.requests.withLock { $0 }
        #expect(!requests.contains { $0.url?.host == "other.example.test" })
        #expect(requests.filter { $0.url?.path == "/dir/missing.js" }.count == 1)
    }

    @Test func dedicatedWorkerRequestsOmitClientHintsWithoutChangingTheCreator() async throws {
        let page = Page(
            html: """
                <meta http-equiv="Accept-CH" content="Sec-CH-UA-Arch">
                <script>
                  const worker = new Worker("requests.js");
                  worker.onmessage = () => fetch("open").then(() => document.title = "done");
                </script>
                """,
            url: document
        )
        try await page.prepare(session: session)
        try await drain(page, until: "done")
        let requests = WorkerTransport.requests.withLock { $0 }
        #expect(requests.map { $0.url?.lastPathComponent } == ["requests.js", "empty", "open", "open"])
        for name in ["Sec-CH-UA", "Sec-CH-UA-Arch"] {
            #expect(requests.dropLast().allSatisfy { $0.value(forHTTPHeaderField: name) == nil })
            #expect(requests.last?.value(forHTTPHeaderField: name) != nil)
        }
    }

    @Test func workerFetchUsesItsResponseURLAndPolicy() async throws {
        let page = try await load(
            """
            document.cookie = 'key=blue; Path=/';
            const worker = new Worker('fetch.js', {type:'module', credentials:'omit'});
            worker.onmessage = e => document.title = e.data;
            worker.onerror = () => document.title = 'failed';
            """,
            policy: ["connect-src 'none'"]
        )
        try await drain(
            page,
            until: "https://scripts.example.test|/api/main.js|true|undefined|undefined|7|TypeError|4"
        )
        let requests = WorkerTransport.requests.withLock { $0 }
        #expect(!requests.contains { $0.url?.host == "other.example.test" })
        let data = try #require(requests.first { $0.url?.path == "/api/data" })
        #expect(data.value(forHTTPHeaderField: "Cookie") == "key=blue")
        #expect(data.value(forHTTPHeaderField: "Referer") == "https://scripts.example.test/api/main.js")
        let bytes = try #require(requests.first { $0.url?.path == "/api/bytes" })
        #expect(bytes.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(bytes.value(forHTTPHeaderField: "Referer") == nil)
    }

    private func runChecks(_ checks: String, worker: String?) async throws {
        let script =
            worker.map {
                "const w = new Worker('\($0)'); w.onmessage = e => document.title = e.data;"
            } ?? checks
        let page = try await load(script)
        try await drain(page, until: "passed")
    }

    @Test(arguments: [false, true])
    func headersIterateLiveGuardedPairsInBothRealms(inWorker: Bool) async throws {
        try await runChecks(WorkerTransport.headerChecks, worker: inWorker ? "headers.js" : nil)
    }

    @Test(arguments: [false, true])
    func responseMethodsConsumeOnlyTheirReceiver(inWorker: Bool) async throws {
        try await runChecks(WorkerTransport.bodyChecks, worker: inWorker ? "bodies.js" : nil)
    }

    @Test(arguments: [false, true])
    func bodyBlobsUseTheCurrentHeadersAndOriginalBytes(inWorker: Bool) async throws {
        try await runChecks(WorkerTransport.blobChecks, worker: inWorker ? "blobs.js" : nil)
        let requests = WorkerTransport.requests.withLock { $0.map { $0.url?.path } }
        #expect(requests == (inWorker ? ["/dir/blobs.js", "/dir/binary"] : ["/dir/binary"]))
    }

    @Test(arguments: [false, true])
    func clonesTeeTheCurrentStreamAndKeepIndependentHeaders(inWorker: Bool) async throws {
        try await runChecks(WorkerTransport.cloneChecks, worker: inWorker ? "clones.js" : nil)
    }

    @Test(arguments: [false, true])
    func clonedResponseStreamsShareOneTransfer(cancelBoth: Bool) async throws {
        let page = try await load(
            """
            fetch("held.txt").then(async response => {
              const clone = response.clone();
              if (clone.status !== 200 || clone.url !== response.url || clone.type !== response.type ||
                  clone.headers.get("x-value") !== "ok") return "metadata";
              try { clone.headers.set("x", "v"); return "mutable"; } catch (e) {}
              const reader = response.body.getReader({mode: "byob"});
              const first = await reader.read(new Uint8Array(3));
              const cancelled = reader.cancel();
              document.title = new TextDecoder().decode(first.value);
              const result = \(cancelBoth ? "await clone.body.cancel()" : "await clone.text()");
              await cancelled;
              return result ?? "cancelled";
            }).then(value => document.title = value, e => document.title = String(e));
            """
        )
        defer { page.close() }
        defer { WorkerTransport.held.withLock { $0 = nil } }
        if cancelBoth {
            try await waitForTitle(page, "cancelled")
            try await waitForCancellation()
        } else {
            try await waitForTitle(page, "mis")
            let stream = try #require(WorkerTransport.held.withLock { $0?.transport })
            stream.client?.urlProtocol(stream, didLoad: Data("sing".utf8))
            stream.client?.urlProtocolDidFinishLoading(stream)
            try await waitForTitle(page, "missing")
        }
        #expect(WorkerTransport.requests.withLock { $0.count } == 1)
    }

    @Test(arguments: [false, true])
    func constructedResponsesSnapshotTheirBodyAndOwnTheirHeaders(inWorker: Bool) async throws {
        try await runChecks(WorkerTransport.constructorChecks, worker: inWorker ? "response.js" : nil)
    }

    @Test(arguments: [false, true])
    func requestClonesAndFetchOverridesInEachRealm(inWorker: Bool) async throws {
        try await runChecks(WorkerTransport.requestChecks, worker: inWorker ? "request.js" : nil)
        let requests = WorkerTransport.requests.withLock { $0 }.filter { $0.url?.path == "/dir/detail" }
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "X-Value") == "new")
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(request.value(forHTTPHeaderField: "Referer") == nil)
    }

    @Test(arguments: [false, true])
    func noCORSFetchFiltersCrossOriginResponses(inWorker: Bool) async throws {
        try await runChecks(WorkerTransport.noCORSChecks, worker: inWorker ? "opaque.js" : nil)
        let requests = WorkerTransport.requests.withLock { $0 }
        let head = try #require(requests.first { $0.httpMethod == "HEAD" })
        #expect(head.value(forHTTPHeaderField: "Origin") == nil)
        #expect(head.value(forHTTPHeaderField: "X-Test") == nil)
        let post = try #require(requests.first { $0.httpMethod == "POST" })
        #expect(post.value(forHTTPHeaderField: "Origin") == "null")
    }

    @Test func requestUsesTheDocumentBaseWithoutChangingItsOrigin() async throws {
        let page = Page(
            html: """
                <base href="https://other.example.test/dir/">
                <script>
                const request = new Request("public.txt", {mode: "same-origin"});
                fetch(request).catch(e => document.title = request.url + " " + e.name);
                </script>
                """,
            url: document
        )
        try await page.prepare(session: session)
        try await drain(page, until: "https://other.example.test/dir/public.txt TypeError")
        #expect(WorkerTransport.requests.withLock { $0.isEmpty })
    }

    @Test func requestConversionAndNetworkFailuresPrecedeTransport() async throws {
        let page = try await load(
            """
            function throwsType(f) { try { f(); } catch (e) { return e instanceof TypeError; } }
            const token = {}, options = { get method() { throw token; } };
            const checks = [
              () => Request("detail"), () => new Request(), () => new Request("https://user@host.test/"),
              () => new Request("detail", {method:"trace"}), () => new Request("detail", {method:"bad name"}),
              () => new Request("detail", {body:"a"}), () => new Request("detail", {signal:{}}),
              () => new Request("detail", {cache:"only-if-cached"}),
              () => Request.prototype.clone.call({})
            ];
            const long = "a".repeat(65536);
            const large = new Request("detail?" + long, {headers: {x: long}});
            const guarded = new Request("detail", {mode:"no-cors", headers: new Headers({
                "X-Value":"x", "Content-Type":"text/plain"
            })}).headers;
            guarded.delete("content-type");
            const requests = [
              new Request("detail", {method:"POST", body:"x".repeat(65537), keepalive:true}),
              new Request("https://other.example.test/dir/public.txt", {method:"POST", body:"x", mode:"same-origin"}),
              new Request("ftp://example.test/detail")
            ];
            Promise.all([fetch("detail", options).catch(e => e === token),
              ...requests.map(r => fetch(r).catch(e => e instanceof TypeError))])
              .then(results => document.title = String(!guarded.has("x-value") && !guarded.has("content-type")
                && large.url.endsWith(long) && large.headers.get("x") === long
                && checks.every(throwsType) && results.every(x => x === true)));
            """
        )
        try await drain(page, until: "true")
        #expect(WorkerTransport.requests.withLock { $0.isEmpty })
    }

    @Test func responseInitializationConvertsArgumentsAndRejectsInvalidFields() async throws {
        let page = try await load(
            #"""
            function rejects(error, operation) {
              try { operation(); } catch (e) { return e instanceof error; }
              return false;
            }
            const bytes = new Uint8Array([65]);
            const response = new Response(bytes, {
              get headers() { bytes[0] = 66; return {x: " y "}; },
              status: 65536 + 404, statusText: "Missing"
            });
            bytes[0] = 67;
            const invalid = [{statusText: "\n"}, {statusText: "\u0100"}, {headers: [["x"]]}, {headers: [null]},
              {headers: {"bad name": "a"}}, {headers: {x: "a\r\nb"}}, {headers: {x: "\0"}},
              {headers: {x: "\u0100"}}, {headers: {"set-cookie": "a\nb"}}, {headers: 1}];
            const token = {};
            let same = false;
            try { new Response(null, {headers: {get [Symbol.iterator]() { throw token; }}}); }
            catch (e) { same = e === token; }
            const checks = [
              same,
              rejects(TypeError, () => Response()),
              [199, 600].every(status => rejects(RangeError, () => new Response(null, {status}))),
              [204, 205, 304].every(status => rejects(TypeError, () => new Response("", {status}))),
              invalid.every(init => rejects(TypeError, () => new Response(null, init))),
              rejects(TypeError, () => response.headers.get("bad name")),
              rejects(TypeError, () => response.headers.set("x", "bad\nvalue")),
              rejects(TypeError, () => response.headers.has.call({}, "x")),
              response.status === 404 && !response.ok && response.headers.get("x") === "y"
            ];
            response.text().then(text => document.title = checks.every(Boolean) ? text : checks.join());
            """#
        )
        try await drain(page, until: "B")
    }

    @Test(arguments: [false, true])
    func webAssemblyConsumesFetchResponsesInTheCallingRealm(inWorker: Bool) async throws {
        try await runChecks(WorkerTransport.wasmChecks, worker: inWorker ? "wasm.js" : nil)
    }

    enum Ending { case complete, invalid, disconnected, closed }

    @Test(arguments: [false, true], [Ending.complete, .invalid, .disconnected, .closed])
    func streamedCompilationWaitsForTheFinalChunk(inWorker: Bool, ending: Ending) async throws {
        let page = try await load(
            inWorker
                ? "const w = new Worker('stream.js'); w.onmessage = e => document.title = e.data;"
                : WorkerTransport.streamChecks
        )
        defer { page.close() }
        try await waitForTitle(page, "reading")
        if !inWorker {
            let bridge = try #require(page.scripts)
            let compilation = try #require(bridge.fetches.readers.values.first?.compilation)
            try await waitUntil { compilation.validatedFunctionCount > 0 }
            #expect(compilation.validatedFunctionCount == 1)
        }
        let stream = try #require(WorkerTransport.held.withLock { $0?.transport })
        defer { WorkerTransport.held.withLock { $0 = nil } }
        if ending == .closed {
            page.close()
            try await waitForCancellation()
            return
        }
        // A malformed section is a compile error only if the transfer succeeds.
        stream.client?.urlProtocol(stream, didLoad: ending == .complete ? Data([0, 2, 1, 97]) : Data([255]))
        if ending == .disconnected {
            stream.client?.urlProtocol(stream, didFailWithError: URLError(.networkConnectionLost))
            try await waitForTitle(page, "readingTypeError")
            return
        }
        stream.client?.urlProtocolDidFinishLoading(stream)
        try await waitForTitle(page, ending == .complete ? "reading/import/9" : "readingCompileError")
    }

    @Test(arguments: [false, true])
    func requestResponseTypesAndRedirectsInBothRealms(inWorker: Bool) async throws {
        try await runChecks(WorkerTransport.xhrChecks, worker: inWorker ? "xhr.js" : nil)
    }

    @Test func workerRequestUsesFinalScriptBaseAndChecksRedirectPolicy() async throws {
        let page = try await load("new Worker('xhr-redirect.js').onmessage = e => document.title = e.data")
        try await drain(page, until: "passed")
        #expect(
            WorkerTransport.requests.withLock { $0.compactMap { $0.url?.path } } == [
                "/dir/xhr-redirect.js", "/api/xhr.js", "/api/data", "/dir/leave",
            ]
        )
    }

    @Test(arguments: ["abort", "timeout", "close"])
    func workerRequestCancelsActiveResponse(_ action: String) async throws {
        let page = try await load(
            """
            const w = new Worker("xhr-cancel.js");
            w.onmessage = e => document.title = e.data;
            w.postMessage("\(action)");
            """
        )
        defer {
            page.close()
            WorkerTransport.held.withLock { $0 = nil }
        }
        try await waitForTitle(page, action == "close" ? "closing" : "\(action)/4/0//loadend")
        try await waitForCancellation()
    }

    @Test(arguments: [Ending.complete, .disconnected, .closed], ["GET", "POST"])
    func requestStreamsBeforeCompletionAndFiltersResponseHeaders(ending: Ending, method: String) async throws
    {
        let page = try await load(
            """
            const x = new XMLHttpRequest(), seen = [];
            x.onreadystatechange = () => {
              if (seen[seen.length - 1] !== x.readyState) seen.push(x.readyState);
              if (x.readyState === x.HEADERS_RECEIVED && (x.status !== 200 || x.responseText !== ""))
                seen.push("bad headers");
              document.title = x.readyState === x.LOADING ? x.responseText : seen.join("/");
            };
            x.addEventListener("load", function (e) {
              if (e instanceof ProgressEvent && e.target === x && this === x && e.isTrusted &&
                  e.loaded === 7 && e.total === 7 && e.lengthComputable && x.response === x.responseText &&
                  x.getResponseHeader("X-Value") === "ok" && x.getResponseHeader("set-cookie") === null &&
                  x.getAllResponseHeaders().includes("x-value: ok\\r\\n") &&
                  !x.getAllResponseHeaders().includes("set-cookie") && x.responseURL.endsWith("/dir/held.txt"))
                seen.push(x.status, x.response);
            });
            x.onerror = e => seen.push("error", x.status, e.loaded, x.responseText);
            x.onloadend = () => document.title = seen.join("/");
            document.cookie = "color=red; Path=/";
            x.open("\(method.lowercased())", "held.txt#part");
            x.timeout = 60_000;
            x.send("sample");
            """
        )
        defer { page.close() }
        try await waitForTitle(page, "mis")
        let stream = try #require(WorkerTransport.held.withLock { $0?.transport })
        defer { WorkerTransport.held.withLock { $0 = nil } }
        #expect(stream.request.httpMethod == method)
        if method == "GET" {
            #expect(stream.request.httpBody == nil)
        } else {
            #expect(stream.request.value(forHTTPHeaderField: "Content-Type") == "text/plain;charset=UTF-8")
            #expect(stream.request.value(forHTTPHeaderField: "Origin") == "https://scripts.example.test")
        }
        #expect(stream.request.value(forHTTPHeaderField: "Cookie") == "color=red")
        if ending == .closed {
            page.close()
            #expect(page.nextTaskDeadline == nil)
            try await waitForCancellation()
            return
        }
        if ending == .disconnected {
            stream.client?.urlProtocol(stream, didFailWithError: URLError(.networkConnectionLost))
            try await waitForTitle(page, "1/2/3/4/error/0/0/")
            return
        }
        stream.client?.urlProtocol(stream, didLoad: Data("sing".utf8))
        stream.client?.urlProtocolDidFinishLoading(stream)
        try await waitForTitle(page, "1/2/3/4/200/missing")
    }

    @Test func requestTimeoutChangesUseTheOriginalStartAndAllowReuse() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let page = Page(
            html: """
                <script>
                  const x = new XMLHttpRequest(), seen = [];
                  x.timeout = 20.9;
                  x.open("POST", "held.txt");
                  x.onreadystatechange = () => { if (x.readyState === 4) seen.push("done"); };
                  x.onprogress = e => { if (e.loaded === 3) document.title = "reading"; };
                  x.addEventListener("timeout", e => {
                    if (e instanceof ProgressEvent && e.isTrusted && !e.lengthComputable && !e.loaded && !e.total &&
                        !x.status && !x.responseText && !x.responseURL && !x.getAllResponseHeaders())
                      seen.push(e.type);
                  });
                  x.ontimeout = () => {
                    x.open("HEAD", "detail");
                    x.send();
                  };
                  x.onerror = x.onabort = e => seen.push(e.type);
                  x.onload = () => seen.push(x.status);
                  x.onloadend = () => { seen.push("end"); document.title = seen.join("/"); };
                  x.send("first");
                </script>
                """,
            url: document
        )
        defer {
            page.close()
            WorkerTransport.held.withLock { $0 = nil }
        }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        try await waitForTitle(page, "reading")
        #expect(page.nextTaskDeadline == start + .milliseconds(20))
        clock.withLock { $0 = start + .milliseconds(10) }
        _ = try await page.evaluateConsole("x.timeout = 40", in: page.console, session: session)
        #expect(page.nextTaskDeadline == start + .milliseconds(40))
        clock.withLock { $0 = start + .milliseconds(30) }
        #expect(try await page.runDueTask(session: session) == nil)
        _ = try await page.evaluateConsole("x.timeout = 0", in: page.console, session: session)
        #expect(page.nextTaskDeadline == nil)
        _ = try await page.evaluateConsole("x.timeout = 15; x.timeout", in: page.console, session: session)
        #expect(page.console.snapshot.last?.text == "15")
        #expect(page.title == "reading")
        #expect(try await page.runDueTask(session: session)?.title == "done/timeout/end")
        try await waitForCancellation()
        try await waitForTitle(page, "done/timeout/end/done/404/end")
        clock.withLock { $0 += .seconds(1) }
        #expect(try await page.runDueTask(session: session) == nil)
        #expect(page.nextTaskDeadline == nil)
    }

    @Test func requestTimeoutIncludesTimeWaitingForAFetchSlot() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let page = Page(
            html: """
                <script>
                  for (let i = 0; i < \(session.requestConcurrency); ++i) fetch("pending.js");
                  const x = new XMLHttpRequest();
                  x.open("GET", "empty");
                  x.timeout = 30;
                  x.ontimeout = () => document.title += "/timeout";
                  x.send();
                  setTimeout(() => document.title = "timer", 10);
                </script>
                """,
            url: document
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        clock.withLock { $0 += .milliseconds(40) }
        #expect(try await page.runDueTask(session: session)?.title == "timer")
        #expect(try await page.runDueTask(session: session)?.title == "timer/timeout")
        #expect(page.nextTaskDeadline == nil)
        #expect(!WorkerTransport.requests.withLock { $0.contains { $0.url?.path == "/dir/empty" } })
    }

    @Test(arguments: [true, false])
    func requestCompletionCompetesWithTimeoutByArrivalTime(early: Bool) async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let page = Page(
            html: """
                <script>
                  const x = new XMLHttpRequest();
                  x.open("GET", "held.txt");
                  x.timeout = 100;
                  x.onprogress = () => document.title = x.responseText;
                  x.onload = x.ontimeout = e => document.title = e.type;
                  x.onloadend = () => document.title += "/end";
                  x.send();
                </script>
                """,
            url: document
        )
        defer {
            page.close()
            WorkerTransport.held.withLock { $0 = nil }
        }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        try await waitForTitle(page, "mis")
        let stream = try #require(WorkerTransport.held.withLock { $0?.transport })
        clock.withLock { $0 = start + .milliseconds(55) }
        stream.client?.urlProtocol(stream, didLoad: Data("sing".utf8))
        try await waitForTitle(page, "missing")

        // Wait for EOF to enter the inbox, then let the script task run late.
        let wake = AsyncStream<Void>.makeStream()
        defer { wake.continuation.finish() }
        let pending = page.observeTasks(wake.continuation)
        #expect(pending.fetching)
        clock.withLock { $0 = start + .milliseconds(early ? 99 : 101) }
        stream.client?.urlProtocolDidFinishLoading(stream)
        var iterator = wake.stream.makeAsyncIterator()
        _ = await iterator.next()
        clock.withLock { $0 = start + .milliseconds(150) }
        try await waitForTitle(page, early ? "load/end" : "timeout/end")
        #expect(page.nextTaskDeadline == nil)
    }

    @Test func requestAbortCanReopenForHeadWithoutOldReplies() async throws {
        let page = try await load(
            """
            const x = new XMLHttpRequest(), events = [];
            x.onreadystatechange = () => {
              if (x.readyState === 3) x.abort();
            };
            x.onabort = () => {
              events.push("abort", x.readyState, x.status, x.responseText);
              x.open("HEAD", "detail");
              x.send();
            };
            x.onload = () => events.push("load", x.status, x.responseText);
            x.onloadend = () => { events.push("end"); document.title = events.join("/"); };
            x.open("GET", "held.txt");
            x.timeout = 60_000;
            x.send();
            """
        )
        defer { WorkerTransport.held.withLock { $0 = nil } }
        try await drain(page, until: "abort/4/0//end/load/404//end")
        #expect(WorkerTransport.requests.withLock { $0.map(\.httpMethod) } == ["GET", "HEAD"])
        try await waitForCancellation()
    }

    private func waitForCancellation() async throws {
        try await waitUntil { WorkerTransport.cancelled.withLock { $0 } }
        #expect(WorkerTransport.cancelled.withLock { $0 })
    }

    @Test(arguments: ["connect-src 'self'", "connect-src *"])
    func requestPolicyFailuresDoNotExposeResponse(_ policy: String) async throws {
        let page = try await load(
            """
            const x = new XMLHttpRequest(), events = [];
            x.addEventListener("readystatechange", () => events.push(x.readyState));
            x.onerror = () => events.push("error", x.status, x.responseURL, x.getAllResponseHeaders());
            x.onloadend = () => document.title = events.join("/");
            x.open("GET", "https://other.example.test/dir/detail");
            x.send();
            """,
            policy: [policy]
        )
        try await drain(page, until: "1/4/error/0//")
        #expect(WorkerTransport.requests.withLock { $0.count } == (policy == "connect-src *" ? 1 : 0))
    }

    @Test(arguments: ["empty", "leave", "preserve", "https://other.example.test/dir/public.txt"])
    func textPostChecksOriginAndPolicyOnEachHop(_ destination: String) async throws {
        let page = try await load(
            """
            const x = new XMLHttpRequest(), events = [];
            x.open("POST", "\(destination)");
            x.withCredentials = true;
            x.onloadstart = x.onerror = x.onloadend = e => {
              events.push(e.type, x.readyState);
              document.title = events.join("/");
            };
            x.send("sample");
            """,
            policy: [destination == "empty" ? "connect-src 'none'" : "connect-src *"]
        )
        try await drain(page, until: "loadstart/1/error/4/loadend/4")
        let paths = WorkerTransport.requests.withLock { $0.compactMap { $0.url?.path } }
        let initial = ["leave", "preserve"].contains(destination) ? ["/dir/" + destination] : []
        // The remote wildcard response cannot be read with credentials.
        #expect(paths == initial + (destination == "empty" ? [] : ["/dir/public.txt"]))
    }

    @Test func textPostDistinguishesAnEmptyStringFromNoBodyAndResetsHeaders() async throws {
        let page = try await load(
            """
            const x = new XMLHttpRequest();
            const bodies = ["", null, "{}", undefined];
            function next() {
              if (!bodies.length) { document.title = "done"; return; }
              const body = bodies.shift();
              x.open("POST", "empty");
              if (body === "{}") x.setRequestHeader("Content-Type", "application/json");
              x.send(body);
            }
            x.onload = next;
            next();
            """
        )
        try await drain(page, until: "done")
        let types = WorkerTransport.requests.withLock {
            $0.map { $0.value(forHTTPHeaderField: "Content-Type") }
        }
        #expect(types == ["text/plain;charset=UTF-8", nil, "application/json", nil])
    }

    @Test func textPostConvertsBeforeDispatchAndRechecksState() async throws {
        let page = try await load(
            """
            const x = new XMLHttpRequest(), errors = [];
            x.open("POST", "empty");
            try { x.send(Symbol()); } catch (e) { errors.push(e.name); }
            x.onload = () => document.title = errors.join("/");
            try {
              x.send({ toString() { x.open("HEAD", "detail"); x.send("ignored"); return "stale"; } });
            } catch (e) { errors.push(e.name); }
            """
        )
        try await drain(
            page,
            until: "TypeError/InvalidStateError"
        )
        #expect(WorkerTransport.requests.withLock { $0.map(\.httpMethod) } == ["HEAD"])
    }

    @Test func requestHeadersConvertValidateCombineAndReset() async throws {
        let page = try await load(
            #"""
            const x = new XMLHttpRequest(), errors = [];
            function attempt(name, value) {
              try { x.setRequestHeader(name, value); } catch (e) { errors.push(e.name); }
            }
            attempt("x", "a");
            attempt("x", "\u0100");
            let converted = false;
            attempt("\u0100", { toString() { converted = true; return "a"; } });
            if (converted) errors.push("out of order");
            x.open("GET", "empty");
            attempt("large", "a".repeat(65536));
            for (let i = 0; i < 128; i++) x.setRequestHeader("h" + i, "a");
            attempt("overflow", "a");
            x.open("GET", "empty");
            x.setRequestHeader("x-old", "discard");
            x.open("GET", "detail");
            attempt("bad name", "a");
            attempt("Cookie", "bad\nline");
            attempt("x", "a\0b");
            x.setRequestHeader("X-Sample", "\t one \r\n");
            x.setRequestHeader("x-sample", "two");
            x.setRequestHeader("X-Empty", "");
            for (const name of ["Cookie", "Referer", "Origin", "Content-Length", "Sec-Test", "Proxy-Test"])
              x.setRequestHeader(name, "spoof");
            x.setRequestHeader("X-HTTP-Method-Override", "GET, trACe");
            x.onloadstart = () => attempt("x-late", "a");
            x.onload = () => document.title = errors.join("/");
            x.send();
            """#
        )
        try await drain(
            page,
            until: "InvalidStateError/TypeError/TypeError/"
                + "SyntaxError/SyntaxError/SyntaxError/InvalidStateError"
        )
        let request = try #require(WorkerTransport.requests.withLock { $0.first })
        #expect(request.value(forHTTPHeaderField: "X-Sample") == "one, two")
        #expect(request.value(forHTTPHeaderField: "X-Empty") == "")
        #expect(request.value(forHTTPHeaderField: "Referer") == "https://scripts.example.test/dir/page")
        for name in [
            "Cookie", "Origin", "Sec-Test", "Proxy-Test", "X-HTTP-Method-Override", "X-Old", "X-Late",
        ] {
            #expect(request.value(forHTTPHeaderField: name) == nil)
        }
        #expect(request.value(forHTTPHeaderField: "Content-Length") != "spoof")
    }

    @Test func requestHeadersRespectRedirectOriginsAndInspectorRedaction() async throws {
        let log = NetworkLog()
        log.isRecording = true
        let page = Page(
            html: """
                <script>
                  const x = new XMLHttpRequest();
                  x.open("HEAD", "leave");
                  x.setRequestHeader("Authorization", "test");
                  x.setRequestHeader("Accept", "text/plain");
                  x.setRequestHeader("Content-Language", "en-US");
                  x.onload = () => document.title = String(x.status);
                  x.send();
                </script>
                """,
            url: document
        )
        try await page.prepare(session: session, networkLog: log)
        try await drain(page, until: "200")
        let requests = WorkerTransport.requests.withLock { $0 }
        #expect(requests.map(\.httpMethod) == ["HEAD", "HEAD"])
        #expect(requests.first?.value(forHTTPHeaderField: "Authorization") == "test")
        #expect(requests.last?.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(requests.last?.value(forHTTPHeaderField: "Accept") == "text/plain")
        #expect(requests.last?.value(forHTTPHeaderField: "Content-Language") == "en-US")
        #expect(requests.last?.value(forHTTPHeaderField: "Origin") == "https://scripts.example.test")
        #expect(log.snapshot.first?.requestHeaders["authorization"] == ["[redacted]"])
    }

    @Test(arguments: [false, true])
    func requestHeadersRequiringPreflightStopAfterDeniedOptions(redirect: Bool) async throws {
        let page = try await load(
            """
            const x = new XMLHttpRequest();
            x.open("GET", "\(redirect ? "leave" : "https://other.example.test/dir/public.txt")");
            x.setRequestHeader("X-Sample", "one");
            x.onerror = () => document.title = "blocked/" + x.status;
            x.onload = () => document.title = "sent";
            x.send();
            """
        )
        try await drain(page, until: "blocked/0")
        let requests = WorkerTransport.requests.withLock { $0 }
        #expect(requests.map(\.httpMethod) == (redirect ? ["GET", "OPTIONS"] : ["OPTIONS"]))
        #expect(requests.last?.url?.path == "/dir/public.txt")
        #expect(requests.last?.value(forHTTPHeaderField: "Access-Control-Request-Headers") == "x-sample")
        #expect(requests.last?.value(forHTTPHeaderField: "X-Sample") == nil)
        if redirect { #expect(requests.first?.value(forHTTPHeaderField: "X-Sample") == "one") }
    }

    @Test func requestInspectorRecordsOnlyTheNetworkTransferAndCORSFiltersScriptHeaders() async throws {
        let log = NetworkLog()
        log.isRecording = true
        let page = Page(
            html: """
                <script>
                  const x = new XMLHttpRequest();
                  x.onload = () => {
                    if (!x.getAllResponseHeaders().includes("x-hidden") && x.getResponseHeader("x-hidden") === null)
                      document.title = x.getResponseHeader("x-visible") + "/" + x.responseText;
                  };
                  x.open("GET", "https://other.example.test/dir/public.txt");
                  x.setRequestHeader("Range", "bytes=0-4");
                  x.send();
                </script>
                """,
            url: document
        )
        try await page.prepare(session: session, networkLog: log)
        try await drain(page, until: "ok/value")
        let records = log.snapshot.filter { $0.kind == .fetch }
        #expect(records.count == 1)
        #expect(records.first?.state == .finished)
        #expect(records.first?.decodedSize == 5)
        #expect(records.first?.requestHeaders["range"] == ["bytes=0-4"])
    }

    @Test func preflightPermissionsFollowTheOutermostSiteAcrossFrames() async throws {
        let parent = URL(string: "https://frame.example.test/")!
        for top in ["https://first.test/", "https://other.first.test/", "https://second.test/"] {
            let page = Page(
                html: """
                    <script>
                    fetch("https://other.example.test/dir/update", {method:"PUT"})
                      .then(r => document.title = String(r.status));
                    </script>
                    """,
                url: document,
                scripting: true,
                navigationContext: .sameSite,
                inlineFrameContext: .init(ancestorURLs: [parent, URL(string: top)!], sandboxedOrigin: false)
            )
            try await page.prepare(session: session)
            try await drain(page, until: "200")
        }
        let methods = WorkerTransport.requests.withLock { $0.map(\.httpMethod) }
        #expect(methods == ["OPTIONS", "PUT", "PUT", "OPTIONS", "PUT"])
    }

    /// Fetch §4.8 caches a preflight that only the upload listener caused, even without a method list.
    @Test func uploadListenersForceAPreflightForASafelistedCrossOriginBody() async throws {
        let page = try await load(
            """
            const send = (listen, body, url = "https://other.example.test/dir/public.txt") => new Promise(resolve => {
              const x = new XMLHttpRequest();
              if (listen) x.upload.onprogress = () => {};
              x.open("POST", url);
              x.onloadend = () => resolve(x.status);
              x.send(body);
            });
            (async () => {
              const values = [await send(false, "a"), await send(true, null)];
              for (const url of ["preserve", undefined, "https://other.example.test/dir/detail"])
                values.push(await send(true, "a", url));
              document.title = values.join("/");
            })();
            """
        )
        try await drain(page, until: "200/200/200/200/0")
        let requests = WorkerTransport.requests.withLock {
            $0.map { "\($0.httpMethod ?? "") \($0.url?.lastPathComponent ?? "")" }
        }
        #expect(
            requests == [
                "POST public.txt", "POST public.txt",
                "POST preserve", "OPTIONS public.txt", "POST public.txt",
                "POST public.txt",
                "OPTIONS detail",
            ]
        )
    }

    @Test func opaqueFetchAndXHRDoNotAssumeTheDocumentURLOrigin() async throws {
        let page = try await load(
            """
            const xhr = new Promise(resolve => {
              const x = new XMLHttpRequest();
              x.open("GET", "detail");
              x.setRequestHeader("X-Sample", "1");
              x.onloadend = () => resolve(x.status);
              x.send();
            });
            const result = r => r.status, failed = e => e.name;
            Promise.all([xhr, fetch("detail").then(result, failed),
              fetch("detail", {mode: "same-origin"}).then(result, failed),
              fetch("detail", {mode: "no-cors"}).then(result, failed)])
              .then(values => document.title = values.join("/"));
            """,
            policy: ["sandbox allow-scripts"]
        )
        try await drain(page, until: "0/TypeError/TypeError/TypeError")
        #expect(WorkerTransport.requests.withLock { $0.isEmpty })
    }

    @Test func preflightChecksMethodCaseBeforeSendingFetchAndXHR() async throws {
        let page = try await load(
            """
            const url = "https://other.example.test/dir/update";
            const x = new XMLHttpRequest();
            x.open("put", url);
            x.onload = async () => {
              const response = await fetch(url, {method: "custom"});
              try { await fetch(url, {method: "CUSTOM"}); }
              catch (error) { document.title = [x.status, response.status, error.name].join("/"); }
            };
            x.send("data");
            """
        )
        try await drain(page, until: "200/200/TypeError")
        let requests = WorkerTransport.requests.withLock { $0 }
        #expect(requests.map(\.httpMethod) == ["OPTIONS", "PUT", "custom", "OPTIONS"])
        #expect(requests.first?.value(forHTTPHeaderField: "Access-Control-Request-Method") == "PUT")
        #expect(requests.first?.value(forHTTPHeaderField: "Access-Control-Request-Headers") == nil)
        #expect(requests.last?.value(forHTTPHeaderField: "Access-Control-Request-Method") == "CUSTOM")
        #expect(
            requests.allSatisfy { $0.value(forHTTPHeaderField: "Referer") == "https://scripts.example.test/" }
        )
    }

    @Test func requestStateAndUnsupportedModesRejectBeforeNetworking() async throws {
        let page = try await load(
            """
            const x = new XMLHttpRequest(), errors = [];
            for (const run of [() => x.send(), () => x.open("GET", "detail", false),
                () => x.open("POST", "detail", true, "user"),
                () => x.open("TRACE", "detail"),
                () => x.open("G ET", "detail"), () => x.open("GET", "https://[")]) {
              try { run(); } catch (e) { errors.push(e.name); }
            }
            x.open("POST", "detail");
            x.onloadstart = () => {
              try { x.send(); } catch (e) { errors.push(e.name); }
              x.abort();
            };
            x.send("cancelled");
            document.title = errors.join("/") + "/" + x.readyState;
            """
        )
        defer { page.close() }
        #expect(
            page.title
                == "InvalidStateError/InvalidAccessError/NotSupportedError/"
                + "SecurityError/SyntaxError/SyntaxError/InvalidStateError/0"
        )
        #expect(WorkerTransport.requests.withLock { $0.isEmpty })
    }

    @Test func requestFollowsAQueueOfFetchesAsynchronously() async throws {
        let page = try await load(
            """
            for (let i = 0; i < 40; ++i) fetch("detail");
            const x = new XMLHttpRequest();
            x.open("GET", "empty");
            x.onload = () => document.title += "/loaded";
            x.send();
            document.title = "sent";
            """
        )
        try await drain(page, until: "sent/loaded")
        #expect(WorkerTransport.requests.withLock { $0.contains { $0.url?.path == "/dir/empty" } })
    }

    @Test(arguments: [false, true], ["text", "blob", "clone"])
    func ordinaryBodyReadRejectsAfterHeaders(aborted: Bool, method: String) async throws {
        let page = try await load(
            """
            const controller = new AbortController(), reason = {};
            fetch(new Request("held.wasm", {signal: controller.signal})).then(r => {
              const body = \(method == "clone" ? "r.clone()" : "r");
              const read = body.\(method == "clone" ? "text" : method)();
              document.title = body.bodyUsed ? "reading" : "unused";
              return read;
            }).then(() => document.title = "unexpected", e => document.title = e === reason ? "aborted" : e.name);
            """
        )
        defer { page.close() }
        try await waitForTitle(page, "reading")
        let stream = try #require(WorkerTransport.held.withLock { $0?.transport })
        defer { WorkerTransport.held.withLock { $0 = nil } }
        if aborted {
            _ = try await page.evaluateConsole("controller.abort(reason)", in: page.console, session: session)
            try await waitForTitle(page, "aborted")
            try await waitForCancellation()
        } else {
            stream.client?.urlProtocol(stream, didFailWithError: URLError(.networkConnectionLost))
            try await waitForTitle(page, "TypeError")
        }
    }

    @Test func invalidModulesDoNotPreventFurtherFetches() async throws {
        let page = try await load(
            """
            const read = () => WebAssembly.compileStreaming(fetch("large.wasm")).catch(e => e.name);
            Promise.all([read(), read()]).then(errors =>
              fetch("empty").then(r => document.title = errors.join("/") + "/" + r.status)
            );
            """
        )
        try await drain(page, until: "CompileError/CompileError/200")
        #expect(WorkerTransport.requests.withLock { $0.contains { $0.url?.path == "/dir/empty" } })
    }

    @Test func fetchesQueuedBehindOpenResponsesRunAfterAbort() async throws {
        let page = try await load(
            """
            const controller = new AbortController();
            for (let i = 0; i < 32; i++) {
              fetch("open", {signal: controller.signal}).then(() => controller.abort(), () => {});
            }
            fetch("empty").then(r => document.title = String(r.status));
            """
        )
        try await drain(page, until: "200")
    }

    @Test func nativeBodyReadsUseOriginalMetadataAndConsumeTheScriptBody() async throws {
        let page = try await load(
            """
            fetch("detail").then(response => {
              response.headers.get = () => "overridden";
              Object.defineProperty(response, "status", { value: 200 });
              readBody(response);
              return response.text().catch(e => { document.title = e.name + "/" + response.bodyUsed; });
            });
            """
        )
        let bridge = try #require(page.scripts)
        bridge.context.setHostFunction("readBody") { [weak bridge] args in
            let state = try ScriptResponse.require(args[0])
            #expect(state.status == 404 && !state.ok)
            #expect(state.type == "basic")
            #expect(state.contentType == "text/plain; charset=utf-8")
            try state.consume { result in
                #expect(try result.get() == Data("missing".utf8))
                _ = try bridge?.context.evaluate("document.title += '/read'")
            }
            return .undefined
        }
        try await drain(page, until: "TypeError/true/read")
    }

    @Test func workerTimersCheckpointMicrotasksAndRespectCancellation() async throws {
        let page = try await load(
            """
            const worker = new Worker('timers.js');
            worker.onmessage = e => document.title = e.data;
            worker.onerror = () => document.title = 'failed';
            """
        )
        try await drain(page, until: "first/job/tick/tick")
    }

    @Test(arguments: [
        "pending.js", "wait.js", "wait-module.js", "wait-dynamic.js", "wait-fetch.js", "wait-xhr.js",
        "burst.js",
        "parent.js",
    ])
    func ownerShutdownCancelsNetworkRequests(_ entry: String) async throws {
        let page = try await load(
            """
            const worker = new Worker('\(entry)', {type:'\(entry == "wait-module.js" ? "module" : "classic")'});
            worker.onmessage = e => document.title = e.data;
            setTimeout(() => worker.postMessage(null), 0);
            """
        )
        try await waitUntil { WorkerTransport.requests.withLock { $0.last?.url?.path } == "/dir/pending.js" }
        if entry == "burst.js" {
            let workers = try #require(page.scripts?.workers)
            try await waitUntil { workers.hasBlockedWorker }
            #expect(workers.hasBlockedWorker)
        } else if entry == "wait-dynamic.js" || entry == "wait-fetch.js" || entry == "wait-xhr.js" {
            try await waitForResult(on: page, session: session) { $0.title == "responsive" }
            #expect(page.title == "responsive")
        }
        page.close()
        try await waitForCancellation()
    }
}

private final class WorkerTransport: URLProtocol, @unchecked Sendable {
    // Once published, only the test drives further protocol callbacks.
    struct Held: @unchecked Sendable { let transport: WorkerTransport }
    static let held = Mutex<Held?>(nil)
    static let streamChecks = """
        let log = "";
        const report = value => {
          log += value;
          if (typeof document === "undefined") postMessage(log);
          else document.title = log;
        };
        fetch("held.wasm").then(response => {
          const job = WebAssembly.instantiateStreaming(response, {
            get e() { report("/import"); return {f: n => n * 2}; }
          });
          setTimeout(() => report(response.bodyUsed ? "reading" : "unread"), 0);
          return job;
        }).then(pair => report("/" + pair.instance.exports.g(4)), e => report(e.name));
        """
    private static func reporting(_ checks: String) -> String {
        """
        async function check() {
          \(checks)
        }
        const report = result => typeof document === "undefined" ? postMessage(result) : document.title = result;
        check().then(report, e => report(String(e)));
        """
    }

    static let xhrChecks = reporting(
        """
          const x = new XMLHttpRequest();
          const read = (path, type) => new Promise((resolve, reject) => {
            x.open("GET", path);
            x.responseType = type;
            if (typeof document === "undefined") {
              x.responseType = "document";
              if ("responseXML" in x || x.responseType !== type) reject("worker document");
            }
            x.onerror = () => reject("network");
            x.onload = event => resolve(event);
            x.send();
          });
          const pending = read("binary", "arraybuffer");
          if (x.response !== null) return "early bytes";
          const e = await pending;
          const bytes = new Uint8Array(x.response);
          if (!(e instanceof ProgressEvent) || e.target !== x || e.loaded !== 2 ||
              !(x.response instanceof ArrayBuffer) || x.response !== x.response ||
              bytes.length !== 2 || bytes[0] !== 128 || bytes[1] !== 0) return "bytes";
          try { x.responseText; return "read text"; }
          catch (e) { if (e.name !== "InvalidStateError") throw e; }
          await read("binary", "blob");
          if (x.response.type !== "application/octet-stream" || x.response.size !== 2 ||
              x.response !== x.response) return "blob";
          await read("detail", "json");
          if (x.response !== null || x.status !== 404) return "invalid json";
          await read("leave", "text");
          if (!x.responseURL.endsWith("/dir/public.txt") || x.response !== "value" ||
              x.getResponseHeader("X-Hidden") !== null || x.getResponseHeader("X-Visible") !== "ok")
            return "redirect";
          if (x.upload !== x.upload || Object.getPrototypeOf(x.upload) !== XMLHttpRequestUpload.prototype ||
              Object.getPrototypeOf(XMLHttpRequestUpload) !== XMLHttpRequestEventTarget ||
              !Object.hasOwn(XMLHttpRequest.prototype, "upload") ||
              !Object.hasOwn(XMLHttpRequestEventTarget.prototype, "onprogress")) return "upload interface";
          try { new XMLHttpRequestUpload(); return "upload constructor"; }
          catch (e) { if (!(e instanceof TypeError)) throw e; }
          const abortUpload = reopen => {
            const x = new XMLHttpRequest(), seen = [];
            for (const type of ["loadstart", "abort", "loadend"]) x.upload["on" + type] = e => seen.push(e.type);
            x.onloadstart = () => x.abort();
            x.onreadystatechange = () => { if (reopen && x.readyState === 4) x.open("GET", "detail"); };
            x.open("POST", "detail");
            x.send("a");
            return seen.join();
          };
          if (abortUpload(false) !== "abort,loadend" || abortUpload(true) !== "") return "upload abort";
          return "passed";
        """
    )

    static let headerChecks = reporting(
        """
          const headers = new Headers([["Z", "last"], ["a", "1"], ["A", "2"],
            ["Set-Cookie", "b=2"], ["set-cookie", "a=1"]]);
          const marker = {};
          const custom = new Headers();
          custom[Symbol.iterator] = function*() { yield ["short"]; throw marker; };
          for (const make of [
            () => new Headers(custom),
            () => new Request("detail", {headers: [["short"]], get method() { throw marker; }}),
            () => new Response(null, {headers: [["a", "b", "c"]], get status() { throw marker; }})
          ]) {
            try { make(); return "missing error"; }
            catch (error) { if (error !== marker) return "conversion order"; }
          }
          const copy = new Headers(headers);
          if ([...copy.keys()].join() !== "a,set-cookie,set-cookie,z" ||
              copy.getSetCookie().join() !== "b=2,a=1") return "order";
          for (const list of [new Request("detail", {headers}).headers, new Response(null, {headers}).headers]) {
            const seen = [];
            list.forEach(function(value, name, owner) {
              if (this !== seen || owner !== list) throw new Error("receiver");
              this.push(name + "=" + value);
              if (name === "a") {
                owner.set("B", "added");
                owner.delete("z");
                owner.append("Set-Cookie", "c=3");
              }
            }, seen);
            if (seen.join("/") !== "a=1, 2/b=added" || list.getSetCookie().length) return "mutation";
          }
          return "passed";
        """
    )

    static let noCORSChecks = reporting(
        """
          const remote = "https://other.example.test/dir/";
          const options = {mode: "no-cors"};
          const local = await fetch("detail", options);
          if (local.type !== "basic" || local.status !== 404 || await local.text() !== "missing") return "local";
          const head = await fetch(remote + "detail", {...options, method: "HEAD", headers: {"X-Test":"test"}});
          const post = await fetch(remote + "detail", {...options, method: "POST", body:"text", referrerPolicy:"no-referrer"});
          const roundTrip = await fetch(remote + "return", options);
          for (const response of [head, post, post.clone(), roundTrip, await fetch("leave", options)]) {
            if (response.type !== "opaque" || response.status !== 0 || response.ok || response.statusText ||
                response.url || response.redirected || [...response.headers].length || response.body !== null ||
                await response.text() !== "" || response.bodyUsed) return "exposed";
          }
          for (const [url, init] of [[remote + "detail", {}], [remote + "private", options],
                                     ["http://other.example.test/dir/detail", options]]) {
            try { await fetch(url, init); return "policy"; } catch (e) { if (!(e instanceof TypeError)) throw e; }
          }
          return "passed";
        """
    )

    static let requestChecks = reporting(
        """
          const controller = new AbortController(), fallback = new AbortController();
          const signal = AbortSignal.any([fallback.signal, controller.signal]);
          const original = new Request("./a/../detail", {method: "get", signal,
            headers: {"X-Value": "old", Cookie: "private"}});
          if (!(original instanceof Request) || original.method !== "GET" ||
              original.url !== "https://scripts.example.test/dir/detail" || original.mode !== "cors" ||
              original.credentials !== "same-origin" || original.body !== null || original.bodyUsed ||
              original.headers.has("cookie") || original.headers !== original.headers) return "metadata";
          const copy = original.clone();
          copy.headers.append("X-Value", "copy");
          if (original.headers.get("x-value") !== "old" || copy.headers.get("x-value") !== "old, copy" ||
              copy.signal === original.signal || !(copy.signal instanceof AbortSignal)) return "clone";
          const token = {};
          const cancelled = fetch(copy).catch(e => e);
          controller.abort(token);
          fallback.abort("late");
          if (await cancelled !== token || original.signal.reason !== token || copy.signal.reason !== token ||
              await fetch(original).catch(e => e) !== token) return "abort";
          const response = await fetch(copy, {signal: null, headers: {"X-Value": "new"},
            credentials: "omit", referrerPolicy: "no-referrer"});
          if (await response.text() !== "missing") return "read";
          const bytes = new Uint8Array([65]);
          const post = new Request("detail", {body: bytes, referrerPolicy: "no-referrer",
            get method() { bytes[0] = 66; return "post"; }});
          bytes[0] = 67;
          const clone = post.clone(), moved = new Request(post, {cache: "default"});
          if (clone.referrerPolicy !== "no-referrer" || moved.referrerPolicy !== "") return "policy";
          if (!post.bodyUsed || moved.bodyUsed || await moved.text() !== "B" || !moved.bodyUsed ||
              await moved.bytes().catch(e => e.name) !== "TypeError") return "body";
          const reader = clone.body.getReader();
          if (clone.bodyUsed || await clone.text().catch(e => e.name) !== "TypeError" ||
              (await reader.read()).value[0] !== 66 || !clone.bodyUsed) return "stream";
          return "passed";
        """
    )

    static let constructorChecks = reporting(
        """
          const r = new Response("hé", {status: 201, statusText: "Created", headers: [
            ["X-Test", " one "], ["x-test", "two"], ["Set-Cookie", "a=b"]
          ]});
          if (r.status !== 201 || r.statusText !== "Created" || !r.ok || r.type !== "default" ||
              r.url !== "" || r.redirected || r.bodyUsed) return "metadata";
          if (r.headers !== r.headers || r.headers.has("set-cookie") || r.headers.get("X-TEST") !== "one, two" ||
              r.headers.get("content-type") !== "text/plain;charset=UTF-8") return "headers";
          if (await r.text() !== "hé" || !r.bodyUsed || await r.text().catch(e => e.name) !== "TypeError") return "text";
          const bytes = new Uint8Array([88,65,66,89]);
          const view = new Response(new DataView(bytes.buffer, 1, 2));
          const copy = new Response(bytes.buffer, {headers: {"Content-Type":"text/plain"}});
          bytes[1] = 0;
          if (view.headers.has("content-type") || await view.text() !== "AB" || await copy.text() !== "XABY") return "copy";
          for (const empty of [new Response(), new Response(null, {status: 204})]) {
            if (await empty.text() !== "" || (await empty.arrayBuffer()).byteLength || empty.bodyUsed) return "null";
          }
          const emptyBytes = new Response(new Uint8Array([]));
          await emptyBytes.text();
          if (!emptyBytes.bodyUsed) return "empty";
          const detached = new Response(bytes, {
            get status() { structuredClone(bytes.buffer, {transfer: [bytes.buffer]}); return 200; }
          });
          if ((await detached.bytes()).length !== 0 || !detached.bodyUsed) return "detached";
          const network = await fetch("detail");
          try { network.headers.delete("content-type"); return "immutable"; }
          catch (e) { if (!(e instanceof TypeError)) return "guard"; }
          const h = new Response(null, {headers: network.headers}).headers;
          if (!h.has("content-type")) return "copy headers";
          h.delete("content-type");
          h.set("x", "a");
          h.append("x", "b");
          h.set("set-cookie2", "a=b");
          if (h.get("x") !== "a, b" || h.has("set-cookie2") || !network.headers.has("content-type")) return "edit";
          const query = new Response(new URLSearchParams({q: "a b"}));
          if (query.headers.get("Content-Type") !== "application/x-www-form-urlencoded;charset=UTF-8") return "form type";
          return await query.text() === "q=a+b" ? "passed" : "query";
        """
    )

    static let wasmChecks = reporting(
        """
          const W = WebAssembly, type = e => e instanceof TypeError;
          const response = await fetch("callback.wasm");
          response.arrayBuffer = () => { throw 1; };
          response.headers.get = () => "text/plain";
          if (await W.instantiateStreaming(response, null).catch(type) !== true || response.bodyUsed) return "imports";
          const pending = W.compileStreaming(response);
          if (response.bodyUsed || !(await pending instanceof W.Module) || !response.bodyUsed) return "compile";
          if (await response.text().catch(type) !== true) return "second read";
          const local = new Response(new Uint8Array([0,97,115,109,1,0,0,0]));
          local.headers.set("Content-Type", "application/wasm");
          if (!(await W.compileStreaming(local) instanceof W.Module) || !local.bodyUsed) return "local";
          const imports = {e: {f: n => n * 2}};
          const pair = await W.instantiateStreaming(fetch("https://other.example.test/dir/callback.wasm"), imports);
          if (!(pair.module instanceof W.Module) || !(pair.instance instanceof W.Instance) ||
              pair.instance.exports.g(4) !== 9) return "instantiate";
          for (const path of ["wrong.js", "untyped", "parameters", "semicolon", "unavailable"]) {
            const r = await fetch(path);
            r.headers.get = () => "application/wasm";
            Object.defineProperty(r, "ok", {value: true});
            if (await W.compileStreaming(r).catch(type) !== true || r.bodyUsed) return path;
          }
          const used = await fetch("callback.wasm");
          await used.arrayBuffer();
          if (await W.instantiateStreaming(used, imports).catch(type) !== true) return "used";
          const invalid = await fetch("invalid.wasm"), token = {};
          const throwing = {get e() { throw token; }};
          const bad = await W.instantiateStreaming(invalid, throwing).catch(e => e);
          if (!(bad instanceof W.CompileError) || !invalid.bodyUsed) return "bytes";
          const reason = await W.instantiateStreaming(fetch("callback.wasm"), throwing).catch(e => e);
          if (reason !== token) return "getter";
          const link = await W.instantiateStreaming(fetch("callback.wasm"), {e: {f: 2}}).catch(e => e);
          if (!(link instanceof W.LinkError)) return "link";
          const trap = await W.instantiateStreaming(fetch("trap.wasm")).catch(e => e);
          return trap instanceof W.RuntimeError ? "passed" : "start";
        """
    )

    static let cloneChecks = reporting(
        """
          const fails = f => { try { f(); } catch(e) { return e instanceof TypeError; } };
          const bytes = new Uint8Array([0, 128, 255]);
          const stream = new ReadableStream({start(c) { c.enqueue(bytes); c.close(); }});
          const response = new Response(stream, {status: 202, statusText: "Pending"});
          if (response.body !== stream) return "identity";
          for (const value of [response, new Request("upload", {method: "POST", body: bytes})]) {
            const prior = value.body, lock = prior.getReader();
            if (!fails(() => value.clone()) || value.bodyUsed) return "locked";
            lock.releaseLock();
            const clone = value.clone();
            if (!prior.locked || value.body === prior || clone.body === value.body ||
                value.bodyUsed || clone.bodyUsed) return "tee";
            clone.headers.set("Content-Type", "Text/Custom");
            if (value.headers.has("content-type")) return "headers";
            const reader = value.body.getReader(), chunk = (await reader.read()).value;
            chunk[0] = 42;
            reader.releaseLock();
            if (!value.bodyUsed || !fails(() => value.clone())) return "disturbed";
            const blob = await clone.blob();
            if (blob.type !== "text/custom" || [...await blob.bytes()].join() !== "0,128,255") return "bytes";
            if (clone instanceof Response && (clone.status !== 202 || clone.statusText !== "Pending")) return "status";
          }
          const empty = new Response("").clone(), none = new Response().clone();
          if (none.body !== null || await none.text() || none.bodyUsed ||
              !(empty.body instanceof ReadableStream) || await empty.text() || !empty.bodyUsed) return "empty";
          return "passed";
        """
    )

    static let blobChecks = reporting(
        #"""
          const original = Blob, bytes = new Uint8Array([0, 255, 195]);
          const request = new Request("upload", {method: "POST", body: bytes});
          const response = new Response(new Blob([bytes], {type: "text/plain"}));
          bytes.fill(0);
          const locked = request.body.getReader();
          const rejected = e => e instanceof TypeError;
          if (await request.blob().catch(rejected) !== true || request.bodyUsed) return "locked";
          locked.releaseLock();
          self.Blob = null;
          for (const body of [request, response]) {
            body.headers.set("Content-Type", 'Text/Plain; charset=UTF-8, text/plain; X="A,B"; x=C, */*, broken');
            Object.defineProperty(body, "headers", {get() { throw "shadow"; }});
            const blob = await body.blob();
            if (!(blob instanceof original) || blob.type !== 'text/plain;x="A,B";charset=UTF-8' ||
                [...await blob.bytes()].join() !== "0,255,195") return "bytes or type";
            if (!body.bodyUsed || await body.blob().catch(rejected) !== true) return "disturbed";
          }
          const none = new Request("unused", {headers: {"Content-Type": "Text/X"}});
          const empty = new Response("", {headers: {"Content-Type": "invalid"}});
          if ((await none.blob()).type !== "text/x" || (await none.blob()).size || none.bodyUsed) return "null";
          const blank = await empty.blob();
          if (blank.type || blank.size || !empty.bodyUsed) return "empty";
          if (await Response.prototype.blob.call({}).catch(rejected) !== true) return "brand";
          const remote = await fetch("binary");
          const read = remote.blob();
          if (!remote.bodyUsed || await remote.text().catch(rejected) !== true) return "pending";
          const result = await read;
          return result.type === "application/octet-stream" && [...await result.bytes()].join() === "128,0" ? "passed" : "network";
        """#
    )

    static let bodyChecks = reporting(
        """
          const empty = await fetch("empty"), data = await fetch("/api/data"), none = await fetch("none");
          if (await empty.text() !== "" || !empty.bodyUsed) return "empty";
          const rejected = error => error instanceof TypeError;
          if (await empty.arrayBuffer().catch(rejected) !== true) return "second read";
          const read = empty.json.call(data), retry = data.text().catch(rejected);
          if (!data.bodyUsed || (await read).number !== 7 || await retry !== true) return "borrow";
          if (await none.text() !== "" || (await none.arrayBuffer()).byteLength !== 0 || none.bodyUsed) return "null";
          const head = await fetch("detail", {method: "HEAD"});
          if (head.status !== 404 || await head.text() !== "" || head.bodyUsed ||
              (await head.arrayBuffer()).byteLength !== 0 || head.bodyUsed) return "head";
          const fake = Object.create(Response.prototype);
          if (await Response.prototype.text.call(fake).catch(rejected) !== true) return "forged";
          const get = Object.getOwnPropertyDescriptor(Response.prototype, "status").get;
          if (get.call(none) !== 204) return "status";
          try { get.call(fake); } catch (e) { if (e instanceof TypeError) return "passed"; }
          return "forged status";
        """
    )

    static let requests = Mutex<[URLRequest]>([])
    static let cancelled = Mutex(false)
    static func session() -> BrowserSession {
        held.withLock { $0 = nil }
        requests.withLock { $0.removeAll() }
        cancelled.withLock { $0 = false }
        return BrowserSession(configuration: .mocked(by: WorkerTransport.self))
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {
        if ["/dir/pending.js", "/dir/held.wasm", "/dir/held.txt"].contains(request.url?.path ?? "") {
            Self.cancelled.withLock { $0 = true }
        }
    }

    override func startLoading() {
        let url = request.url!
        Self.requests.withLock { $0.append(request) }
        var status = 200
        var headers = ["Content-Type": "text/javascript"]
        var body = ""
        var binary: Data?
        switch url.path {
        case "/dir/listener.js":
            body = """
                self.onerror = (...args) => postMessage([...args.slice(0, 4), args[4] === null].join());
                importScripts("https://other.example.test/handler.js");
                """
        case "/handler.js": body = "self.onmessage = () => { throw new Error('private'); }"
        case "/dir/stream.js": body = Self.streamChecks
        case "/dir/open": body = "a"
        case "/dir/held.wasm":
            headers["Content-Type"] = "application/wasm"
            binary = Data(ScriptWebAssemblyTests.callbackBytes)
        case "/dir/large.wasm":
            headers["Content-Type"] = "application/wasm"
            binary = Data(repeating: 0, count: 16 * 1024 * 1024)
        case "/dir/response.js": body = Self.constructorChecks
        case "/dir/headers.js": body = Self.headerChecks
        case "/dir/xhr.js": body = Self.xhrChecks
        case "/dir/xhr-redirect.js":
            status = 302
            headers["Location"] = "/api/xhr.js"
        case "/api/xhr.js":
            headers["Content-Security-Policy"] = "connect-src 'self'"
            body = Self.reporting(
                """
                  const x = new XMLHttpRequest();
                  x.open("GET", "data");
                  x.responseType = "json";
                  await new Promise(resolve => { x.onloadend = resolve; x.send(); });
                  if (x.response.number !== 7 || x.response !== x.response) return "json";
                  x.open("GET", "../dir/leave");
                  const event = await new Promise(resolve => { x.onerror = x.onload = resolve; x.send(); });
                  return event.type === "error" && !x.status && !x.responseURL && x.response === null
                    ? "passed" : "policy";
                """
            )
        case "/dir/xhr-cancel.js":
            body = """
                onmessage = ({data}) => {
                  const x = new XMLHttpRequest(), events = [];
                  x.open("GET", "held.txt");
                  x.onprogress = () => {
                    if (data === "abort") x.abort();
                    if (data === "timeout") x.timeout = 50;
                    if (data === "close") { postMessage("closing"); close(); }
                  };
                  x.onabort = x.ontimeout = e => events.push(e.type, x.readyState, x.status, x.response);
                  x.onloadend = e => { events.push(e.type); postMessage(events.join("/")); };
                  x.send();
                };
                """
        case "/dir/wait-xhr.js":
            body = """
                const x = new XMLHttpRequest();
                x.open("GET", "pending.js");
                x.send();
                onmessage = () => postMessage("responsive");
                """
        case "/dir/request.js": body = Self.requestChecks
        case "/dir/requests.js": body = "importScripts('empty'); fetch('open').then(() => postMessage(1))"
        case "/dir/wasm.js": body = Self.wasmChecks
        case "/dir/callback.wasm", "/dir/unavailable":
            headers["Content-Type"] = " \tApplication/WASM\t "
            headers["Access-Control-Allow-Origin"] = "*"
            if url.path == "/dir/unavailable" { status = 503 }
            binary = Data(ScriptWebAssemblyTests.callbackBytes)
        case "/dir/invalid.wasm": headers["Content-Type"] = "application/wasm"
        case "/dir/trap.wasm":
            headers["Content-Type"] = "application/wasm"
            // The start function executes unreachable.
            binary = Data([
                0, 97, 115, 109, 1, 0, 0, 0, 1, 4, 1, 96, 0, 0, 3, 2, 1, 0, 8, 1, 0, 10, 5, 1, 3, 0, 0, 11,
            ])
        case "/dir/untyped": headers = [:]
        case "/dir/parameters": headers["Content-Type"] = "application/wasm; charset=utf-8"
        case "/dir/semicolon": headers["Content-Type"] = "application/wasm;"
        case "/dir/bodies.js": body = Self.bodyChecks
        case "/dir/blobs.js": body = Self.blobChecks
        case "/dir/clones.js": body = Self.cloneChecks
        case "/dir/binary":
            headers["Content-Type"] = "Application/Octet-Stream"
            binary = Data([128, 0])
        case "/dir/empty": break
        case "/dir/opaque.js": body = Self.noCORSChecks
        case "/dir/return":
            status = 302
            headers["Location"] = "https://scripts.example.test/dir/detail"
        case "/dir/private":
            headers["Cross-Origin-Resource-Policy"] = "same-origin"
        case "/dir/leave", "/dir/preserve":
            status = url.path == "/dir/leave" ? 302 : 307
            headers["Location"] = "https://other.example.test/dir/public.txt"
        case "/dir/update":
            headers = ["Access-Control-Allow-Origin": "*", "Access-Control-Allow-Methods": "PUT, custom"]
        case "/dir/public.txt":
            headers = [
                "Access-Control-Allow-Origin": "*", "Access-Control-Expose-Headers": "X-Visible",
                "X-Visible": "ok", "X-Hidden": "private",
            ]
            body = "value"
        case "/dir/held.txt":
            headers = [
                "Content-Type": "text/plain", "Content-Length": "7", "X-Content-Type-Options": "nosniff",
                "X-Value": "ok", "Set-Cookie": "key=value",
            ]
            body = "mis"
        case "/dir/none": status = 204
        case "/dir/detail":
            status = 404
            headers["Content-Type"] = "text/plain; charset=utf-8"
            if request.httpMethod == "HEAD" {
                headers["Content-Length"] = "22000000"
            } else {
                body = "missing"
            }
        case "/dir/fetch.js":
            status = 302
            headers["Location"] = "/api/main.js"
        case "/api/main.js":
            headers["Content-Security-Policy"] = "connect-src 'self'"
            body = """
                Promise.all([
                  fetch('data').then(r => r instanceof Response && r.ok ? r.json() : null),
                  fetch('https://other.example.test/blocked').catch(e => e.name),
                  fetch('./bytes', {credentials:'omit', referrerPolicy:'no-referrer'}).then(r => r.arrayBuffer())
                ]).then(values => postMessage([
                  origin, self.location.pathname, location instanceof WorkerLocation,
                  typeof document, typeof window, values[0].number, values[1], values[2].byteLength
                ].join('|')));
                """
        case "/api/data": body = #"{"number":7}"#
        case "/api/bytes": body = "text"
        case "/dir/timers.js":
            body = """
                const log = [];
                clearInterval(setTimeout(() => log.push('cancelled'), 0));
                setTimeout(function(word) {
                  if (this === self) log.push(word);
                  queueMicrotask(() => log.push('job'));
                }, 0, 'first');
                const id = setInterval(() => {
                  log.push('tick');
                  if (log.length >= 4) {
                    clearTimeout(id);
                    setTimeout(() => postMessage(log.join('/')), 5);
                  }
                }, 1);
                """
        case "/dir/burst.js":
            body = """
                fetch('pending.js');
                setTimeout(() => {
                  for (let i = 0; i < 200; ++i) postMessage(i);
                }, 0);
                """
        case "/dir/wait-fetch.js":
            body = "fetch('pending.js'); onmessage = () => setTimeout(() => postMessage('responsive'), 0)"
        case "/dir/reject-entry.js":
            body = "await Promise.reject(new Error('failure'))"
        case "/dir/values.js":
            body = """
                import first from './value' with { type: 'json' };
                const options = { with: { type: 'json' } };
                Promise.all([import('./value', options), import('./second', options)])
                  .then(([a, b]) => postMessage((first.n + b.default) + '/' + (a.default === first)));
                """
        case "/dir/value", "/dir/second":
            headers["Content-Type"] = "application/json"
            body = url.path == "/dir/value" ? #"{"n":3}"# : "4"
        case "/dir/dynamic.js":
            body = "import './redirect-importer.js'"
        case "/dir/redirect-importer.js":
            status = 302
            headers["Location"] = "/lib/importer.js"
        case "/lib/importer.js":
            body = """
                import * as values from './value.js';
                self.order = 'sync';
                Promise.all([import('./lazy.js'), import('./lazy.js'), import('./value.js')])
                  .then(all => postMessage([self.order, self.calls, all[0] === all[1], all[2] === values].join('/')));
                Promise.resolve().then(() => self.order += '/job');
                """
        case "/lib/lazy.js":
            body = "self.order += '/module'; self.calls = (self.calls || 0) + 1"
        case "/dir/errors.js":
            headers["Content-Security-Policy"] = "script-src 'self'"
            body = """
                self.token = {};
                const reason = url => import(url).catch(e => e.name);
                Promise.all([import('./reject.js').catch(e => e === self.token),
                             reason('./wrong.js'), reason('./missing.js'),
                             reason('https://other.example.test/hidden.js')])
                  .then(items => reason('./missing.js').then(() => postMessage(items.join('/'))));
                """
        case "/dir/reject.js": body = "throw self.token"
        case "/dir/wait-dynamic.js":
            body = "import('./pending.js'); onmessage = () => postMessage('responsive')"
        case "/dir/remote.js":
            body = "import 'https://other.example.test/dependency.js'; postMessage('loaded')"
        case "/dependency.js", "/nested.js":
            headers["Access-Control-Allow-Origin"] = "https://scripts.example.test"
            headers["Access-Control-Allow-Credentials"] = "true"
            headers["Referrer-Policy"] = "no-referrer"
            if url.path == "/dependency.js" { body = "import './nested.js'" }
        case "/dir/catch.js":
            headers["Content-Security-Policy"] = "script-src 'self'"
            body = """
                const token = {};
                onmessage = () => {
                  let result = '';
                  try { importScripts('throw.js', 'unused.js'); } catch(e) { if (e === token) result = 'same'; }
                  try { importScripts('wrong.js'); } catch(e) { result += '/' + e.name; }
                  try { importScripts('https://other.example.test/import.js'); } catch(e) { result += '/' + e.name; }
                  postMessage(result);
                }
                """
        case "/dir/throw.js": body = "throw token"
        case "/dir/pending.js": return
        case "/dir/wait.js": body = "importScripts('pending.js')"
        case "/dir/parent.js": body = "new Worker('wait.js')"
        case "/dir/wait-module.js": body = "import './pending.js'"
        case "/dir/start.js", "/dir/module.js":
            status = 302
            headers["Location"] = url.path == "/dir/start.js" ? "/lib/classic.js" : "/lib/main.js"
            headers["Referrer-Policy"] = "no-referrer"
        case "/lib/classic.js":
            headers["Referrer-Policy"] = "no-referrer"
            body =
                "let value = name; importScripts('one.js', 'two.js', 'one.js'); postMessage(value + self.location.pathname)"
        case "/lib/one.js": body = "value += '/one'"
        case "/lib/two.js": body = "value += '/two'"
        case "/lib/main.js":
            headers["Set-Cookie"] = "color=green; Path=/"
            body = """
                import './indirect.js'; import {url} from './value.js';
                console.log(import.meta.url);
                try { importScripts(); } catch(e) { postMessage(self.count + '/' + e.name + '/' + url) }
                """
        case "/lib/indirect.js": body = "import './value.js'"
        case "/lib/value.js": body = "self.count = (self.count || 0) + 1; export const url = import.meta.url"
        case "/dir/redirect.js":
            status = 302
            headers["Location"] = "https://other.example.test/start.js"
        case "/dir/wrong.js": headers["Content-Type"] = "text/plain"
        default: status = 404
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: binary ?? Data(body.utf8))
        if url.path == "/dir/open" { return }
        if url.path == "/dir/held.wasm" || url.path == "/dir/held.txt" {
            Self.held.withLock { $0 = Held(transport: self) }
            return
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}
