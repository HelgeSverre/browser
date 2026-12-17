import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite struct EventInterfaceTests {
    private let url = URL(string: "https://example.org/")!

    @Test func messageAndErrorEventsExposeReadOnlyFieldsFromTheirInitializers() async {
        let worker = DedicatedWorkerRuntime()
        let result = await worker.run(
            """
            const blank = new MessageEvent("message");
            const payload = {};
            const msg = new MessageEvent("message", {data: payload, lastEventId: 7, origin: "here"});
            const failure = new ErrorEvent("error", {error: payload, lineno: -1, message: "bad"});
            const legacy = new MessageEvent("first", {origin: "other"});
            legacy.initMessageEvent("next", true, false, payload);
            msg.data = null;
            failure.message = "changed";
            blank.data === null && blank.source === null && blank.origin === "" && blank.lastEventId === "" &&
              Array.isArray(blank.ports) && Object.isFrozen(blank.ports) && blank.ports === blank.ports &&
              msg instanceof Event && msg.data === payload && msg.lastEventId === "7" && msg.origin === "here" &&
              legacy.type === "next" && legacy.bubbles && legacy.data === payload && legacy.origin === "" &&
              failure instanceof Event && failure.message === "bad" && failure.error === payload &&
              failure.filename === "" && failure.lineno === 4294967295 && failure.colno === 0
            """
        )
        #expect(result == .value("true"))
    }

    @Test func nativeEventsKeepTheirPropertiesAndLoseTrustOnlyOnSuccessfulRedispatch() async throws {
        let page = Page(
            html: """
                <script>
                  document.addEventListener("DOMContentLoaded", e => { e.note = "ready" }, { once: true });
                  document.addEventListener("DOMContentLoaded", e => {
                    try { dispatchEvent(e) }
                    catch (error) {
                      if (error.name === "InvalidStateError" && e.isTrusted)
                        addEventListener("load", () => {
                          if (dispatchEvent(e) && !e.isTrusted && e.target === window)
                            document.title = e.note;
                        });
                    }
                  }, { once: true });
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ready")
    }

    @Test func defaultEventsCaptureWithoutBubblingOrCanceling() async throws {
        let page = Page(
            html: """
                <p></p><script>
                  const node = document.querySelector("p");
                  const event = new CustomEvent("note", { detail: undefined });
                  const path = [];
                  addEventListener("note", e => path.push(e.eventPhase), true);
                  document.addEventListener("note", () => path.push("bubble"));
                  node.addEventListener("note", e => { path.push(e.eventPhase); e.preventDefault(); });
                  if (event.detail === null && !event.composed && !event.isTrusted &&
                      Object.getPrototypeOf(CustomEvent) === Event && event instanceof Event &&
                      EventTarget.prototype.dispatchEvent.call(node, event) && !event.defaultPrevented)
                    document.title = path.join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "1,2")
    }

    @Test func dispatchRejectsImpostorsAndUninitializedEvents() async throws {
        let page = Page(
            html: """
                <script>
                  const e = document.createEvent("Event");
                  const invalid = [
                    () => document.dispatchEvent(e),
                    () => document.dispatchEvent(Object.create(Event.prototype)),
                    () => document.dispatchEvent.call({}, new Event("ok")),
                    () => Event.prototype.preventDefault.call({}),
                    () => Object.getOwnPropertyDescriptor(CustomEvent.prototype, "detail").get.call(e),
                    () => new CustomEvent("bad", 3)
                  ];
                  document.title = invalid.map(check => {
                    try { check() } catch (error) { return error.name }
                  }).join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "InvalidStateError,TypeError,TypeError,TypeError,TypeError,TypeError")
    }

    @Test func workerGlobalReceivesTheOriginalEventAndCanStopFurtherListeners() async {
        let worker = DedicatedWorkerRuntime()
        let result = await worker.run(
            """
            const payload = {};
            const event = new CustomEvent("note", { detail: payload, composed: true });
            let seen = false;
            let caught = false;
            self.onerror = (message, file, line, column, error) => { caught = error === payload; return true };
            self.addEventListener("note", e => {
              seen = e === event && e.detail === payload && e.composed && e.currentTarget === self;
              e.stopImmediatePropagation();
              throw payload;
            });
            self.addEventListener("note", () => { seen = false });
            dispatchEvent(event) && self instanceof EventTarget && seen && caught
            """
        )
        #expect(result == .value("true"))
    }

    @Test func abortPreservesTheFirstReasonAcrossReentrantDispatch() async {
        let result = await DedicatedWorkerRuntime().run(
            """
            const controller = new AbortController(), signal = controller.signal;
            const order = [], reason = Symbol();
            signal.onabort = () => order.push("old");
            signal.addEventListener("abort", () => order.push("listener"));
            signal.onabort = function (event) {
              controller.abort("ignored");
              if (this === signal && event.currentTarget === signal && signal.reason === reason)
                order.push("handler");
            };
            controller.abort(reason);
            try { signal.throwIfAborted() } catch (error) { order.push(error === reason); }
            order.join()
            """
        )
        #expect(result == .value("handler,listener,true"))
    }

    @Test func abortUsesIntrinsicPrototypesAndChecksReceivers() async throws {
        let page = Page(
            html: """
                <script>
                  const Exception = DOMException, Signal = AbortSignal;
                  window.DOMException = window.AbortSignal = null;
                  const controller = new AbortController();
                  controller.abort();
                  const signal = controller.signal;
                  if (signal instanceof Signal && signal instanceof EventTarget &&
                      signal.reason instanceof Exception && signal.reason.code === Exception.ABORT_ERR)
                    document.title = [
                      () => new Signal(),
                      () => Signal.prototype.throwIfAborted.call(new EventTarget()),
                      () => controller.abort.call(signal)
                    ].every(check => {
                      try { check() } catch (e) { return e instanceof TypeError; }
                    }) ? "ok" : "invalid";
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func abortAlgorithmsDetachAndRunBeforeListeners() throws {
        final class Probe: AbortAlgorithm {
            var log: [String] = []
            func abort(reason: JSValue) { log.append(reason.description) }
            func visitReferences(_ graph: inout JSReferenceGraph) {}
        }
        let context = JSContext()
        let events = EventInterfaces(context: context)
        defer { withExtendedLifetime(events) { context.invalidate() } }
        let active = Probe()
        let detached = Probe()
        context.setHostFunction("record") { _ in
            active.log.append("event")
            return .undefined
        }
        let value = try context.evaluate(
            """
            const controller = new AbortController();
            controller.signal.onabort = record;
            controller.signal
            """
        )
        let signal = try ScriptAbortSignal.require(value, in: context)
        let foreign = JSContext()
        defer { foreign.invalidate() }
        #expect(throws: JSError.self) { try ScriptAbortSignal.require(value, in: foreign) }
        try signal.add(detached)
        try signal.add(active)
        signal.remove(detached)
        context.collectCycles()
        try context.evaluate("controller.abort(42)")
        #expect(active.log == ["42", "event"])
        #expect(detached.log.isEmpty)
        try signal.add(detached)
        #expect(detached.log == ["42"])
    }

    @Test(arguments: [
        """
        const target = new EventTarget();
        (() => {
          const detail = {};
          const event = new CustomEvent("note", { detail });
          detail.event = event;
          function listener(e) { if (e === event) track(e); }
          target.addEventListener("note", listener);
          target.dispatchEvent(event);
          target.removeEventListener("note", listener);
        })()
        """,
        """
        (() => {
          const controller = new AbortController();
          controller.signal.onabort = () => controller;
          controller.signal.addEventListener("abort", () => controller.signal);
          controller.abort(controller);
          track(controller.signal);
        })()
        """,
        """
        (() => {
          const controller = new AbortController();
          const listener = () => controller.abort();
          controller.signal.addEventListener("abort", listener, {once: true});
          track(controller.signal);
        })()
        """,
    ])
    func discardedEventReferencesReleaseCyclicValues(_ body: String) throws {
        let context = JSContext()
        let events = EventInterfaces(context: context)
        defer { withExtendedLifetime(events) { context.invalidate() } }
        weak var tracked: JSObject?
        context.setHostFunction("track") { arguments in
            if case .object(let object) = arguments.first { tracked = object }
            return .undefined
        }
        try autoreleasepool {
            _ = try context.evaluate(body)
            #expect(tracked != nil)
        }
        context.collectCycles()
        #expect(tracked == nil)
    }

    @Test func customEventRetainsIdentityThroughPropagationAndRedispatch() async throws {
        let page = Page(
            html: """
                <section></section><script>
                  const node = document.querySelector("section");
                  const detail = { phases: "" };
                  const event = new CustomEvent("pulse", { detail, bubbles: true, cancelable: true });
                  function record(e) {
                    if (e === event && e.detail === detail && e.currentTarget === this && e.target === node)
                      e.detail.phases += e.eventPhase;
                  }
                  addEventListener("pulse", record, true);
                  node.addEventListener("pulse", record);
                  document.addEventListener("pulse", record);
                  node.addEventListener("pulse", e => {
                    try { document.dispatchEvent(e); }
                    catch (error) { if (error instanceof DOMException) detail.phases += error.name; }
                    e.preventDefault();
                  });
                  if (!node.dispatchEvent(event) && event.target === node && event.currentTarget === null &&
                      event.eventPhase === Event.NONE && event.defaultPrevented &&
                      !window.dispatchEvent(event) && event.target === window)
                    document.title = detail.phases;
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "12InvalidStateError3")
    }
}
