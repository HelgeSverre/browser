import DOM
import Foundation
import Networking
import Testing

@testable import Web

@Suite struct WakeLockAndLifecycleTests {
    @Test func wakeLockIsSecureContextWindowOnly() async throws {
        let insecure = Page(
            html: """
                <script>
                  document.title = [
                    "wakeLock" in navigator,
                    "wakeLock" in Navigator.prototype,
                    typeof WakeLock,
                    typeof WakeLockSentinel
                  ].join(",");
                </script>
                """,
            url: URL(string: "http://example.org/")!
        )
        defer { insecure.close() }
        try await insecure.prepare(session: BrowserSession())
        #expect(insecure.diagnostics.isEmpty)
        #expect(insecure.title == "false,false,undefined,undefined")

        let secure = Page(
            html: """
                <script>
                  document.title = [
                    navigator.wakeLock instanceof WakeLock,
                    navigator.wakeLock === navigator.wakeLock,
                    typeof WakeLock,
                    typeof WakeLockSentinel,
                    WakeLockSentinel.prototype instanceof EventTarget,
                    WakeLock.prototype.request.length,
                    WakeLockSentinel.prototype.release.length
                  ].join(",");
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { secure.close() }
        try await secure.prepare(session: BrowserSession())
        #expect(secure.diagnostics.isEmpty)
        #expect(secure.title == "true,true,function,function,true,0,0")

        let worker = DedicatedWorkerRuntime(isSecureContext: true)
        defer { worker.terminate() }
        let workerResult = await worker.run(
            """
            [
              "wakeLock" in navigator,
              typeof WakeLock,
              typeof WakeLockSentinel
            ].join(",")
            """
        )
        #expect(workerResult == .value("false,undefined,undefined"))
    }

    @Test func constructorsBrandChecksAndAsyncRejections() async throws {
        let page = Page(
            html: """
                <script>
                  (async () => {
                    function throwsType(fn) {
                      try { fn(); return false; } catch (e) { return e instanceof TypeError; }
                    }
                    const results = [
                      throwsType(() => new WakeLock()),
                      throwsType(() => new WakeLockSentinel()),
                      throwsType(() => Object.getOwnPropertyDescriptor(Navigator.prototype, "wakeLock").get.call({})),
                      throwsType(() => Object.getOwnPropertyDescriptor(WakeLockSentinel.prototype, "released").get.call({})),
                      throwsType(() => Object.getOwnPropertyDescriptor(WakeLockSentinel.prototype, "type").get.call({})),
                      throwsType(() => Object.getOwnPropertyDescriptor(WakeLockSentinel.prototype, "onrelease").get.call({})),
                      throwsType(() => Object.getOwnPropertyDescriptor(WakeLockSentinel.prototype, "onrelease").set.call({}, () => {}))
                    ];

                    let badWakeLockReceiver = "";
                    try {
                      await WakeLock.prototype.request.call({});
                    } catch (e) { badWakeLockReceiver = e.name; }

                    let badSentinelReceiver = "";
                    try {
                      await WakeLockSentinel.prototype.release.call({});
                    } catch (e) { badSentinelReceiver = e.name; }

                    let thrownToString = "";
                    try {
                      const p = navigator.wakeLock.request({
                        toString() { throw new RangeError("bad type"); }
                      });
                      if (typeof p.then !== "function") throw new Error("not promise");
                      await p;
                    } catch (e) { thrownToString = e.name + ":" + e.message; }

                    let symbolErr = "";
                    try {
                      await navigator.wakeLock.request(Symbol("s"));
                    } catch (e) { symbolErr = e.name; }

                    let invalidEnum = "";
                    try {
                      await navigator.wakeLock.request("system");
                    } catch (e) { invalidEnum = e.name; }

                    let emptyEnum = "";
                    try {
                      await navigator.wakeLock.request("");
                    } catch (e) { emptyEnum = e.name; }

                    document.title = [
                      results.every(Boolean),
                      badWakeLockReceiver,
                      badSentinelReceiver,
                      thrownToString,
                      symbolErr,
                      invalidEnum,
                      emptyEnum
                    ].join("|");
                  })().catch(e => { document.title = "err:" + e; });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|TypeError|TypeError|RangeError:bad type|TypeError|TypeError|TypeError")
    }

    @Test func requestSucceedsWhenVisibleAndRejectsWhenHidden() async throws {
        let visible = Page(
            html: """
                <script>
                  (async () => {
                    const s1 = await navigator.wakeLock.request();
                    const s2 = await navigator.wakeLock.request(undefined);
                    const s3 = await navigator.wakeLock.request("screen");
                    document.title = [
                      s1 instanceof WakeLockSentinel,
                      s1 instanceof EventTarget,
                      s1 !== s2 && s2 !== s3,
                      s1.type, s2.type, s3.type,
                      s1.released, s2.released, s3.released,
                      s1.onrelease === null
                    ].join(",");
                  })().catch(e => { document.title = "err:" + e; });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { visible.close() }
        try await visible.prepare(session: BrowserSession())
        #expect(visible.diagnostics.isEmpty)
        #expect(visible.title == "true,true,true,screen,screen,screen,false,false,false,true")

        let hidden = Page(
            html: """
                <script>
                  navigator.wakeLock.request("screen").then(
                    () => { document.title = "unexpected"; },
                    e => { document.title = e.name; }
                  );
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { hidden.close() }
        hidden.visibility.hidden = true
        try await hidden.prepare(session: BrowserSession())
        #expect(hidden.diagnostics.isEmpty)
        #expect(hidden.title == "NotAllowedError")
    }

    @Test func releaseIsIdempotentAndDispatchesReleaseEventAsynchronously() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  window.__log = [];
                  (async () => {
                    const s = await navigator.wakeLock.request("screen");
                    s.addEventListener("release", function (e) {
                      __log.push([
                        "listener",
                        e.type,
                        e.isTrusted,
                        e.bubbles,
                        e.cancelable,
                        e.target === s,
                        this === s,
                        s.released
                      ].join(":"));
                    });
                    s.onrelease = "ignored";
                    __log.push("cleared:" + (s.onrelease === null));
                    s.onrelease = function (e) {
                      __log.push("handler:" + e.type + ":" + (this === s));
                    };
                    const p1 = s.release();
                    __log.push("sync:" + s.released);
                    const r1 = await p1;
                    const r2 = await s.release();
                    __log.push("resolved:" + (r1 === undefined) + ":" + (r2 === undefined));
                    document.title = __log.join("|");
                  })().catch(e => { document.title = "err:" + e; });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "cleared:true|sync:true|resolved:true:true")

        while try await page.runDueTask(session: session) != nil {}
        let after = try page.scripts?.context.evaluate("__log.join('|')").description
        #expect(
            after
                == "cleared:true|sync:true|resolved:true:true|listener:release:true:false:false:true:true:true|handler:release:true"
        )
    }

    @Test func visibilityHiddenAutoReleasesAllActiveSentinels() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  window.__events = [];
                  (async () => {
                    const s1 = await navigator.wakeLock.request("screen");
                    const s2 = await navigator.wakeLock.request("screen");
                    const s3 = await navigator.wakeLock.request("screen");
                    window.__s1 = s1;
                    window.__s2 = s2;
                    s1.addEventListener("release", () => __events.push("s1"));
                    s2.onrelease = () => __events.push("s2");
                    s3.addEventListener("release", () => __events.push("s3"));
                    await s3.release();
                    // Drop script reference to an active sentinel; host must still release it.
                    (await navigator.wakeLock.request("screen"))
                      .addEventListener("release", () => __events.push("s4"));
                    document.onvisibilitychange = () => {
                      __events.push("vis:" + document.visibilityState + ":" + s1.released + ":" + s2.released);
                    };
                    document.title = "ready";
                  })().catch(e => { document.title = "err:" + e; });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.title == "ready")
        let beforeHide = try page.scripts?.context.evaluate("__events.join(',')").description
        #expect(beforeHide == "s3")

        page.visibility.hidden = true
        page.updateVisibility(hidden: true)
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.diagnostics.isEmpty)

        let afterHide = try page.scripts?.context.evaluate(
            "__events.join(',') + '|' + __s1.released + ',' + __s2.released"
        ).description
        #expect(afterHide == "s3,vis:hidden:true:true,s1,s2,s4|true,true")

        // Becoming visible again allows acquiring a new sentinel.
        page.visibility.hidden = false
        page.updateVisibility(hidden: false)
        while try await page.runDueTask(session: session) != nil {}
        let reacquired = try page.scripts?.context.evaluate(
            "navigator.wakeLock.request('screen').then(s => { window.__s5 = s; return s.released; })"
        )
        _ = reacquired
        page.scripts?.checkpoint()
        let s5State = try page.scripts?.context.evaluate("__s5.type + ':' + __s5.released").description
        #expect(s5State == "screen:false")
    }

    @Test func closeReleasesActiveSentinelsAndClearsState() async throws {
        let page = Page(
            html: """
                <script>
                  (async () => {
                    window.__s = await navigator.wakeLock.request("screen");
                    document.title = "held:" + window.__s.released;
                  })();
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "held:false")

        let scripts = try #require(page.scripts)
        let wakeLock = try #require(scripts.wakeLock)
        page.close()
        #expect(scripts.wakeLock == nil)
        #expect(scripts.isClosed)
        // Calling release / visibility transition after close is a safe no-op.
        wakeLock.documentDidBecomeHidden()
    }

    @Test func documentLifecycleAttributesAndHandlers() async throws {
        let page = Page(
            html: """
                <script>
                  function throwsType(fn) {
                    try { fn(); return false; } catch (e) { return e instanceof TypeError; }
                  }
                  const div = document.createElement("div");
                  const descDiscarded = Object.getOwnPropertyDescriptor(Document.prototype, "wasDiscarded");
                  const descFreeze = Object.getOwnPropertyDescriptor(Document.prototype, "onfreeze");
                  const descResume = Object.getOwnPropertyDescriptor(Document.prototype, "onresume");
                  const brandsOK = [
                    throwsType(() => descDiscarded.get.call({})),
                    throwsType(() => descDiscarded.get.call(div)),
                    throwsType(() => descFreeze.get.call({})),
                    throwsType(() => descFreeze.set.call({}, () => {})),
                    throwsType(() => descResume.get.call(div)),
                    throwsType(() => descResume.set.call(div, () => {}))
                  ].every(Boolean);

                  const log = [];
                  document.onfreeze = function (e) { log.push("freeze:" + e.type + ":" + (this === document)); };
                  document.onresume = function (e) { log.push("resume:" + e.type + ":" + (this === document)); };
                  document.dispatchEvent(new Event("freeze"));
                  document.dispatchEvent(new Event("resume"));
                  document.onfreeze = null;
                  document.onresume = "bad";
                  document.dispatchEvent(new Event("freeze"));
                  document.dispatchEvent(new Event("resume"));

                  const other = new Document();
                  let otherFired = false;
                  other.onfreeze = () => { otherFired = true; };
                  other.dispatchEvent(new Event("freeze"));

                  document.title = [
                    document.wasDiscarded,
                    other.wasDiscarded,
                    document.onfreeze === null,
                    document.onresume === null,
                    brandsOK,
                    log.join(","),
                    otherFired
                  ].join("|");
                </script>
                """,
            url: URL(string: "http://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "false|false|true|true|true|freeze:freeze:true,resume:resume:true|true")
    }
}
