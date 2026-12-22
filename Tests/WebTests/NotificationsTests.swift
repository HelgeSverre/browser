import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite("Notifications")
struct NotificationsTests {
    @Test func windowInterfaceStaticsInheritanceAndBrandChecks() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  function throwsTypeError(fn) {
                    try { fn(); return false; } catch (e) { return e instanceof TypeError; }
                  }
                  (async () => {
                    const checks = [
                      typeof Notification === "function",
                      Notification.length === 1,
                      Notification.prototype instanceof EventTarget,
                      Notification.permission === "default",
                      Notification.maxActions === 0,
                      typeof Notification.requestPermission === "function",
                      throwsTypeError(() => Notification("no-new")),
                      throwsTypeError(() => new Notification()),
                      throwsTypeError(() => { "use strict"; Notification.permission = "granted"; }),
                      throwsTypeError(() => { "use strict"; Notification.maxActions = 2; }),
                    ];
                    const n = new Notification("hello");
                    checks.push(n instanceof Notification, n instanceof EventTarget);

                    const getters = [
                      "title", "dir", "lang", "body", "tag", "image", "icon", "badge",
                      "vibrate", "timestamp", "renotify", "silent", "requireInteraction",
                      "data", "actions", "onclick", "onshow", "onerror", "onclose",
                    ];
                    for (const name of getters) {
                      const desc = Object.getOwnPropertyDescriptor(Notification.prototype, name);
                      checks.push(throwsTypeError(() => desc.get.call({})));
                      if (desc.set) {
                        checks.push(throwsTypeError(() => desc.set.call({}, null)));
                      }
                    }
                    checks.push(throwsTypeError(() => Notification.prototype.close.call({})));
                    n.close();

                    const perm = await navigator.permissions.query({ name: "notifications" });
                    checks.push(perm.state === "prompt");

                    document.title = checks.every(Boolean) ? "ok" : "fail:" + checks.join(",");
                  })();
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func constructorDefaultsValidationURLResolutionAndDataIsolation() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  function errorName(fn) {
                    try { fn(); return "none"; } catch (e) { return e && e.name ? e.name : String(e); }
                  }
                  const before = Date.now();
                  const empty = new Notification("plain");
                  const after = Date.now();
                  empty.close();

                  const payload = { nested: { count: 1 } };
                  const full = new Notification("alert", {
                    actions: [{ action: "open", title: "Open", icon: "a.png" }],
                    badge: "/badge.png",
                    body: "details",
                    data: payload,
                    dir: "rtl",
                    icon: "icons/note.png",
                    image: "https://cdn.example.test/banner.png",
                    lang: "en-US",
                    renotify: true,
                    requireInteraction: true,
                    silent: false,
                    tag: "updates",
                    timestamp: 1700000000123.9,
                    vibrate: [200, 100, 200],
                  });
                  payload.nested.count = 99;
                  full.close();

                  const badURL = new Notification("u", { icon: "http://[invalid" });
                  badURL.close();

                  const order = [];
                  const ordered = new Notification("order", {
                    get vibrate() { order.push("vibrate"); return [1]; },
                    get body() { order.push("body"); return "b"; },
                    get tag() { order.push("tag"); return "t"; },
                    get dir() { order.push("dir"); return "ltr"; },
                    get actions() { order.push("actions"); return []; },
                    get data() { order.push("data"); return null; },
                  });
                  ordered.close();

                  const checks = [
                    empty.title === "plain",
                    empty.dir === "auto",
                    empty.lang === "",
                    empty.body === "",
                    empty.tag === "",
                    empty.icon === "",
                    empty.badge === "",
                    empty.image === "",
                    empty.silent === false,
                    empty.renotify === false,
                    empty.requireInteraction === false,
                    empty.data === null,
                    empty.timestamp >= before && empty.timestamp <= after,
                    Object.isFrozen(empty.actions) && empty.actions.length === 0,
                    empty.actions === empty.actions,
                    Object.isFrozen(empty.vibrate) && empty.vibrate.length === 0,
                    empty.vibrate === empty.vibrate,

                    full.title === "alert",
                    full.dir === "rtl",
                    full.lang === "en-US",
                    full.body === "details",
                    full.tag === "updates",
                    full.badge === "https://example.test/badge.png",
                    full.icon === "https://example.test/app/icons/note.png",
                    full.image === "https://cdn.example.test/banner.png",
                    full.renotify === true,
                    full.requireInteraction === true,
                    full.silent === false,
                    full.timestamp === 1700000000123,
                    full.data.nested.count === 1,
                    full.data === full.data,
                    full.actions.length === 0,
                    full.vibrate.join(",") === "200,100,200",
                    Object.isFrozen(full.vibrate) && full.vibrate === full.vibrate,

                    badURL.icon === "",
                    new Notification("num", { vibrate: 150 }).vibrate.join(",") === "150",
                    errorName(() => new Notification("x", { dir: "sideways" })) === "TypeError",
                    errorName(() => new Notification("x", { silent: true, vibrate: [100] })) === "TypeError",
                    errorName(() => new Notification("x", { silent: true, vibrate: [] })) === "TypeError",
                    errorName(() => new Notification("x", { renotify: true })) === "TypeError",
                    errorName(() => new Notification("x", { renotify: true, tag: "" })) === "TypeError",
                    errorName(() => new Notification("x", { data: () => {} })) === "DataCloneError",
                    errorName(() => new Notification("x", "not-an-object")) === "TypeError",
                    order.join(",") === "actions,body,data,dir,tag,vibrate",
                  ];
                  document.title = checks.every(Boolean) ? "ok" : "fail:" + checks.join(",");
                </script>
                """,
            url: URL(string: "https://example.test/app/index.html")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func errorEventIsQueuedAsynchronouslyAndCloseCancelsItIdempotently() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  const log = [];
                  const n = new Notification("unpermitted");
                  n.onerror = e => {
                    log.push("onerror", e.type, e.target === n, e.bubbles, e.cancelable, e.isTrusted);
                  };
                  n.addEventListener("error", () => {
                    log.push("listener");
                    document.title = log.join("|");
                  });
                  const cancelled = new Notification("cancelled");
                  cancelled.onerror = () => log.push("cancelled-error");
                  cancelled.close();
                  cancelled.close();
                  log.push("sync");
                  queueMicrotask(() => log.push("microtask"));
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "sync|microtask|onerror|error|true|false|false|true|listener")
    }

    @Test func requestPermissionPromiseDeprecatedCallbackAndInvalidCallback() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  (async () => {
                    const log = [];
                    const p1 = Notification.requestPermission();
                    log.push("sync");
                    const r1 = await p1;
                    log.push("r1:" + r1);

                    const r2 = await Notification.requestPermission(value => log.push("cb:" + value));
                    log.push("r2:" + r2);

                    let rejectedType = "";
                    try {
                      await Notification.requestPermission(42);
                    } catch (e) {
                      rejectedType = e.name;
                    }
                    log.push("bad:" + rejectedType);
                    document.title = log.join("|");
                  })();
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "sync|r1:default|cb:default|r2:default|bad:TypeError")
    }

    @Test(arguments: [
        (ScriptPermissionState.granted, "granted", "silent"),
        (.denied, "denied", "error"),
        (.prompt, "default", "error"),
    ])
    func requestPermissionAsksTheHostAndReflectsItsAnswer(
        reply: ScriptPermissionState,
        permission: String,
        shown: String
    ) async throws {
        let provider = TestPermissionProvider(
            ["notifications": .prompt],
            reply: reply,
            repliesOnBackgroundQueue: true
        )
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  (async () => {
                    const log = [Notification.permission];
                    log.push(await Notification.requestPermission());
                    log.push(await new Promise(resolve => Notification.requestPermission(resolve)));
                    log.push(Notification.permission);
                    log.push((await navigator.permissions.query({ name: "notifications" })).state);
                    const note = new Notification("note");
                    let outcome = "silent";
                    note.onerror = () => { outcome = "error"; };
                    await new Promise(resolve => setTimeout(resolve, 0));
                    log.push(outcome);
                    document.title = log.join("|");
                  })();
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        page.permissions = provider
        defer { page.close() }
        try await page.prepare(session: session)
        try await waitForResult(on: page, session: session) { $0.title.hasPrefix("default|") }
        #expect(page.diagnostics.isEmpty)
        let state = reply == .prompt ? "prompt" : permission
        #expect(page.title == "default|\(permission)|\(permission)|\(permission)|\(state)|\(shown)")
        // Only an undecided permission is asked for again.
        let requests = provider.requests
        #expect(requests.count == (reply == .prompt ? 2 : 1))
        #expect(requests.allSatisfy { $0.name == "notifications" && $0.origin == "https://example.test" })
        #expect(requests.allSatisfy { !$0.hasTransientActivation })
    }

    @Test func dedicatedWorkerExposesNotificationWithoutRequestPermission() async {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let result = await worker.run(
            """
            let silentReads = 0;
            const opts = {
              body: "hi",
              data: { k: 1 },
              get silent() { silentReads++; return false; }
            };
            const n = new Notification("worker-note", opts);
            const ok =
              typeof Notification === "function" &&
              n instanceof EventTarget &&
              Notification.permission === "default" &&
              Notification.maxActions === 0 &&
              !("requestPermission" in Notification) &&
              Notification.requestPermission === undefined &&
              silentReads === 1 &&
              n.title === "worker-note" &&
              n.body === "hi" &&
              n.data.k === 1;
            n.close();
            ok
            """
        )
        #expect(result == .value("true"))
    }

    @Test func teardownCancelsPendingTasksWithoutFiring() throws {
        let context = JSContext()
        let events = EventInterfaces(context: context)
        let timers = ScriptTimers(now: { .now })
        defer { withExtendedLifetime(events) { context.invalidate() } }
        ScriptNotifications.install(in: context, events: events, timers: timers, isWindow: true)
        try context.evaluate(
            """
            var fired = false;
            var cbFired = false;
            const n = new Notification("closing");
            n.onerror = () => { fired = true; };
            Notification.requestPermission(() => { cbFired = true; });
            """
        )
        timers.cancelAll()
        #expect(timers.nextDeadline == nil)
        while timers.isDue { try timers.runNext(in: context) }
        #expect(try context.evaluate("fired").description == "false")
        #expect(try context.evaluate("cbFired").description == "false")
    }
}
