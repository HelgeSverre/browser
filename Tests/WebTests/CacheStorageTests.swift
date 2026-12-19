import Foundation
import Networking
import Synchronization
import Testing

@testable import Web

private final class CacheStubProtocol: URLProtocol, @unchecked Sendable {
    struct Stub: Sendable {
        let status: Int
        let headers: [String: String]
        let body: Data
    }

    private static let routes = Mutex<[String: Stub]>([:])

    static func register(_ url: String, status: Int = 200, headers: [String: String] = [:], body: String = "")
    {
        routes.withLock {
            $0[url] = Stub(status: status, headers: headers, body: Data(body.utf8))
        }
    }

    static func makeSession() -> BrowserSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CacheStubProtocol.self]
        return BrowserSession(configuration: configuration)
    }

    private static func key(for url: URL) -> String {
        String(url.absoluteString.prefix { $0 != "#" })
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let url = request.url else { return false }
        let lookup = key(for: url)
        return routes.withLock { $0[lookup] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
            let stub = Self.routes.withLock({ $0[Self.key(for: url)] }),
            let response = HTTPURLResponse(
                url: url,
                statusCode: stub.status,
                httpVersion: "HTTP/1.1",
                headerFields: stub.headers
            )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !stub.body.isEmpty {
            client?.urlProtocol(self, didLoad: stub.body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite struct CacheStorageTests {
    private static let jsHelpers = """
        function assert(cond, msg) {
          if (!cond) throw new Error("Assertion failed: " + msg);
        }
        function assertEq(actual, expected, msg) {
          if (actual !== expected) {
            throw new Error(msg + ": expected " + JSON.stringify(expected) + ", got " + JSON.stringify(actual));
          }
        }
        async function assertRejects(promise, expectedName, msg) {
          let rejected = false;
          let actualName = "";
          try {
            await promise;
          } catch (e) {
            rejected = true;
            actualName = e && e.name ? e.name : String(e);
          }
          if (!rejected) throw new Error(msg + ": expected rejection with " + expectedName);
          if (actualName !== expectedName) {
            throw new Error(msg + ": expected " + expectedName + ", got " + actualName);
          }
        }
        """

    private func runPage(
        _ script: String,
        url: URL,
        session: BrowserSession = BrowserSession(),
        maxTicks: Int = 50
    ) async throws -> String {
        let page = Page(
            html: """
                <title>pending</title>
                <script>
                  \(Self.jsHelpers)
                  (async () => {
                    \(script)
                  })().then(
                    () => { if (document.title === "pending") document.title = "ok"; },
                    e => { document.title = "err:" + (e && e.name ? e.name + ":" : "") + (e && e.message ? e.message : String(e)); }
                  );
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session)
        for _ in 0..<maxTicks {
            if page.title != "pending" { break }
            let ran = try await page.runDueTask(session: session)
            if ran == nil {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        #expect(page.diagnostics.isEmpty, Comment(rawValue: "diagnostics: \(page.diagnostics)"))
        return page.title
    }

    private func uniqueOrigin(prefix: String = "cache") -> URL {
        URL(string: "https://\(prefix)-\(UUID().uuidString.lowercased()).example.test/")!
    }

    // MARK: - Exposure, Constructors & Brand Checks

    @Test(arguments: [
        ("https://secure.example.test/", true),
        ("http://127.0.0.1:8080/", true),
        ("http://insecure.example.test/", false),
    ])
    func windowExposureMatchesSecureContext(address: String, secure: Bool) async throws {
        let result = try await runPage(
            """
            const hasCaches = "caches" in globalThis;
            const hasStorageIface = typeof CacheStorage === "function";
            const hasCacheIface = typeof Cache === "function";
            if (\(secure ? "true" : "false")) {
              assert(hasCaches && hasStorageIface && hasCacheIface, "exposed");
              assert(caches instanceof CacheStorage, "instanceof");
              assert(caches === caches, "stable getter");
              assert(caches === self.caches, "self.caches");
            } else {
              assert(!hasCaches && !hasStorageIface && !hasCacheIface, "hidden in insecure");
            }
            """,
            url: try #require(URL(string: address))
        )
        #expect(result == "ok", Comment(rawValue: result))
    }

    @Test func illegalConstructorsAndBrandChecks() async throws {
        let result = try await runPage(
            """
            let threwStorage = false;
            try { new CacheStorage(); } catch (e) { threwStorage = e.name === "TypeError"; }
            assert(threwStorage, "new CacheStorage()");

            let threwCache = false;
            try { new Cache(); } catch (e) { threwCache = e.name === "TypeError"; }
            assert(threwCache, "new Cache()");

            await assertRejects(CacheStorage.prototype.open.call({}, "v1"), "TypeError", "open brand");
            await assertRejects(CacheStorage.prototype.has.call({}, "v1"), "TypeError", "has brand");
            await assertRejects(CacheStorage.prototype.delete.call({}, "v1"), "TypeError", "delete brand");
            await assertRejects(CacheStorage.prototype.keys.call({}), "TypeError", "keys brand");
            await assertRejects(CacheStorage.prototype.match.call({}, "/a"), "TypeError", "match brand");

            await assertRejects(Cache.prototype.match.call({}, "/a"), "TypeError", "cache match brand");
            await assertRejects(Cache.prototype.matchAll.call({}), "TypeError", "cache matchAll brand");
            await assertRejects(Cache.prototype.add.call({}, "/a"), "TypeError", "cache add brand");
            await assertRejects(Cache.prototype.addAll.call({}, []), "TypeError", "cache addAll brand");
            await assertRejects(Cache.prototype.put.call({}, "/a", new Response("x")), "TypeError", "cache put brand");
            await assertRejects(Cache.prototype.delete.call({}, "/a"), "TypeError", "cache delete brand");
            await assertRejects(Cache.prototype.keys.call({}), "TypeError", "cache keys brand");

            assertEq(CacheStorage.prototype.open.length, 1, "open.length");
            assertEq(CacheStorage.prototype.keys.length, 0, "keys.length");
            assertEq(Cache.prototype.put.length, 2, "put.length");
            assertEq(Cache.prototype.matchAll.length, 0, "matchAll.length");
            """,
            url: uniqueOrigin()
        )
        #expect(result == "ok", Comment(rawValue: result))
    }

    // MARK: - CacheStorage Operations

    @Test func cacheStorageOpenHasDeleteKeysAndMatch() async throws {
        let result = try await runPage(
            """
            assertEq((await caches.keys()).length, 0, "initial keys");
            assertEq(await caches.has("first"), false, "has missing");
            assertEq(await caches.delete("first"), false, "delete missing");

            const c1 = await caches.open("first");
            const c2 = await caches.open("second");
            const c1Again = await caches.open("first");
            assert(c1 instanceof Cache, "Cache instanceof");
            assertEq(await caches.has("first"), true, "has first");
            assertEq((await caches.keys()).join(","), "first,second", "creation order");

            await caches.open("é");
            await caches.open("e\\u0301");
            assertEq((await caches.keys()).length, 4, "exact code unit cache names");

            await c1.put("/shared", new Response("from-first"));
            await c1Again.put("/only-first", new Response("only-1"));
            await c2.put("/shared", new Response("from-second"));
            await c2.put("/only-second", new Response("only-2"));

            const m1 = await caches.match("/shared");
            assertEq(await m1.text(), "from-first", "first match wins in creation order");

            const m2 = await caches.match("/shared", { cacheName: "second" });
            assertEq(await m2.text(), "from-second", "match with cacheName");

            assertEq(await caches.match("/shared", { cacheName: "nonexistent" }), undefined, "missing cacheName");
            assertEq(await (await caches.match("/only-second")).text(), "only-2", "fall through to second");
            assertEq(await caches.match("/absent"), undefined, "absent entry");

            assertEq(await caches.delete("first"), true, "delete existing");
            assertEq(await caches.has("first"), false, "deleted not in has");
            assertEq((await caches.keys()).join(","), "second,é,e\\u0301", "keys after delete");

            // Existing Cache handle retains its entries after deletion.
            assertEq(await (await c1.match("/only-first")).text(), "only-1", "retained handle");

            // Reopening creates a fresh empty cache at the end of keys().
            const c1New = await caches.open("first");
            assertEq(await c1New.match("/only-first"), undefined, "reopened cache is empty");
            assertEq((await caches.keys()).join(","), "second,é,e\\u0301,first", "reopened appended");
            """,
            url: uniqueOrigin()
        )
        #expect(result == "ok", Comment(rawValue: result))
    }

    // MARK: - Cache Operations

    @Test func cachePutMatchMatchAllDeleteKeysAndIndependentBodies() async throws {
        let result = try await runPage(
            """
            const cache = await caches.open("v1");
            const original = new Response("hello world", {
              status: 201,
              statusText: "Created",
              headers: { "Content-Type": "text/plain", "X-Custom": "abc" }
            });
            await cache.put("/greeting#frag", original);
            assertEq(original.bodyUsed, true, "put consumes response body");

            const r1 = await cache.match("/greeting");
            const r2 = await cache.match(new Request("/greeting#other"));
            assertEq(r1.status, 201, "status preserved");
            assertEq(r1.statusText, "Created", "statusText preserved");
            assertEq(r1.headers.get("x-custom"), "abc", "header preserved");
            assertEq(r1.bodyUsed, false, "r1 unused");
            assertEq(await r1.text(), "hello world", "r1 body");
            assertEq(r1.bodyUsed, true, "r1 now used");
            assertEq(r2.bodyUsed, false, "r2 independent of r1");
            assertEq(await r2.text(), "hello world", "r2 body");

            // Replace existing entry.
            await cache.put("/greeting", new Response("updated"));
            assertEq(await (await cache.match("/greeting")).text(), "updated", "replaced body");
            assertEq((await cache.matchAll("/greeting")).length, 1, "replaced not duplicated");

            // Non-ok status (e.g. 404) is permitted in put().
            await cache.put("/missing", new Response("not found", { status: 404 }));
            const r404 = await cache.match("/missing");
            assertEq(r404.status, 404, "404 stored");
            assertEq(await r404.text(), "not found", "404 body");

            // Null body (204) stays null.
            await cache.put("/empty", new Response(null, { status: 204 }));
            const r204 = await cache.match("/empty");
            assertEq(r204.status, 204, "204 status");
            assertEq(r204.body, null, "204 null body");

            const all = await cache.matchAll();
            assertEq(all.length, 3, "matchAll returns all entries");

            const keys = await cache.keys();
            assertEq(keys.length, 3, "keys returns all entries");
            assert(keys[0] instanceof Request, "keys returns Request instances");
            assert(keys[0].url.endsWith("/greeting"), "key URL resolved against base");

            assertEq(await cache.delete("/missing"), true, "delete removes match");
            assertEq(await cache.delete("/missing"), false, "second delete returns false");
            assertEq((await cache.keys()).length, 2, "keys updated after delete");
            """,
            url: uniqueOrigin()
        )
        #expect(result == "ok", Comment(rawValue: result))
    }

    @Test func cacheQueryOptionsAndVaryMatching() async throws {
        let result = try await runPage(
            """
            const cache = await caches.open("vary");
            await cache.put("/item?v=1", new Response("one"));
            await cache.put("/item?v=2", new Response("two"));

            assertEq(await cache.match("/item"), undefined, "exact query required by default");
            assertEq(await (await cache.match("/item?v=2")).text(), "two", "query match");
            assertEq(await (await cache.match("/item", { ignoreSearch: true })).text(), "one", "ignoreSearch first match");
            assertEq((await cache.matchAll("/item?v=9", { ignoreSearch: true })).length, 2, "matchAll ignoreSearch");

            const postReq = new Request("/item?v=1", { method: "POST", body: "data" });
            assertEq(await cache.match(postReq), undefined, "non-GET returns undefined by default");
            assertEq((await cache.matchAll(postReq)).length, 0, "non-GET matchAll empty");
            assertEq((await cache.keys(postReq)).length, 0, "non-GET keys empty");
            assertEq(await cache.delete(postReq), false, "non-GET delete false");
            assertEq(await caches.match(postReq), undefined, "caches.match non-GET undefined");

            assertEq(await (await cache.match(postReq, { ignoreMethod: true })).text(), "one", "ignoreMethod");
            assertEq(await (await caches.match(postReq, { ignoreMethod: true })).text(), "one", "caches.match ignoreMethod");

            // Vary matching (case-insensitive header name, absent vs empty).
            await cache.put(
              new Request("/lang", { headers: { "Accept-Language": "en" } }),
              new Response("hello", { headers: { "Vary": "accept-language" } })
            );
            await cache.put(
              new Request("/lang", { headers: { "Accept-Language": "fr" } }),
              new Response("bonjour", { headers: { "Vary": "Accept-Language" } })
            );
            await cache.put(
              new Request("/lang", { headers: { "Accept-Language": "" } }),
              new Response("empty", { headers: { "Vary": "Accept-Language" } })
            );

            assertEq(await cache.match(new Request("/lang")), undefined, "absent != empty");
            assertEq(await (await cache.match(new Request("/lang", { headers: { "Accept-Language": "" } }))).text(), "empty", "empty match");
            assertEq(await (await cache.match(new Request("/lang", { headers: { "Accept-Language": "en" } }))).text(), "hello", "en match");
            assertEq(await (await cache.match(new Request("/lang", { headers: { "Accept-Language": "fr" } }))).text(), "bonjour", "fr match");
            assertEq(await cache.match(new Request("/lang", { headers: { "Accept-Language": "de" } })), undefined, "de miss");
            assertEq(await (await cache.match(new Request("/lang", { headers: { "Accept-Language": "de" } }), { ignoreVary: true })).text(), "hello", "ignoreVary");
            assertEq((await cache.matchAll(new Request("/lang"), { ignoreVary: true })).length, 3, "matchAll ignoreVary");

            assertEq(await cache.delete("/item", { ignoreSearch: true }), true, "delete ignoreSearch");
            assertEq((await cache.matchAll("/item", { ignoreSearch: true })).length, 0, "all query variants deleted");
            """,
            url: uniqueOrigin()
        )
        #expect(result == "ok", Comment(rawValue: result))
    }

    @Test func cachePutValidationRejections() async throws {
        let result = try await runPage(
            """
            const cache = await caches.open("validate");
            await assertRejects(
              cache.put(new Request("/a", { method: "POST", body: "x" }), new Response("ok")),
              "TypeError",
              "non-GET request"
            );
            await assertRejects(
              cache.put("data:text/plain,hello", new Response("ok")),
              "TypeError",
              "data scheme"
            );
            await assertRejects(
              cache.put("ftp://example.test/file", new Response("ok")),
              "TypeError",
              "ftp scheme"
            );
            await assertRejects(
              cache.put("/partial", new Response("part", { status: 206 })),
              "TypeError",
              "206 status"
            );
            await assertRejects(
              cache.put("/vary-star", new Response("x", { headers: { "Vary": "*" } })),
              "TypeError",
              "Vary: *"
            );
            await assertRejects(
              cache.put("/vary-list-star", new Response("x", { headers: { "Vary": "Accept, *" } })),
              "TypeError",
              "Vary list with *"
            );
            await assertRejects(
              cache.put("/bad-resp", { ok: true }),
              "TypeError",
              "non-Response argument"
            );

            const used = new Response("consumed");
            await used.text();
            await assertRejects(cache.put("/used", used), "TypeError", "already-used response");

            const locked = new Response("streamed");
            locked.body.getReader();
            await assertRejects(cache.put("/locked", locked), "TypeError", "locked response");

            assertEq((await cache.keys()).length, 0, "no entries committed on rejections");
            """,
            url: uniqueOrigin()
        )
        #expect(result == "ok", Comment(rawValue: result))
    }

    // MARK: - add / addAll with mock transport

    @Test func cacheAddAndAddAllWithMockTransport() async throws {
        let origin = uniqueOrigin(prefix: "add")
        let base = origin.absoluteString
        CacheStubProtocol.register(
            "\(base)one.txt",
            status: 200,
            headers: ["Content-Type": "text/plain"],
            body: "ONE"
        )
        CacheStubProtocol.register(
            "\(base)two.txt",
            status: 200,
            headers: ["Content-Type": "text/plain"],
            body: "TWO"
        )
        CacheStubProtocol.register("\(base)missing.txt", status: 404, body: "nope")
        CacheStubProtocol.register("\(base)partial.txt", status: 206, body: "part")
        CacheStubProtocol.register("\(base)vary.txt", status: 200, headers: ["Vary": "*"], body: "star")

        let session = CacheStubProtocol.makeSession()
        let result = try await runPage(
            """
            const cache = await caches.open("fetched");
            await cache.addAll([]);
            assertEq((await cache.keys()).length, 0, "empty addAll");

            await cache.add("/one.txt");
            assertEq(await (await cache.match("/one.txt")).text(), "ONE", "add succeeded");

            await assertRejects(cache.add("/missing.txt"), "TypeError", "add 404 rejects");
            await assertRejects(cache.add("/partial.txt"), "TypeError", "add 206 rejects");
            await assertRejects(cache.add("/vary.txt"), "TypeError", "add Vary:* rejects");

            // Atomic failure: two.txt must not be committed when missing.txt fails.
            await assertRejects(cache.addAll(["/two.txt", "/missing.txt"]), "TypeError", "addAll fails on 404");
            assertEq(await cache.match("/two.txt"), undefined, "addAll atomic rollback on 404");

            // Duplicate requests within one addAll reject with InvalidStateError without partial commit.
            await assertRejects(
              cache.addAll(["/two.txt", "/two.txt#frag"]),
              "InvalidStateError",
              "addAll duplicate request"
            );
            assertEq(await cache.match("/two.txt"), undefined, "addAll atomic rollback on duplicate");

            // Valid addAll commits everything.
            await cache.addAll([new Request("/two.txt")]);
            assertEq(await (await cache.match("/two.txt")).text(), "TWO", "addAll committed");
            """,
            url: origin,
            session: session
        )
        #expect(result == "ok", Comment(rawValue: result))
    }

    // MARK: - Partitioning, Sharing & DedicatedWorker

    @Test func originAndSessionPartitioningAndOpaqueSecurityError() async throws {
        let session = BrowserSession()
        let originA = uniqueOrigin(prefix: "origin-a")
        let originB = uniqueOrigin(prefix: "origin-b")

        let writeResult = try await runPage(
            """
            const c = await caches.open("shared");
            await c.put("/token", new Response("from-origin-a"));
            """,
            url: originA,
            session: session
        )
        #expect(writeResult == "ok", Comment(rawValue: writeResult))

        // Same origin + same session (different path / normalized default port) shares cache.
        let sameOriginURL = URL(string: "https://\(originA.host!):443/other/page")!
        let sameOriginResult = try await runPage(
            """
            const r = await caches.match("/token");
            assertEq(await r.text(), "from-origin-a", "same-origin same-session shared");
            """,
            url: sameOriginURL,
            session: session
        )
        #expect(sameOriginResult == "ok", Comment(rawValue: sameOriginResult))

        // Different origin in same session is isolated.
        let crossOriginResult = try await runPage(
            """
            assertEq((await caches.keys()).length, 0, "cross-origin isolated");
            assertEq(await caches.match("/token"), undefined, "cross-origin no leak");
            """,
            url: originB,
            session: session
        )
        #expect(crossOriginResult == "ok", Comment(rawValue: crossOriginResult))

        // Same origin in a different session is isolated.
        let otherSessionResult = try await runPage(
            """
            assertEq((await caches.keys()).length, 0, "cross-session isolated");
            """,
            url: originA,
            session: BrowserSession()
        )
        #expect(otherSessionResult == "ok", Comment(rawValue: otherSessionResult))

        // file:// is secure context but has opaque origin -> SecurityError.
        let fileResult = try await runPage(
            """
            assert(isSecureContext === true, "file is secure context");
            assert(caches instanceof CacheStorage, "caches exposed on file");
            await assertRejects(caches.open("x"), "SecurityError", "open opaque");
            await assertRejects(caches.has("x"), "SecurityError", "has opaque");
            await assertRejects(caches.delete("x"), "SecurityError", "delete opaque");
            await assertRejects(caches.keys(), "SecurityError", "keys opaque");
            await assertRejects(caches.match("/x"), "SecurityError", "match opaque");
            """,
            url: URL(string: "file:///tmp/cache-test.html")!,
            session: session
        )
        #expect(fileResult == "ok", Comment(rawValue: fileResult))
    }

    @Test func dedicatedWorkerSharesSameOriginCacheAndRespectsSecureContext() async throws {
        let origin = uniqueOrigin(prefix: "worker")
        let base = origin.absoluteString
        let workerURL = "\(base)worker.js"
        CacheStubProtocol.register(
            workerURL,
            status: 200,
            headers: ["Content-Type": "application/javascript"],
            body: """
                (async () => {
                  const cache = await caches.open("shared");
                  const hit = await cache.match("/from-window");
                  await cache.put("/from-worker", new Response("worker-value"));
                  postMessage(hit ? await hit.text() : "miss");
                })().catch(e => postMessage("err:" + e.name + ":" + e.message));
                """
        )

        let session = CacheStubProtocol.makeSession()
        let result = try await runPage(
            """
            const cache = await caches.open("shared");
            await cache.put("/from-window", new Response("window-value"));
            const workerMsg = await new Promise((resolve, reject) => {
              const w = new Worker("/worker.js");
              w.onmessage = e => { w.terminate(); resolve(e.data); };
              w.onerror = e => reject(new Error(e.message || "worker error"));
            });
            assertEq(workerMsg, "window-value", "worker read window cache");
            const fromWorker = await caches.match("/from-worker");
            assertEq(await fromWorker.text(), "worker-value", "window read worker cache");
            """,
            url: origin,
            session: session,
            maxTicks: 200
        )
        #expect(result == "ok", Comment(rawValue: result))

        // Insecure DedicatedWorker must not expose CacheStorage / Cache / caches.
        let insecure = DedicatedWorkerRuntime(isSecureContext: false)
        defer { insecure.terminate() }
        let check = await insecure.run(
            "[typeof caches, typeof CacheStorage, typeof Cache].join(',')"
        )
        #expect(check == .value("undefined,undefined,undefined"))
    }
}
