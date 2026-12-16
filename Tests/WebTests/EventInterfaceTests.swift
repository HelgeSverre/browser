import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite struct EventInterfaceTests {
    private let url = URL(string: "https://example.org/")!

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
            self.addEventListener("note", e => {
              seen = e === event && e.detail === payload && e.composed && e.currentTarget === self;
              e.stopImmediatePropagation();
            });
            self.addEventListener("note", () => { seen = false });
            dispatchEvent(event) && self instanceof EventTarget && seen
            """
        )
        #expect(result == .value("true"))
    }

    @Test func removedListenerReleasesAnEventWithCyclicDetail() throws {
        let context = JSContext()
        let events = EventInterfaces(context: context)
        defer { withExtendedLifetime(events) { context.invalidate() } }
        weak var delivered: JSObject?
        context.setHostFunction("track") { arguments in
            if case .object(let object) = arguments.first { delivered = object }
            return .undefined
        }
        try autoreleasepool {
            _ = try context.evaluate(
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
                """
            )
            #expect(delivered != nil)
        }
        context.collectCycles()
        #expect(delivered == nil)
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
