import Foundation
import Networking
import Synchronization
import Testing

@testable import Web

/// A host permission provider with fixed starting answers. A prompt is settled
/// with `reply`, which then becomes the stored answer unless it is a dismissal.
final class TestPermissionProvider: ScriptPermissionProvider, Sendable {
    private struct State {
        var answers: [String: ScriptPermissionState]
        var requests: [ScriptPermissionRequest] = []
    }

    private let state: Mutex<State>
    private let reply: ScriptPermissionState
    private let repliesOnBackgroundQueue: Bool

    init(
        _ answers: [String: ScriptPermissionState],
        reply: ScriptPermissionState = .granted,
        repliesOnBackgroundQueue: Bool = false
    ) {
        state = Mutex(State(answers: answers))
        self.reply = reply
        self.repliesOnBackgroundQueue = repliesOnBackgroundQueue
    }

    var requests: [ScriptPermissionRequest] { state.withLock { $0.requests } }

    func permissionState(for name: String, site: String) -> ScriptPermissionState? {
        state.withLock { $0.answers[name] }
    }

    func requestPermission(
        _ request: ScriptPermissionRequest,
        completion: @escaping @Sendable (ScriptPermissionState) -> Void
    ) {
        state.withLock {
            $0.requests.append(request)
            if reply != .prompt { $0.answers[request.name] = reply }
        }
        if repliesOnBackgroundQueue {
            DispatchQueue.global().async { [reply] in completion(reply) }
        } else {
            completion(reply)
        }
    }
}

private final class CoordinationStubProtocol: URLProtocol, @unchecked Sendable {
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
        configuration.protocolClasses = [CoordinationStubProtocol.self]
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

@Suite struct NavigatorCoordinationTests {
    private static let jsHelpers = """
        function assert(cond, msg) {
          if (!cond) throw new Error("Assertion failed: " + msg);
        }
        function assertEq(actual, expected, msg) {
          if (actual !== expected) {
            throw new Error(msg + ": expected " + JSON.stringify(expected) + ", got " + JSON.stringify(actual));
          }
        }
        function assertThrowsTypeError(fn, msg) {
          let threw = false;
          let actual = "";
          try {
            fn();
          } catch (e) {
            threw = true;
            actual = e && e.name ? e.name : String(e);
          }
          if (!threw) throw new Error(msg + ": expected TypeError");
          if (actual !== "TypeError") throw new Error(msg + ": expected TypeError, got " + actual);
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
        configure: (Page) -> Void = { _ in }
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
        configure(page)
        defer { page.close() }
        try await page.prepare(session: session)
        try await waitForResult(on: page, session: session)
        #expect(page.diagnostics.isEmpty, Comment(rawValue: "diagnostics: \(page.diagnostics)"))
        return page.title
    }

    private func uniqueOrigin(prefix: String = "coord") -> URL {
        URL(string: "https://\(prefix)-\(UUID().uuidString.lowercased()).example.test/")!
    }

    // MARK: - Exposure & SecureContext Gating

    @Test(arguments: [
        ("https://secure.example.test/", true),
        ("http://127.0.0.1:8080/", true),
        ("http://insecure.example.test/", false),
    ])
    func windowExposureMatchesSecureContext(address: String, secure: Bool) async throws {
        let result = try await runPage(
            """
            const hasLocks = "locks" in navigator;
            const hasLockManager = typeof LockManager === "function";
            const hasLock = typeof Lock === "function";
            const hasStorage = "storage" in navigator;
            const hasStorageManager = typeof StorageManager === "function";
            const positionGlobals = () => ["GeolocationPosition", "GeolocationCoordinates"].map(key => key in window);
            const expectedPositions = String([\(secure), \(secure)]);
            assertEq(String(positionGlobals()), expectedPositions, "position globals before accessing navigator");
            assert(navigator.geolocation instanceof Geolocation, "geolocation always exposed");
            assertEq(typeof GeolocationPositionError, "function", "position errors always exposed");
            assertEq(String(positionGlobals()), expectedPositions, "position globals after lazy installation");
            const hasPermissions = "permissions" in navigator;
            const hasPermissionsIface = typeof Permissions === "function";
            const hasPermissionStatus = typeof PermissionStatus === "function";
            assertEq(typeof Navigator.prototype.requestMIDIAccess, \(secure) ? "function" : "undefined", "request method");
            for (const name of ["MIDIAccess", "MIDIInputMap", "MIDIOutputMap", "MIDIPort", "MIDIInput",
                                "MIDIOutput", "MIDIConnectionEvent", "MIDIMessageEvent"]) {
              assertEq(typeof window[name], \(secure) ? "function" : "undefined", name);
            }

            assert(hasPermissions && hasPermissionsIface && hasPermissionStatus, "permissions always exposed");
            assert(navigator.permissions instanceof Permissions, "permissions instanceof");
            assert(navigator.permissions === navigator.permissions, "permissions stable");

            if (\(secure ? "true" : "false")) {
              assert(hasLocks && hasLockManager && hasLock, "locks exposed");
              assert(navigator.locks instanceof LockManager, "locks instanceof");
              assert(navigator.locks === navigator.locks, "locks stable");
              assert(hasStorage && hasStorageManager, "storage exposed");
              assert(navigator.storage instanceof StorageManager, "storage instanceof");
              assert(navigator.storage === navigator.storage, "storage stable");
              assertEq(typeof navigator.storage.persist, "function", "persist on window");
            } else {
              assert(!hasLocks && !hasLockManager && !hasLock, "locks hidden in insecure");
              assert(!hasStorage && !hasStorageManager, "storage hidden in insecure");
            }
            """,
            url: try #require(URL(string: address))
        )
        #expect(result == "ok", Comment(rawValue: result))
    }

    @Test func workerExposureMatchesSecureContext() async throws {
        let insecure = DedicatedWorkerRuntime(isSecureContext: false)
        defer { insecure.terminate() }
        let insecureCheck = await insecure.run(
            "[('locks' in navigator), typeof LockManager, typeof Lock, ('storage' in navigator), typeof StorageManager, ('permissions' in navigator), typeof Permissions, typeof PermissionStatus].join(',')"
        )
        #expect(insecureCheck == .value("false,undefined,undefined,false,undefined,true,function,function"))

        let secure = DedicatedWorkerRuntime(isSecureContext: true)
        defer { secure.terminate() }
        let midi = """
            [typeof navigator.requestMIDIAccess, typeof MIDIAccess, typeof MIDIInputMap,
             typeof MIDIOutputMap, typeof MIDIPort, typeof MIDIInput, typeof MIDIOutput,
             typeof MIDIMessageEvent, typeof MIDIConnectionEvent].join()
            """
        #expect(
            await insecure.run(midi) == .value(Array(repeating: "undefined", count: 9).joined(separator: ","))
        )
        #expect(await secure.run(midi) == .value("undefined" + String(repeating: ",function", count: 8)))
        let secureCheck = await secure.run(
            """
            [
              navigator.locks instanceof LockManager,
              typeof Lock,
              navigator.locks === navigator.locks,
              navigator.storage instanceof StorageManager,
              navigator.storage === navigator.storage,
              'persist' in navigator.storage,
              typeof navigator.storage.estimate,
              typeof navigator.storage.persisted,
              navigator.permissions instanceof Permissions,
              typeof PermissionStatus,
              PermissionStatus.prototype instanceof EventTarget
            ].join(',')
            """
        )
        #expect(
            secureCheck == .value("true,function,true,true,true,false,function,function,true,function,true")
        )
    }

    @Test func illegalConstructorsAndBrandChecks() async throws {
        let result = try await runPage(
            """
            assertThrowsTypeError(() => new LockManager(), "new LockManager");
            assertThrowsTypeError(() => new Lock(), "new Lock");
            assertThrowsTypeError(() => new StorageManager(), "new StorageManager");
            assertThrowsTypeError(() => new Permissions(), "new Permissions");
            assertThrowsTypeError(() => new PermissionStatus(), "new PermissionStatus");

            const navDesc = (k) => Object.getOwnPropertyDescriptor(Navigator.prototype, k).get;
            assertThrowsTypeError(() => navDesc("locks").call({}), "Navigator.locks brand");
            assertThrowsTypeError(() => navDesc("storage").call({}), "Navigator.storage brand");
            assertThrowsTypeError(() => navDesc("permissions").call({}), "Navigator.permissions brand");

            const lockName = Object.getOwnPropertyDescriptor(Lock.prototype, "name").get;
            const lockMode = Object.getOwnPropertyDescriptor(Lock.prototype, "mode").get;
            assertThrowsTypeError(() => lockName.call({}), "Lock.name brand");
            assertThrowsTypeError(() => lockMode.call({}), "Lock.mode brand");

            await assertRejects(LockManager.prototype.request.call({}, "x", () => {}), "TypeError", "request brand");
            await assertRejects(LockManager.prototype.query.call({}), "TypeError", "query brand");

            await assertRejects(StorageManager.prototype.estimate.call({}), "TypeError", "estimate brand");
            await assertRejects(StorageManager.prototype.persisted.call({}), "TypeError", "persisted brand");
            await assertRejects(StorageManager.prototype.persist.call({}), "TypeError", "persist brand");

            await assertRejects(Permissions.prototype.query.call({}, { name: "geolocation" }), "TypeError", "permissions.query brand");

            const statusName = Object.getOwnPropertyDescriptor(PermissionStatus.prototype, "name").get;
            const statusState = Object.getOwnPropertyDescriptor(PermissionStatus.prototype, "state").get;
            const statusOnChange = Object.getOwnPropertyDescriptor(PermissionStatus.prototype, "onchange");
            assertThrowsTypeError(() => statusName.call({}), "PermissionStatus.name brand");
            assertThrowsTypeError(() => statusState.call({}), "PermissionStatus.state brand");
            assertThrowsTypeError(() => statusOnChange.get.call({}), "PermissionStatus.onchange get brand");
            assertThrowsTypeError(() => statusOnChange.set.call({}, null), "PermissionStatus.onchange set brand");
            """,
            url: uniqueOrigin(prefix: "brands")
        )
        #expect(result == "ok", Comment(rawValue: result))
    }

    // MARK: - Web Locks

    @Test func locksExclusiveSerializationAndQuery() async throws {
        let result = try await runPage(
            """
            const log = [];
            let releaseFirst;
            const p1 = navigator.locks.request("res", async lock => {
              assert(lock instanceof Lock, "lock instance");
              assertEq(lock.name, "res", "lock name");
              assertEq(lock.mode, "exclusive", "lock mode");
              log.push("start1");
              await new Promise(r => { releaseFirst = r; });
              log.push("end1");
              return 1;
            });
            const p2 = navigator.locks.request("res", async lock => {
              log.push("start2");
              return 2;
            });

            const mid = await navigator.locks.query();
            assertEq(mid.held.length, 1, "one held");
            assertEq(mid.held[0].name, "res", "held name");
            assertEq(mid.held[0].mode, "exclusive", "held mode");
            assert(typeof mid.held[0].clientId === "string" && mid.held[0].clientId.length > 0, "held clientId");
            assertEq(mid.pending.length, 1, "one pending");
            assertEq(mid.pending[0].name, "res", "pending name");
            assertEq(mid.pending[0].mode, "exclusive", "pending mode");

            // Wait until first callback has started and set releaseFirst.
            while (!releaseFirst) {
              await new Promise(r => setTimeout(r, 1));
            }
            assertEq(log.join(","), "start1", "second blocked while first holds");
            releaseFirst();

            const [r1, r2] = await Promise.all([p1, p2]);
            assertEq(r1, 1, "p1 value");
            assertEq(r2, 2, "p2 value");
            assertEq(log.join(","), "start1,end1,start2", "strict FIFO serialization");

            const after = await navigator.locks.query();
            assertEq(after.held.length, 0, "none held after");
            assertEq(after.pending.length, 0, "none pending after");
            """,
            url: uniqueOrigin(prefix: "locks-excl")
        )
        #expect(result == "ok", Comment(rawValue: result))
    }

    @Test func locksSharedConcurrencyAndExclusiveBarrier() async throws {
        let result = try await runPage(
            """
            const log = [];
            let releaseS1, releaseS2, releaseE;
            const s1 = navigator.locks.request("r", { mode: "shared" }, async lock => {
              assertEq(lock.mode, "shared", "s1 shared");
              log.push("s1+");
              await new Promise(r => { releaseS1 = r; });
              log.push("s1-");
            });
            const s2 = navigator.locks.request("r", { mode: "shared" }, async lock => {
              assertEq(lock.mode, "shared", "s2 shared");
              log.push("s2+");
              await new Promise(r => { releaseS2 = r; });
              log.push("s2-");
            });
            const ex = navigator.locks.request("r", { mode: "exclusive" }, async lock => {
              assertEq(lock.mode, "exclusive", "ex exclusive");
              log.push("ex+");
              await new Promise(r => { releaseE = r; });
              log.push("ex-");
            });
            const s3 = navigator.locks.request("r", { mode: "shared" }, async () => {
              log.push("s3+");
            });

            const q = await navigator.locks.query();
            assertEq(q.held.length, 2, "both shared held");
            assertEq(q.pending.length, 2, "exclusive and later shared pending");

            while (!releaseS1 || !releaseS2) {
              await new Promise(r => setTimeout(r, 1));
            }
            assertEq(log.length, 2, "s3 must not leapfrog queued exclusive");
            releaseS1();
            releaseS2();
            await Promise.all([s1, s2]);

            while (!releaseE) {
              await new Promise(r => setTimeout(r, 1));
            }
            assert(log.includes("ex+") && !log.includes("s3+"), "ex runs before s3");
            releaseE();
            await Promise.all([ex, s3]);
            assertEq(log[log.length - 1], "s3+", "s3 runs after ex releases");
            """,
            url: uniqueOrigin(prefix: "locks-shared")
        )
        #expect(result == "ok", Comment(rawValue: result))
    }

    @Test func locksIfAvailableAndSteal() async throws {
        let result = try await runPage(
            """
            let release1;
            let cb1Finished = false;
            const p1 = navigator.locks.request("item", async lock => {
              await new Promise(r => { release1 = r; });
              cb1Finished = true;
              return "first";
            });
            const p1Caught = p1.then(
              () => "resolved",
              e => e.name
            );

            // While held, ifAvailable invokes callback with null.
            const avail = await navigator.locks.request("item", { ifAvailable: true }, lock => {
              return lock === null ? "unavailable" : "got-lock";
            });
            assertEq(avail, "unavailable", "ifAvailable got null while held");

            // Queue a waiter that must NOT run before steal.
            const order = [];
            const pWaiter = navigator.locks.request("item", async () => {
              order.push("waiter");
            });

            // Steal breaks held lock and grants immediately ahead of waiter.
            const stolen = await navigator.locks.request("item", { steal: true }, async lock => {
              assertEq(lock.name, "item", "stolen lock name");
              order.push("steal");
              return "stole-it";
            });
            assertEq(stolen, "stole-it", "steal result");
            assertEq(await p1Caught, "AbortError", "broken lock rejected with AbortError");

            await pWaiter;
            assertEq(order.join(","), "steal,waiter", "steal ran ahead of queued waiter");

            // First callback was NOT cancelled and finishes cleanly.
            while (!release1) {
              await new Promise(r => setTimeout(r, 1));
            }
            release1();
            await new Promise(r => setTimeout(r, 5));
            assertEq(cb1Finished, true, "broken lock callback still completed");

            // Now free, ifAvailable grants the lock.
            const availFree = await navigator.locks.request("item", { ifAvailable: true }, lock => {
              assert(lock instanceof Lock && lock.name === "item", "ifAvailable granted when free");
              return "granted";
            });
            assertEq(availFree, "granted", "ifAvailable granted result");
            """,
            url: uniqueOrigin(prefix: "locks-opts")
        )
        #expect(result == "ok", Comment(rawValue: result))
    }

    @Test func locksAbortSignalAndCallbackErrorsReleaseLock() async throws {
        let result = try await runPage(
            """
            // Pre-aborted signal rejects with its reason without invoking callback.
            const pre = new AbortController();
            const customReason = new Error("pre-aborted");
            pre.abort(customReason);
            let preCalled = false;
            let preErr;
            try {
              await navigator.locks.request("a", { signal: pre.signal }, () => { preCalled = true; });
            } catch (e) { preErr = e; }
            assertEq(preCalled, false, "pre-aborted callback not called");
            assertEq(preErr, customReason, "pre-aborted preserves exact reason");

            // Abort pending exclusive request unblocks later shared request.
            let release1;
            const p1 = navigator.locks.request("b", { mode: "shared" }, async () => {
              await new Promise(r => { release1 = r; });
            });
            const ac = new AbortController();
            const pAborted = navigator.locks.request("b", { signal: ac.signal }, () => "never");
            const pShared = navigator.locks.request("b", { mode: "shared" }, () => "unblocked");

            const abortReason = { code: 42 };
            ac.abort(abortReason);
            let caughtReason;
            try { await pAborted; } catch (e) { caughtReason = e; }
            assertEq(caughtReason, abortReason, "abort while pending preserves reason");
            assertEq(await pShared, "unblocked", "aborting exclusive waiter unblocks later shared");

            while (!release1) { await new Promise(r => setTimeout(r, 1)); }
            release1();
            await p1;

            // Synchronous throw releases lock for next waiter.
            const syncErr = new Error("boom-sync");
            const t1 = navigator.locks.request("c", () => { throw syncErr; });
            const t2 = navigator.locks.request("c", () => "after-sync-throw");
            let caughtSync;
            try { await t1; } catch (e) { caughtSync = e; }
            assertEq(caughtSync, syncErr, "sync throw propagated");
            assertEq(await t2, "after-sync-throw", "sync throw released lock");

            // Async rejection releases lock for next waiter.
            const asyncErr = new Error("boom-async");
            const a1 = navigator.locks.request("d", async () => { throw asyncErr; });
            const a2 = navigator.locks.request("d", () => "after-async-reject");
            let caughtAsync;
            try { await a1; } catch (e) { caughtAsync = e; }
            assertEq(caughtAsync, asyncErr, "async reject propagated");
            assertEq(await a2, "after-async-reject", "async reject released lock");
            """,
            url: uniqueOrigin(prefix: "locks-abort")
        )
        #expect(result == "ok", Comment(rawValue: result))
    }

    @Test func locksValidationAndOriginIsolation() async throws {
        let originA = uniqueOrigin(prefix: "locks-a")
        let originB = uniqueOrigin(prefix: "locks-b")
        let session = BrowserSession()

        let validation = try await runPage(
            """
            await assertRejects(navigator.locks.request("-reserved", () => {}), "NotSupportedError", "dash prefix");
            await assertRejects(navigator.locks.request("x", { steal: true, ifAvailable: true }, () => {}), "NotSupportedError", "steal+ifAvailable");
            await assertRejects(navigator.locks.request("x", { steal: true, mode: "shared" }, () => {}), "NotSupportedError", "steal+shared");
            const ac = new AbortController();
            await assertRejects(navigator.locks.request("x", { steal: true, signal: ac.signal }, () => {}), "NotSupportedError", "steal+signal");
            await assertRejects(navigator.locks.request("x", { ifAvailable: true, signal: ac.signal }, () => {}), "NotSupportedError", "ifAvailable+signal");
            await assertRejects(navigator.locks.request("x", { mode: "invalid" }, () => {}), "TypeError", "invalid mode");
            await assertRejects(navigator.locks.request("x", { signal: {} }, () => {}), "TypeError", "invalid signal");
            await assertRejects(navigator.locks.request("x", 123, () => {}), "TypeError", "non-object options");
            await assertRejects(navigator.locks.request("x", "not-fn"), "TypeError", "non-function callback");
            await assertRejects(navigator.locks.request("x"), "TypeError", "missing callback");
            """,
            url: originA,
            session: session
        )
        #expect(validation == "ok", Comment(rawValue: validation))

        // Opaque origin (file://) rejects with SecurityError.
        let opaque = try await runPage(
            """
            assertEq(isSecureContext, true, "file is secure context");
            await assertRejects(navigator.locks.request("x", () => {}), "SecurityError", "opaque request");
            await assertRejects(navigator.locks.query(), "SecurityError", "opaque query");
            """,
            url: URL(string: "file:///tmp/locks-opaque.html")!,
            session: session
        )
        #expect(opaque == "ok", Comment(rawValue: opaque))

        // Cross-origin isolation in the same session: Worker holds lock on originA, originB sees none.
        let pageA = Page(
            html: """
                <title>pending</title>
                <script>
                  navigator.locks.request("cross", async () => {
                    document.title = "holding";
                    await new Promise(() => {});
                  });
                </script>
                """,
            url: originA
        )
        defer { pageA.close() }
        try await pageA.prepare(session: session)
        for _ in 0..<50 {
            if pageA.title == "holding" { break }
            _ = try await pageA.runDueTask(session: session)
        }
        #expect(pageA.title == "holding")

        let originBResult = try await runPage(
            """
            const q = await navigator.locks.query();
            assertEq(q.held.length, 0, "originB does not see originA lock");
            const got = await navigator.locks.request("cross", { ifAvailable: true }, lock => lock !== null);
            assertEq(got, true, "originB acquires lock independently");
            """,
            url: originB,
            session: session
        )
        #expect(originBResult == "ok", Comment(rawValue: originBResult))

        // Cross-session isolation on the same origin.
        let otherSessionResult = try await runPage(
            """
            const q = await navigator.locks.query();
            assertEq(q.held.length, 0, "separate session does not see lock");
            """,
            url: originA,
            session: BrowserSession()
        )
        #expect(otherSessionResult == "ok", Comment(rawValue: otherSessionResult))
    }

    @Test func dedicatedWorkerSharesSameOriginLocks() async throws {
        let origin = uniqueOrigin(prefix: "worker-locks")
        let base = origin.absoluteString
        CoordinationStubProtocol.register(
            "\(base)lock-worker.js",
            status: 200,
            headers: ["Content-Type": "application/javascript"],
            body: """
                (async () => {
                  const q = await navigator.locks.query();
                  const busy = await navigator.locks.request("shared-lock", { ifAvailable: true }, l => l === null);
                  postMessage({ heldCount: q.held.length, heldName: q.held[0] && q.held[0].name, busy });
                })().catch(e => postMessage({ err: e.name + ":" + e.message }));
                """
        )

        let session = CoordinationStubProtocol.makeSession()
        let result = try await runPage(
            """
            let release;
            const held = navigator.locks.request("shared-lock", async () => {
              const msg = await new Promise((resolve, reject) => {
                const w = new Worker("/lock-worker.js");
                w.onmessage = e => { w.terminate(); resolve(e.data); };
                w.onerror = e => reject(new Error(e.message || "worker error"));
              });
              assert(!msg.err, "worker error: " + msg.err);
              assertEq(msg.heldCount, 1, "worker sees window held lock");
              assertEq(msg.heldName, "shared-lock", "worker sees lock name");
              assertEq(msg.busy, true, "worker ifAvailable saw lock busy");
            });
            await held;
            """,
            url: origin,
            session: session
        )
        #expect(result == "ok", Comment(rawValue: result))
    }

    // MARK: - StorageManager

    @Test func storageManagerEstimatePersistedPersistAndOpaqueOrigin() async throws {
        let result = try await runPage(
            """
            const est = await navigator.storage.estimate();
            assert(typeof est.usage === "number" && Number.isFinite(est.usage) && est.usage >= 0, "valid usage");
            assert(typeof est.quota === "number" && Number.isFinite(est.quota) && est.quota > 0, "valid quota");
            assertEq(await navigator.storage.persisted(), false, "persisted defaults false");
            assertEq(await navigator.storage.persist(), false, "persist returns false without prompt");
            """,
            url: uniqueOrigin(prefix: "storage")
        )
        #expect(result == "ok", Comment(rawValue: result))

        let opaque = try await runPage(
            """
            await assertRejects(navigator.storage.estimate(), "SecurityError", "opaque estimate");
            await assertRejects(navigator.storage.persisted(), "SecurityError", "opaque persisted");
            await assertRejects(navigator.storage.persist(), "SecurityError", "opaque persist");
            """,
            url: URL(string: "file:///tmp/storage-opaque.html")!
        )
        #expect(opaque == "ok", Comment(rawValue: opaque))
    }

    @Test func originPrivateDirectoryHandlesAreOriginScopedAndSupportTreeOperations() async throws {
        let origin = uniqueOrigin(prefix: "origin-private-files")
        let session = CoordinationStubProtocol.makeSession()
        let result = try await runPage(
            """
            const root = await navigator.storage.getDirectory();
            assertEq(root.kind, "directory", "root kind");
            assertEq(root.name, "", "root name");
            const directory = await root.getDirectoryHandle("notes", { create: true });
            const file = await directory.getFileHandle("entry", { create: true });
            assertEq(directory.kind, "directory", "child directory kind");
            assertEq(file.kind, "file", "file kind");
            assertEq(await root.isSameEntry(root), true, "same root");
            assertEq(await root.isSameEntry(directory), false, "different entries");
            assertEq(JSON.stringify(await root.resolve(file)), '["notes","entry"]', "file path");
            const snapshot = await file.getFile();
            assert(snapshot instanceof File, "snapshot is a File");
            assertEq(snapshot.name, "entry", "snapshot name");
            assertEq(await snapshot.text(), "", "initial snapshot bytes");
            await assertRejects(root.getFileHandle("missing"), "NotFoundError", "missing file");
            await assertRejects(root.removeEntry("notes"), "InvalidModificationError", "nonrecursive remove");
            await root.removeEntry("notes", { recursive: true });
            await assertRejects(root.getDirectoryHandle("notes"), "NotFoundError", "removed directory");
            await assertRejects(file.getFile(), "NotFoundError", "removed file");
            await assertRejects(directory.getFileHandle("x", {create:true}), "NotFoundError", "removed parent");
            await assertRejects(root.getFileHandle(""), "TypeError", "empty name");
            await assertRejects(root.getFileHandle("item", 1), "TypeError", "invalid options");
            await assertRejects(root.resolve(null), "TypeError", "invalid handle");
            await root.getFileHandle("shared", { create: true });
            """,
            url: origin,
            session: session
        )
        #expect(result == "ok", Comment(rawValue: result))

        let sameOrigin = try await runPage(
            """
            const root = await navigator.storage.getDirectory();
            const file = await root.getFileHandle("shared");
            assertEq(file.name, "shared", "same origin retains entry");
            """,
            url: origin,
            session: session
        )
        #expect(sameOrigin == "ok", Comment(rawValue: sameOrigin))

        let otherOrigin = try await runPage(
            """
            const root = await navigator.storage.getDirectory();
            await assertRejects(root.getFileHandle("shared"), "NotFoundError", "other origin is isolated");
            """,
            url: uniqueOrigin(prefix: "other-origin-private-files"),
            session: session
        )
        #expect(otherOrigin == "ok", Comment(rawValue: otherOrigin))

        let opaque = try await runPage(
            """
            await assertRejects(navigator.storage.getDirectory(), "SecurityError", "opaque directory");
            """,
            url: URL(string: "file:///tmp/origin-private-opaque.html")!,
            session: session
        )
        #expect(opaque == "ok", Comment(rawValue: opaque))

        let newSession = try await runPage(
            """
            const root = await navigator.storage.getDirectory();
            await assertRejects(root.getFileHandle("shared"), "NotFoundError", "new session is isolated");
            """,
            url: origin
        )
        #expect(newSession == "ok", Comment(rawValue: newSession))
    }

    @Test func originPrivateFileAccessSharesWorkerWritesWithTheWindow() async throws {
        let origin = uniqueOrigin(prefix: "origin-private-worker")
        let originString = String(origin.absoluteString.dropLast())
        // Free disk space can grow between the estimate and the oversized writes.
        ScriptStorageManager.setQuotaOverride(4096, forOrigin: originString)
        defer { ScriptStorageManager.setQuotaOverride(nil, forOrigin: originString) }
        let session = CoordinationStubProtocol.makeSession()
        CoordinationStubProtocol.register(
            "\(origin)opfs-worker.js",
            status: 200,
            headers: ["Content-Type": "application/javascript"],
            body: """
                (async () => {
                  const root = await navigator.storage.getDirectory();
                  const file = await root.getFileHandle("sync", { create: true });
                  const handle = await file.createSyncAccessHandle();
                  const source = new Uint8Array([99, 1, 2, 3, 98]).subarray(1, 4);
                  const written = handle.write(source, { at: 2.7 });
                  const destination = new Uint8Array([17, 0, 0, 0, 18]);
                  const read = handle.read(destination.subarray(1, 4), { at: 3 });
                  const appended = handle.write(new Uint8Array([4]), null);
                  const eof = handle.read(new Uint8Array(2), { at: 99 });
                  const afterEOF = handle.write(new Uint8Array([5]));
                  handle.truncate(4.7);
                  const afterTruncate = handle.write(new Uint8Array([6]));
                  let rangeErrors = 0;
                  for (const at of [-1, 2 ** 53, Infinity, NaN]) {
                    try { handle.read(new Uint8Array(1), { at }); } catch (error) {
                      if (error.name === "TypeError") rangeErrors++;
                    }
                  }
                  try { handle.truncate(-1); } catch (error) {
                    if (error.name === "TypeError") rangeErrors++;
                  }
                  const { quota } = await navigator.storage.estimate();
                  let oversized = "";
                  try { handle.truncate(quota + 1); } catch (error) { oversized = error.name; }
                  try { handle.write(new Uint8Array([7]), { at: quota }); } catch (error) {
                    oversized += "/" + error.name;
                  }
                  let locked = "";
                  try { await file.createSyncAccessHandle(); } catch (error) { locked = error.name; }
                  let removeLocked = "";
                  try { await root.removeEntry("sync"); } catch (error) { removeLocked = error.name; }
                  const snapshot = await file.getFile();
                  const snapshotBytes = Array.from(new Uint8Array(await snapshot.arrayBuffer()));
                  handle.flush();
                  handle.close();
                  const reopened = await file.createSyncAccessHandle();
                  const size = reopened.getSize();
                  const buffer = new ArrayBuffer(size);
                  reopened.read(buffer);
                  const rawBytes = Array.from(new Uint8Array(buffer));
                  reopened.close();
                  postMessage({ written, read, appended, eof, afterEOF, afterTruncate, rangeErrors,
                    destination: Array.from(destination), snapshotBytes, rawBytes, oversized, locked, removeLocked, size });
                })().catch(error => postMessage({ error: error.name + ":" + error.message }));
                """
        )
        let worker = try await runPage(
            """
            const message = await new Promise((resolve, reject) => {
              const worker = new Worker("/opfs-worker.js");
              worker.onmessage = event => { worker.terminate(); resolve(event.data); };
              worker.onerror = event => reject(new Error(event.message || "worker error"));
            });
            assert(!message.error, "worker error: " + message.error);
            assertEq(message.written, 3, "view write length");
            assertEq(message.read, 2, "view read length");
            assertEq(message.appended, 1, "cursor append after explicit read");
            assertEq(message.eof, 0, "read beyond end");
            assertEq(message.afterEOF, 1, "cursor clamps after eof read");
            assertEq(message.afterTruncate, 1, "cursor clamps after truncate");
            assertEq(message.rangeErrors, 5, "EnforceRange errors");
            assertEq(JSON.stringify(message.destination), "[17,2,3,0,18]", "view read placement");
            assertEq(JSON.stringify(message.snapshotBytes), "[0,0,1,2,6]", "file snapshot bytes");
            assertEq(JSON.stringify(message.rawBytes), "[0,0,1,2,6]", "raw ArrayBuffer read");
            assertEq(message.oversized, "QuotaExceededError/QuotaExceededError", "reject oversized growth");
            assertEq(message.locked, "NoModificationAllowedError", "exclusive handle");
            assertEq(message.removeLocked, "NoModificationAllowedError", "locked file cannot be removed");
            assertEq(message.size, 5, "size after cursor-clamped write");
            const root = await navigator.storage.getDirectory();
            const shared = await root.getFileHandle("sync");
            assertEq((await shared.getFile()).size, 5, "worker writes visible to window");
            assertEq((await navigator.storage.estimate()).usage, 5, "shared usage");
            await root.removeEntry("sync");
            assertEq((await navigator.storage.estimate()).usage, 0, "reclaim removed bytes");
            """,
            url: origin,
            session: session
        )
        #expect(worker == "ok", Comment(rawValue: worker))
    }

    @Test func syncAccessHandlesExcludeOtherWorkersUntilTheirWorkerStops() async throws {
        let origin = uniqueOrigin(prefix: "origin-private-lock")
        let session = CoordinationStubProtocol.makeSession()
        CoordinationStubProtocol.register(
            "\(origin)lock-worker.js",
            headers: ["Content-Type": "application/javascript"],
            body: """
                onmessage = async ({ data: retry }) => {
                  const root = await navigator.storage.getDirectory();
                  const file = await root.getFileHandle("shared", { create: true });
                  while (true) {
                    try {
                      self.handle = await file.createSyncAccessHandle();
                      return postMessage("open");
                    } catch (error) {
                      if (!retry) return postMessage(error.name);
                      await new Promise(resolve => setTimeout(resolve, 5));
                    }
                  }
                };
                """
        )
        let result = try await runPage(
            """
            const ask = (worker, retry) => new Promise(resolve => {
              worker.onmessage = ({ data }) => resolve(data);
              worker.postMessage(retry);
            });
            const [first, second] = [new Worker("/lock-worker.js"), new Worker("/lock-worker.js")];
            assertEq(await ask(first, false), "open", "first handle");
            assertEq(await ask(second, false), "NoModificationAllowedError", "handle of another worker");
            first.terminate();
            assertEq(await ask(second, true), "open", "lock of a stopped worker");
            second.terminate();
            """,
            url: origin,
            session: session
        )
        #expect(result == "ok", Comment(rawValue: result))
    }

    @Test func originPrivateFileHandleCreateWritableStagesCommitsAbortsAndLocks() async throws {
        let origin = uniqueOrigin(prefix: "origin-private-writable")
        let session = CoordinationStubProtocol.makeSession()
        CoordinationStubProtocol.register(
            "\(origin)writable-worker.js",
            headers: ["Content-Type": "application/javascript"],
            body: """
                (async () => {
                  const root = await navigator.storage.getDirectory();
                  const file = await root.getFileHandle("doc.bin", { create: true });
                  const w = await file.createWritable({ keepExistingData: true });
                  let syncLocked = "none";
                  try { await file.createSyncAccessHandle(); } catch (e) { syncLocked = e.name; }
                  await w.write({ type: "seek", position: 5 });
                  await w.write("!");
                  await w.close();
                  postMessage({ syncLocked });
                })().catch(error => postMessage({ error: error.name + ":" + error.message }));
                """
        )
        let result = try await runPage(
            """
            const root = await navigator.storage.getDirectory();
            const file = await root.getFileHandle("doc.bin", { create: true });

            // Atomic staging: getFile() does not observe uncommitted writes, and abort() discards them.
            const aborted = await file.createWritable();
            assert(aborted instanceof FileSystemWritableFileStream, "writable instance");
            await aborted.write("discard");
            assertEq(await (await file.getFile()).text(), "", "uncommitted write invisible");
            await aborted.abort();
            assertEq(await (await file.getFile()).text(), "", "aborted write discarded");

            // Write string, BufferSource, Blob, seek, zero-pad, and WriteParams, then commit on close().
            const stream = await file.createWritable();
            await stream.write("ab");
            await stream.write(new Uint8Array([99]));
            await stream.write(new Blob(["d"]));
            await stream.write({ type: "write", position: 6, data: "g" });
            await stream.write({ type: "truncate", size: 5 });
            await stream.seek(4);
            await stream.write("e");
            await stream.close();
            assertEq(await (await file.getFile()).text(), "abcde", "committed bytes");

            // keepExistingData: false (default) starts from empty buffer; true preserves existing bytes.
            const kept = await file.createWritable({ keepExistingData: true });
            await kept.write({ type: "write", position: 1, data: "B" });
            await kept.close();
            assertEq(await (await file.getFile()).text(), "aBcde", "keepExistingData preserved");

            // Worker createWritable locks against createSyncAccessHandle and commits across realms.
            const workerResult = await new Promise((resolve, reject) => {
              const worker = new Worker("/writable-worker.js");
              worker.onmessage = event => { worker.terminate(); resolve(event.data); };
              worker.onerror = event => reject(new Error(event.message || "worker error"));
            });
            assert(!workerResult.error, "worker error: " + workerResult.error);
            assertEq(workerResult.syncLocked, "NoModificationAllowedError", "writable locks sync handle");
            assertEq(await (await file.getFile()).text(), "aBcde!", "worker writable visible to window");
            """,
            url: origin,
            session: session
        )
        #expect(result == "ok", Comment(rawValue: result))
    }

    // MARK: - Permissions

    @Test func permissionsQueryAndPermissionStatusBehavior() async throws {
        let result = try await runPage(
            """
            const geo = await navigator.permissions.query({ name: "geolocation" });
            assert(geo instanceof PermissionStatus, "geo instanceof PermissionStatus");
            assert(geo instanceof EventTarget, "geo instanceof EventTarget");
            assertEq(geo.name, "geolocation", "geo name");
            assertEq(geo.state, "prompt", "geo state");
            assertEq(geo.onchange, null, "onchange default null");

            let fired = 0;
            geo.addEventListener("change", () => { fired++; });
            geo.onchange = () => { fired += 10; };
            geo.dispatchEvent(new Event("change"));
            assertEq(fired, 11, "EventTarget listener and onchange both fired");

            const clip = await navigator.permissions.query({ name: "clipboard-read" });
            assertEq(clip.name, "clipboard-read", "clipboard-read name");
            assertEq(clip.state, "prompt", "clipboard-read state");

            const cam = await navigator.permissions.query({ name: "camera" });
            assertEq(cam.state, "denied", "camera denied");

            const reads = [];
            const midi = await navigator.permissions.query({
              get name() { reads.push("name"); return "midi"; },
              get sysex() { reads.push("sysex"); return undefined; }
            });
            assertEq(reads.join(), "name,name,sysex", "base then MIDI dictionary");
            assertEq(midi.name, "midi", "MIDI permission name");
            assertEq(midi.state, "prompt", "no MIDI decision");
            let reason;
            try {
              await navigator.permissions.query({name: "midi", get sysex() { throw 17; }});
            } catch (e) { reason = e; }
            assertEq(reason, 17, "reject with the getter exception");

            const pushOk = await navigator.permissions.query({ name: "push", userVisibleOnly: true });
            assertEq(pushOk.state, "denied", "push denied");

            await assertRejects(navigator.permissions.query({ name: "push", userVisibleOnly: false }), "TypeError", "push userVisibleOnly false");
            await assertRejects(navigator.permissions.query({ name: "unknown-permission" }), "TypeError", "unknown permission name");
            await assertRejects(navigator.permissions.query({}), "TypeError", "missing name");
            await assertRejects(navigator.permissions.query(null), "TypeError", "null descriptor");
            await assertRejects(navigator.permissions.query(undefined), "TypeError", "undefined descriptor");
            await assertRejects(navigator.permissions.query("geolocation"), "TypeError", "primitive descriptor");
            await assertRejects(navigator.permissions.query(), "TypeError", "missing descriptor");
            let permThrown = null;
            try { await navigator.permissions.query({ get name() { throw "perm-boom"; } }); } catch (e) { permThrown = e; }
            assertEq(permThrown, "perm-boom", "permissions.query rejects asynchronously with thrown getter value");
            let lockThrown = null;
            try { await navigator.locks.request({ toString() { throw "lock-boom"; } }, () => {}); } catch (e) { lockThrown = e; }
            assertEq(lockThrown, "lock-boom", "locks.request rejects asynchronously with thrown toString value");
            """,
            url: uniqueOrigin(prefix: "perms")
        )
        #expect(result == "ok", Comment(rawValue: result))
    }

    /// Answers are exact. The gate under test supplies the permission hierarchy.
    final class ObservablePermissionProvider: ScriptPermissionProvider {
        typealias Reply = @Sendable (ScriptPermissionState) -> Void
        private struct State {
            var answers: [ScriptPermissionKey: ScriptPermissionState] = [:]
            var queries: [ScriptPermissionKey] = []
            var prompts: [(key: ScriptPermissionKey, reply: Reply)] = []
            var observers: [UUID: @Sendable () -> Void] = [:]
        }
        private let state = Mutex(State())

        var queries: [ScriptPermissionKey] { state.withLock { $0.queries } }
        var prompts: [ScriptPermissionKey] { state.withLock { $0.prompts.map(\.key) } }
        var hasObservers: Bool { state.withLock { !$0.observers.isEmpty } }

        func permissionState(for name: String, site: String) -> ScriptPermissionState? { nil }

        func permissionState(for key: ScriptPermissionKey) -> ScriptPermissionState? {
            state.withLock {
                $0.queries.append(key)
                return $0.answers[key] ?? .prompt
            }
        }

        func requestPermission(_ request: ScriptPermissionRequest, completion: @escaping Reply) {
            state.withLock { $0.prompts.append((request.key, completion)) }
        }

        func reply(_ answer: ScriptPermissionState, to key: ScriptPermissionKey) throws {
            let reply = state.withLock { state -> Reply? in
                guard let index = state.prompts.firstIndex(where: { $0.key == key }) else { return nil }
                return state.prompts.remove(at: index).reply
            }
            let complete = try #require(reply)
            if answer != .prompt { set(answer, for: key) }
            complete(answer)
        }

        func set(_ answer: ScriptPermissionState, for key: ScriptPermissionKey) {
            let observers = state.withLock { state in
                state.answers[key] = answer
                return Array(state.observers.values)
            }
            for notify in observers { notify() }
        }

        func addPermissionObserver(_ handler: @escaping @Sendable () -> Void) -> UUID {
            let id = UUID()
            state.withLock { $0.observers[id] = handler }
            return id
        }

        func removePermissionObserver(_ token: UUID) {
            state.withLock { $0.observers[token] = nil }
        }
    }

    @Test(arguments: [
        (true, "", false, false, true),
        (false, "", false, false, false),
        (false, "midi", false, false, true),
        (false, "midi *", true, false, false),
        (true, "midi *", false, true, false),
    ])
    func midiChecksFramePolicyBeforeConsultingTheRequestingOriginsGrant(
        sameOrigin: Bool,
        allow: String,
        sandbox: Bool,
        deny: Bool,
        allowed: Bool
    ) async throws {
        let top = uniqueOrigin()
        let child = (sameOrigin ? top : uniqueOrigin()).appendingPathComponent("frame")
        let host = ObservablePermissionProvider()
        let devices = TestMIDIDevices([MIDIEndpoint(id: "a", direction: .input)])
        let key = ScriptPermissionKey(
            name: "midi",
            site: HTTPOrigin(top)!.serialized,
            origin: HTTPOrigin(child)!.serialized,
            sysex: false
        )
        host.set(.granted, for: key)
        var headers = ["Content-Type": "text/html"]
        if deny { headers["Permissions-Policy"] = "midi=()" }
        CoordinationStubProtocol.register(
            child.absoluteString,
            headers: headers,
            body: """
                <script>
                  navigator.permissions.query({ name: "midi" }).then(async s => {
                    const outcome = await navigator.requestMIDIAccess().then(a => a.inputs.size, e => e.name);
                    parent.postMessage(s.state + "/" + outcome, "*");
                  });
                </script>
                """
        )
        let result = try await runPage(
            """
            const frame = document.createElement("iframe");
            frame.allow = "\(allow)";
            if (\(sandbox)) frame.sandbox = "allow-scripts";
            frame.src = "\(child.absoluteString)";
            const reply = new Promise(resolve => onmessage = e => resolve(e.data));
            document.body.append(frame);
            document.title = await reply;
            """,
            url: top,
            session: CoordinationStubProtocol.makeSession(),
            configure: {
                $0.permissions = host
                $0.midiDevices = devices
            }
        )
        #expect(result == (allowed ? "granted/1" : "denied/NotAllowedError"))
        #expect(devices.discoveries == (allowed ? 1 : 0))
        #expect(allowed ? host.queries.contains(key) : host.queries.isEmpty)
        #expect(host.prompts.isEmpty)
    }

    @Test func midiMessageEventPreservesTheSuppliedViewAndDefaultsToNull() async throws {
        let result = try await runPage(
            """
            const data = new Uint8Array([1, 2, 3]).subarray(1);
            const e = new MIDIMessageEvent("input", {bubbles:true, cancelable:true, composed:true, data});
            assert(e instanceof Event && e instanceof MIDIMessageEvent && !e.isTrusted, "event");
            assert(e.type === "input" && e.bubbles && e.cancelable && e.composed, "event init");
            assertEq(e.data, data, "same view");
            assertEq(new MIDIMessageEvent("input").data, null, "missing data");
            assertEq(new MIDIMessageEvent("input", {data:undefined}).data, null, "undefined data");
            const desc = Object.getOwnPropertyDescriptor(MIDIMessageEvent.prototype, "data");
            assertEq(desc.set, undefined, "read only");
            assertThrowsTypeError(() => desc.get.call(new Event("input")), "receiver");
            assertThrowsTypeError(() => new MIDIMessageEvent(), "required type");
            for (const invalid of [null, [], new Int8Array(1), new Uint8ClampedArray(1), data.buffer]) {
              assertThrowsTypeError(() => new MIDIMessageEvent("input", {data:invalid}), "Uint8Array required");
            }
            """,
            url: URL(string: "https://page.test/")!
        )
        #expect(result == "ok", Comment(rawValue: result))
    }

    @Test func midiAccessRequestsReturnIndependentObjectsAndReadOptionsInDictionaryOrder() async throws {
        let site = "https://page.test"
        let host = ObservablePermissionProvider()
        host.set(.granted, for: .init(name: "midi", site: site, origin: site, sysex: true))
        let result = try await runPage(
            """
            const request = Navigator.prototype.requestMIDIAccess;
            assertEq(request.length, 0, "optional options");
            await assertRejects(request.call({}), "TypeError", "receiver");
            await assertRejects(navigator.requestMIDIAccess(1), "TypeError", "dictionary");
            const thrown = {};
            try {
              await navigator.requestMIDIAccess({get software() { throw thrown; }});
              throw new Error("missing exception");
            } catch (e) { assertEq(e, thrown, "getter exception"); }
            const calls = [];
            const first = navigator.requestMIDIAccess({
              get sysex() { calls.push("sysex"); return 1; },
              get software() { calls.push("software"); return false; }
            });
            const second = navigator.requestMIDIAccess(null);
            first.then(() => calls.push("result"));
            await Promise.resolve();
            assertEq(calls.join(), "software,sysex", "discovery is a later task");
            const [a, b] = await Promise.all([first, second]);
            assert(a instanceof MIDIAccess && b instanceof EventTarget && a !== b, "fresh access");
            assert(a.sysexEnabled && !b.sysexEnabled, "per request strength");
            assert(a.inputs instanceof MIDIInputMap && a.outputs instanceof MIDIOutputMap, "typed maps");
            assert(a.inputs !== b.inputs && a.inputs === a.inputs, "map identity");
            assertEq(a.inputs.size + a.outputs.size, 0, "no endpoints");
            await assertRejects(MIDIPort.prototype.open.call({}), "TypeError", "port receiver");
            """,
            url: URL(string: site)!,
            configure: { $0.permissions = host }
        )
        #expect(result == "ok", Comment(rawValue: result))
        #expect(host.prompts.isEmpty)
    }

    @Test func midiStatusesTrackOnlyEffectiveChangesToTheirOwnOriginAndStrength() async throws {
        let site = "https://page.test"
        let ordinary = ScriptPermissionKey(name: "midi", site: site, origin: site, sysex: false)
        let exclusive = ScriptPermissionKey(name: "midi", site: site, origin: site, sysex: true)
        let host = ObservablePermissionProvider()
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  const query = descriptor => navigator.permissions.query(descriptor);
                  Promise.all([query({name:"midi"}), query({name:"midi", sysex:1})]).then(states => {
                    document.title = states.map(s => s.name + "/" + s.state).join(",");
                    states.forEach((s, i) => s.onchange = () => document.title += "|" + i + ":" + s.state);
                  });
                </script>
                """,
            url: URL(string: site)!
        )
        defer { page.close() }
        page.permissions = host
        try await page.prepare(session: session)
        func changes() async throws -> String {
            while try await page.runDueTask(session: session) != nil {}
            return page.title
        }
        let initial = "midi/prompt,midi/prompt"
        #expect(try await changes() == initial)
        host.set(
            .granted,
            for: ScriptPermissionKey(name: "midi", site: site, origin: "https://else.test", sysex: true)
        )
        #expect(try await changes() == initial)
        host.set(.granted, for: ordinary)
        #expect(try await changes() == initial + "|0:granted")
        host.set(.granted, for: exclusive)
        let both = initial + "|0:granted|1:granted"
        #expect(try await changes() == both)
        host.set(.prompt, for: ordinary)
        #expect(try await changes() == both)
        host.set(.denied, for: ordinary)
        let blocked = both + "|0:denied|1:denied"
        #expect(try await changes() == blocked)
        host.set(.prompt, for: exclusive)
        host.set(.prompt, for: ordinary)
        let reset = blocked + "|0:prompt|1:prompt"
        #expect(try await changes() == reset)
        host.set(.granted, for: exclusive)
        let upgraded = reset + "|0:granted|1:granted"
        #expect(try await changes() == upgraded)
        page.updateProviders(mediaCapture: nil, permissions: nil)
        let detached = upgraded + "|0:prompt|1:prompt"
        #expect(try await changes() == detached)
        #expect(!host.hasObservers)
        page.updateProviders(mediaCapture: nil, permissions: host)
        #expect(try await changes() == detached + "|0:granted|1:granted")
    }

    @Test func midiRequestsShareOnlyMatchingPromptsAndDiscardLateAnswers() throws {
        let site = "https://page.test"
        let host = ObservablePermissionProvider()
        var origin = site
        var allowed = false
        let gate = ScriptPermissionGate(
            site: { site },
            origin: { origin },
            isAllowed: { _ in allowed },
            hasTransientActivation: { false },
            now: { .now }
        )
        gate.provider = host
        var answers: [String] = []
        func ask(_ label: String, sysex: Bool = false) -> ScriptPermissionState? {
            gate.resolve("midi", sysex: sysex) { answers.append("\(label):\($0)") }
        }
        func drain() {
            while gate.nextDeadline != nil { gate.deliver(before: nil) }
        }

        #expect(ask("blocked") == .denied)
        #expect(host.queries.isEmpty && host.prompts.isEmpty)
        allowed = true
        let ordinary = ScriptPermissionKey(name: "midi", site: site, origin: site, sysex: false)
        let exclusive = ScriptPermissionKey(name: "midi", site: site, origin: site, sysex: true)
        #expect(ask("first") == .prompt)
        #expect(ask("again") == .prompt)
        #expect(ask("strong", sysex: true) == .prompt)
        origin = "https://frame.test"
        let frame = ScriptPermissionKey(name: "midi", site: site, origin: origin, sysex: false)
        #expect(ask("frame") == .prompt)
        #expect(host.prompts == [ordinary, exclusive, frame])
        try host.reply(.denied, to: exclusive)
        try host.reply(.granted, to: ordinary)
        try host.reply(.prompt, to: frame)
        #expect(answers.isEmpty)
        drain()
        #expect(answers == ["strong:denied", "first:granted", "again:granted", "frame:prompt"])

        #expect(ask("retry") == .prompt)
        #expect(ask("upgrade", sysex: true) == .prompt)
        try host.reply(.denied, to: frame)
        try host.reply(.granted, to: frame.midi(sysex: true))
        drain()
        #expect(answers.suffix(2) == ["retry:denied", "upgrade:denied"])

        host.set(.prompt, for: frame)
        host.set(.prompt, for: frame.midi(sysex: true))
        #expect(ask("old") == .prompt)
        let replacement = ObservablePermissionProvider()
        gate.provider = replacement
        #expect(ask("late") == .prompt)
        #expect(replacement.prompts == [frame])
        try host.reply(.granted, to: frame)
        drain()
        #expect(answers.last == "old:denied")
        let beforeClose = answers
        gate.cancelAll()
        try replacement.reply(.granted, to: frame)
        drain()
        #expect(answers == beforeClose)
    }

    @Test func hostPermissionProviderAnswersWindowQueries() async throws {
        let provider = TestPermissionProvider([
            "geolocation": .granted, "notifications": .denied, "midi": .granted,
        ])
        let result = try await runPage(
            """
            const state = async name => (await navigator.permissions.query({ name })).state;
            assertEq(await state("geolocation"), "granted", "host answer");
            assertEq(await state("notifications"), "denied", "host answer");
            const exclusive = await navigator.permissions.query({name: "midi", sysex: true});
            assertEq(exclusive.state, "prompt", "a name-only host cannot grant SysEx");
            assertEq(await state("clipboard-read"), "prompt", "no host opinion keeps the default");
            assertEq(await state("camera"), "denied", "capture stays with the media provider");
            assertEq(await state("persistent-storage"), "prompt", "other names keep their default");
            """,
            url: URL(string: "https://example.test/")!,
            configure: { $0.permissions = provider }
        )
        #expect(result == "ok", Comment(rawValue: result))
        #expect(provider.requests.isEmpty)
    }

    @Test(arguments: [
        (ScriptPermissionState.denied, ScriptPermissionState.granted, true, "error:1", 0),
        (.prompt, .granted, true, "position:10,20", 1),
        (.prompt, .denied, true, "error:1", 1),
        (.prompt, .prompt, true, "error:1", 1),
        (.granted, .granted, false, "error:2", 0),
    ])
    func geolocationFollowsTheHostPermission(
        initial: ScriptPermissionState,
        reply: ScriptPermissionState,
        hasPosition: Bool,
        expected: String,
        prompts: Int
    ) async throws {
        let provider = TestPermissionProvider(
            ["geolocation": initial],
            reply: reply,
            repliesOnBackgroundQueue: true
        )
        let result = try await runPage(
            """
            const report = method => new Promise(resolve => {
              let returned = false;
              const done = text => resolve(returned ? text : "synchronous " + text);
              navigator.geolocation[method](
                position => done("position:" + position.coords.latitude + "," + position.coords.longitude),
                error => done("error:" + error.code)
              );
              returned = true;
            });
            const once = await report("getCurrentPosition");
            assertEq(await report("watchPosition"), once, "watchPosition matches getCurrentPosition");
            document.title = once;
            """,
            url: URL(string: "https://example.test/")!,
            configure: { page in
                page.permissions = provider
                if hasPosition {
                    page.automationSetGeolocation(
                        PageGeolocationOverride(latitude: 10, longitude: 20, accuracy: 1)
                    )
                }
            }
        )
        #expect(result == expected)
        // A dismissed prompt stays undecided, so the second call asks again.
        let requests = provider.requests
        #expect(requests.count == (reply == .prompt ? 2 * prompts : prompts))
        #expect(requests.allSatisfy { $0.name == "geolocation" && $0.site == "https://example.test" })
        #expect(requests.allSatisfy { !$0.hasTransientActivation })
    }

    /// Only the delegated location request reaches the host.
    @Test(
        arguments: [
            ("", "geolocation", "denied", [String]()),
            ("geolocation *", "geolocation", "granted", ["https://example.test"]),
            ("notifications *", "notifications", "denied", []),
        ],
        [true, false]
    )
    func framesAskTheHostInTheNameOfTheirSiteWhenThePolicyDelegates(
        request: (allow: String, name: String, expected: String, sites: [String]),
        isSandboxed: Bool
    ) async throws {
        let (allow, name, expected, sites) = request
        let provider = TestPermissionProvider([name: .prompt])
        let content = """
            <script>(async () => {
              if ("\(name)" === "notifications") await Notification.requestPermission();
              else await new Promise(done => navigator.geolocation.getCurrentPosition(done, done));
              const status = await navigator.permissions.query({ name: "\(name)" });
              parent.postMessage(status.state, "*");
            })();</script>
            """
        let address = uniqueOrigin(prefix: "frame").absoluteString
        CoordinationStubProtocol.register(address, headers: ["Content-Type": "text/html"], body: content)
        let result = try await runPage(
            """
            const frame = document.createElement("iframe");
            if (\(isSandboxed)) frame.sandbox = "allow-scripts";
            frame.allow = "\(allow)";
            frame.src = "\(address)";
            const reply = new Promise(resolve => { onmessage = event => resolve(event.data); });
            document.body.append(frame);
            document.title = await reply;
            """,
            url: URL(string: "https://example.test/")!,
            session: CoordinationStubProtocol.makeSession(),
            configure: { $0.permissions = provider }
        )
        #expect(result == expected)
        #expect(provider.requests.map(\.site) == sites)
    }

    @Test func aPageWithoutASecureContextIsRefusedWithoutAPrompt() async throws {
        let provider = TestPermissionProvider(["geolocation": .prompt, "notifications": .prompt])
        let result = try await runPage(
            """
            const located = await new Promise(resolve => navigator.geolocation.getCurrentPosition(
              () => resolve("position"), error => resolve(error.code)));
            const midi = await navigator.permissions.query({name:"midi", sysex:true});
            document.title = [isSecureContext, located, await Notification.requestPermission(), midi.state].join("|");
            """,
            url: URL(string: "http://example.test/")!,
            configure: { $0.permissions = provider }
        )
        #expect(result == "false|1|denied|denied")
        #expect(provider.requests.isEmpty)
    }

    @Test func aRequestAfterAClickReachesAHostThatIsStillAsked() {
        final class Host: ScriptPermissionProvider, Sendable {
            let asked = Mutex<[(Bool, @Sendable (ScriptPermissionState) -> Void)]>([])
            func permissionState(for name: String, site: String) -> ScriptPermissionState? { .prompt }
            func requestPermission(
                _ request: ScriptPermissionRequest,
                completion: @escaping @Sendable (ScriptPermissionState) -> Void
            ) {
                asked.withLock { $0.append((request.hasTransientActivation, completion)) }
            }
        }
        let host = Host()
        var isActive = false
        let gate = ScriptPermissionGate(
            site: { "https://example.test" },
            hasTransientActivation: { isActive },
            now: { .now }
        )
        gate.provider = host
        var decided: [String] = []
        for (label, active) in [("load", false), ("again", false), ("click", true), ("later", false)] {
            isActive = active
            #expect(gate.resolve("notifications") { decided.append("\(label):\($0)") } == .prompt)
        }
        let asked = host.asked.withLock { $0 }
        #expect(asked.map(\.0) == [false, true], "Only the click is worth asking about again.")
        for (_, reply) in asked { reply(.granted) }
        while gate.nextDeadline != nil { gate.deliver(before: .now + .seconds(1)) }
        #expect(decided == ["load:granted", "again:granted", "click:granted", "later:granted"])
    }

    @Test func cancelledPermissionRepliesNeverReachTheirContinuation() {
        let provider = TestPermissionProvider(["geolocation": .prompt])
        let gate = ScriptPermissionGate(
            site: { "https://example.test" },
            hasTransientActivation: { false },
            now: { .now }
        )
        gate.provider = provider
        var decided = 0
        #expect(gate.resolve("geolocation") { _ in decided += 1 } == .prompt)
        #expect(gate.nextDeadline != nil)

        // Closing a document cancels each of its reply queues.
        gate.cancelAll()
        #expect(gate.nextDeadline == nil)
        gate.deliver(before: .now + .seconds(1))
        #expect(decided == 0)
        #expect(provider.requests.count == 1)
    }

    @Test func originPrivateFilesPersistPerOriginAndClearOnRemove() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "opfs-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func makePersistentSession(storageDirectory: URL?) -> BrowserSession {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [CoordinationStubProtocol.self]
            return BrowserSession(configuration: configuration, storageDirectory: storageDirectory)
        }

        let originA = uniqueOrigin(prefix: "opfs-persist-a")
        let originB = uniqueOrigin(prefix: "opfs-persist-b")
        let originAString = String(originA.absoluteString.dropLast())

        CoordinationStubProtocol.register(
            "\(originA)write.js",
            headers: ["Content-Type": "application/javascript"],
            body: """
                (async () => {
                  const root = await navigator.storage.getDirectory();
                  const file = await root.getFileHandle("note.txt", { create: true });
                  const handle = await file.createSyncAccessHandle();
                  handle.write(new TextEncoder().encode("hello-opfs"));
                  handle.flush();
                  handle.close();
                  postMessage("wrote");
                })().catch(e => postMessage("err:" + e.name));
                """
        )
        let writeWorkerScript = """
            const reply = await new Promise((resolve, reject) => {
              const w = new Worker("/write.js");
              w.onmessage = e => { w.terminate(); resolve(e.data); };
              w.onerror = e => reject(new Error(e.message || "worker error"));
            });
            assertEq(reply, "wrote", "worker write");
            """

        // Session 1 (persistent): write on origin A, verify origin B cannot see it.
        let session1 = makePersistentSession(storageDirectory: dir)
        #expect(try await runPage(writeWorkerScript, url: originA, session: session1) == "ok")
        let isolated = try await runPage(
            """
            const root = await navigator.storage.getDirectory();
            let err = "";
            try { await root.getFileHandle("note.txt"); } catch (e) { err = e.name; }
            assertEq(err, "NotFoundError", "origin B isolation");
            """,
            url: originB,
            session: session1
        )
        #expect(isolated == "ok", Comment(rawValue: isolated))

        // Session 2 (new session on same profile directory): file survives restart!
        let session2 = makePersistentSession(storageDirectory: dir)
        let reloaded = try await runPage(
            """
            const root = await navigator.storage.getDirectory();
            const file = await root.getFileHandle("note.txt");
            const text = await (await file.getFile()).text();
            assertEq(text, "hello-opfs", "survives restart");
            assertEq((await navigator.storage.estimate()).usage, 10, "persisted usage");
            """,
            url: originA,
            session: session2
        )
        #expect(reloaded == "ok", Comment(rawValue: reloaded))

        // Clearing site data for origin A removes the files from disk and live sessions.
        try ScriptFileSystem.removeOrigin(storageDirectory: dir, origin: originAString)
        let session3 = makePersistentSession(storageDirectory: dir)
        let cleared = try await runPage(
            """
            const root = await navigator.storage.getDirectory();
            let err = "";
            try { await root.getFileHandle("note.txt"); } catch (e) { err = e.name; }
            assertEq(err, "NotFoundError", "removed after clear");
            assertEq((await navigator.storage.estimate()).usage, 0, "zero usage after clear");
            """,
            url: originA,
            session: session3
        )
        #expect(cleared == "ok", Comment(rawValue: cleared))

        // Private window (storageDirectory == nil): keeps files only for its own session.
        let private1 = makePersistentSession(storageDirectory: nil)
        #expect(try await runPage(writeWorkerScript, url: originA, session: private1) == "ok")
        let private2 = makePersistentSession(storageDirectory: nil)
        let privateIsolated = try await runPage(
            """
            const root = await navigator.storage.getDirectory();
            let err = "";
            try { await root.getFileHandle("note.txt"); } catch (e) { err = e.name; }
            assertEq(err, "NotFoundError", "private session not persisted");
            """,
            url: originA,
            session: private2
        )
        #expect(privateIsolated == "ok", Comment(rawValue: privateIsolated))
    }

    @Test func storageQuotaFollowsDiskAndSharedUsageEnforcesAcrossBackends() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "quota-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CoordinationStubProtocol.self]
        let session = BrowserSession(configuration: configuration, storageDirectory: dir)
        let origin = uniqueOrigin(prefix: "quota-shared")
        let originString = String(origin.absoluteString.dropLast())
        defer { ScriptStorageManager.setQuotaOverride(nil, forOrigin: originString) }

        // 1. Default quota derives from disk space (> 5 MiB) on a real volume.
        let realistic = try await runPage(
            """
            const { quota, usage } = await navigator.storage.estimate();
            assert(quota > 5 * 1024 * 1024, "expected quota > 5 MiB, got " + quota);
            assertEq(usage, 0, "initial usage");
            """,
            url: origin,
            session: session
        )
        #expect(realistic == "ok", Comment(rawValue: realistic))

        // 2. Unified estimate().usage sums OPFS + IndexedDB + Cache Storage.
        CoordinationStubProtocol.register(
            "\(origin)quota-worker.js",
            headers: ["Content-Type": "application/javascript"],
            body: """
                onmessage = async ({ data }) => {
                  try {
                    const root = await navigator.storage.getDirectory();
                    const file = await root.getFileHandle("f", { create: true });
                    const h = await file.createSyncAccessHandle();
                    h.write(new Uint8Array(data.count));
                    h.flush();
                    h.close();
                    postMessage("ok");
                  } catch (e) { postMessage(e.name); }
                };
                """
        )
        CoordinationStubProtocol.register(
            "\(origin)truncate-worker.js",
            headers: ["Content-Type": "application/javascript"],
            body: """
                onmessage = async ({ data }) => {
                  try {
                    const root = await navigator.storage.getDirectory();
                    const file = await root.getFileHandle("f", { create: true });
                    const h = await file.createSyncAccessHandle();
                    h.truncate(data.size);
                    h.flush();
                    const size = h.getSize();
                    h.close();
                    postMessage("ok:" + size);
                  } catch (e) { postMessage(e.name); }
                };
                """
        )
        let summed = try await runPage(
            """
            const writeOpfs = count => new Promise(resolve => {
              const w = new Worker("/quota-worker.js");
              w.onmessage = e => { w.terminate(); resolve(e.data); };
              w.postMessage({ count });
            });
            assertEq(await writeOpfs(10), "ok", "opfs 10");
            const afterOpfs = (await navigator.storage.estimate()).usage;
            assertEq(afterOpfs, 10, "usage after opfs");

            const db = await new Promise((resolve, reject) => {
              const req = indexedDB.open("qdb", 1);
              req.onupgradeneeded = () => req.result.createObjectStore("s");
              req.onsuccess = () => resolve(req.result);
              req.onerror = () => reject(req.error);
            });
            await new Promise((resolve, reject) => {
              const tx = db.transaction("s", "readwrite");
              tx.objectStore("s").put("hello-idb", "k1");
              tx.oncomplete = resolve;
              tx.onerror = () => reject(tx.error);
              tx.onabort = () => reject(tx.error);
            });
            const afterIdb = (await navigator.storage.estimate()).usage;
            assert(afterIdb > afterOpfs, "idb adds to usage: " + afterIdb);

            const cache = await caches.open("c1");
            await cache.put("https://example.test/item", new Response("0123456789"));
            const afterCache = (await navigator.storage.estimate()).usage;
            assert(afterCache > afterIdb, "cache adds to usage: " + afterCache);
            db.close();
            """,
            url: origin,
            session: session
        )
        #expect(summed == "ok", Comment(rawValue: summed))

        // 3. Shared quota enforces QuotaExceededError across OPFS, IDB, and Cache Storage,
        // while localStorage keeps its own independent 5 MiB limit.
        ScriptStorageManager.setQuotaOverride(256, forOrigin: originString)
        let enforced = try await runPage(
            """
            const writeOpfs = count => new Promise(resolve => {
              const w = new Worker("/quota-worker.js");
              w.onmessage = e => { w.terminate(); resolve(e.data); };
              w.postMessage({ count });
            });
            assertEq(await writeOpfs(512), "QuotaExceededError", "opfs quota");

            const db = await new Promise((resolve, reject) => {
              const req = indexedDB.open("qdb", 1);
              req.onsuccess = () => resolve(req.result);
              req.onerror = () => reject(req.error);
            });
            const idbErr = await new Promise(resolve => {
              const tx = db.transaction("s", "readwrite");
              tx.objectStore("s").put("x".repeat(512), "big");
              tx.oncomplete = () => resolve("ok");
              tx.onerror = () => resolve(tx.error?.name || "err");
              tx.onabort = () => resolve(tx.error?.name || "abort");
            });
            assertEq(idbErr, "QuotaExceededError", "idb quota");
            db.close();

            const cache = await caches.open("c1");
            let cacheErr = "ok";
            try {
              await cache.put("https://example.test/big", new Response("y".repeat(512)));
            } catch (e) { cacheErr = e.name; }
            assertEq(cacheErr, "QuotaExceededError", "cache quota");

            localStorage.setItem("independent", "z".repeat(1000));
            assertEq(localStorage.getItem("independent").length, 1000, "localStorage keeps own limit");
            """,
            url: origin,
            session: session
        )
        #expect(enforced == "ok", Comment(rawValue: enforced))

        // 4. Shrinking an OPFS file must still succeed when the origin is already over quota.
        ScriptStorageManager.setQuotaOverride(5, forOrigin: originString)
        let shrunk = try await runPage(
            """
            const truncateOpfs = size => new Promise(resolve => {
              const w = new Worker("/truncate-worker.js");
              w.onmessage = e => { w.terminate(); resolve(e.data); };
              w.postMessage({ size });
            });
            assertEq(await truncateOpfs(4), "ok:4", "shrink while over quota");
            assertEq(await truncateOpfs(0), "ok:0", "truncate to 0 while over quota");
            """,
            url: origin,
            session: session
        )
        #expect(shrunk == "ok", Comment(rawValue: shrunk))
    }

    @Test func permissionStatusUpdatesStateAndFiresChangeEvents() async throws {
        let url = uniqueOrigin(prefix: "perm-change")
        let site = HTTPOrigin(url)!.serialized
        let key = ScriptPermissionKey(name: "geolocation", site: site, origin: site, sysex: false)
        let first = ObservablePermissionProvider()
        let second = ObservablePermissionProvider()
        second.set(.granted, for: key)
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                window.events = [];
                window.ready = navigator.permissions.query({ name: "geolocation" }).then(status => {
                  window.statusObj = status;
                  status.onchange = e => window.events.push("on:" + e.type + ":" + status.state);
                  status.addEventListener("change", e => window.events.push("add:" + e.type + ":" + status.state));
                  return status.state;
                });
                </script>
                """,
            url: url
        )
        page.permissions = first
        try await page.prepare(session: session)
        let initial = try await page.automationEvaluate(
            expression: "window.ready",
            awaitPromise: true,
            returnByValue: true,
            session: session,
            timeout: .seconds(5)
        )
        #expect(initial.result.value == .string("prompt"))

        // Notification with unchanged state does not fire change.
        #expect(first.hasObservers)
        first.set(.prompt, for: key)
        _ = try await page.runDueTask(session: session, input: nil)
        let unchanged = try await page.automationEvaluate(
            expression: "window.events.join(',') + '|' + window.statusObj.state",
            awaitPromise: false,
            returnByValue: true,
            session: session,
            timeout: .seconds(5)
        )
        #expect(unchanged.result.value == .string("|prompt"))

        // State change fires both onchange and addEventListener.
        first.set(.granted, for: key)
        _ = try await page.runDueTask(session: session, input: nil)
        let granted = try await page.automationEvaluate(
            expression: "window.events.join(',') + '|' + window.statusObj.state",
            awaitPromise: false,
            returnByValue: true,
            session: session,
            timeout: .seconds(5)
        )
        #expect(granted.result.value == .string("on:change:granted,add:change:granted|granted"))

        // Swapping to a new provider with a different state fires change and detaches the old observer.
        first.set(.denied, for: key)
        _ = try await page.runDueTask(session: session, input: nil)
        page.updateProviders(mediaCapture: nil, permissions: second)
        _ = try await page.runDueTask(session: session, input: nil)
        #expect(!first.hasObservers && second.hasObservers)

        // Mutating the old provider no longer affects the page.
        first.set(.denied, for: key)
        _ = try await page.runDueTask(session: session, input: nil)
        let afterSwap = try await page.automationEvaluate(
            expression: "window.events.join(',') + '|' + window.statusObj.state",
            awaitPromise: false,
            returnByValue: true,
            session: session,
            timeout: .seconds(5)
        )
        #expect(
            afterSwap.result.value
                == .string(
                    "on:change:granted,add:change:granted,on:change:denied,add:change:denied,on:change:granted,add:change:granted|granted"
                )
        )

        page.close()
        #expect(!second.hasObservers)
    }
}
