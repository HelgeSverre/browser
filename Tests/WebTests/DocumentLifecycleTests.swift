import DOM
import Foundation
import Layout
import Networking
import Synchronization
import Testing

@testable import Web

@Suite struct DocumentLifecycleTests {
    private let session = BrowserSession()

    private func open(
        _ html: String,
        options: PageAutomationOptions = PageAutomationOptions(),
        viewport: CGSize? = nil,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) async throws -> Page {
        let page = Page(html: html, url: URL(string: "https://example.org/")!)
        page.applyAutomationOptions(options)
        try await page.prepare(
            session: session,
            viewport: viewport.map { LayoutViewport(size: $0, scale: 1) },
            now: now
        )
        #expect(page.diagnostics.isEmpty)
        return page
    }

    /// The value of an expression, or of the promise it gives, as text.
    private func value(_ expression: String, in page: Page) async throws -> String? {
        let outcome = try await page.automationEvaluate(
            expression: "Promise.resolve(\(expression)).then(String)",
            awaitPromise: true,
            returnByValue: true,
            session: session,
            timeout: eventWaitLimit
        )
        guard case .string(let text) = outcome.result.value else { return nil }
        return text
    }

    /// HTML §7.4.2.4 fires pagehide, visibilitychange and unload in this order, inner documents first.
    @Test func loadingRevealsADocumentAndUnloadingHidesIt() async throws {
        let page = try await open(
            """
            <body onpageshow="log.push('attribute')"><script>
              var log = [];
              const note = event => log.push([event.type, event.target === document, event.persisted,
                event instanceof PageTransitionEvent, event.bubbles, event.cancelable,
                document.visibilityState].join());
              addEventListener("load", note);
              addEventListener("pageshow", note);
              onpageswap = note;
              onpagehide = note;
              document.onvisibilitychange = note;
              onunload = event => { note(event); alert("never shown"); };
            </script>
            <iframe srcdoc="<script>onunload = () => parent.log.push('inner')</script>"></iframe>
            """
        )
        defer { page.close() }
        #expect(
            try await value("log.splice(0).join(' ')", in: page)
                == "load,true,,false,false,false,visible attribute pageshow,true,false,true,true,true,visible"
        )
        page.unload(session: session)
        let last = try await value("log.join(' ')", in: page)
        #expect(
            last
                == "inner pagehide,true,false,true,true,true,visible "
                + "visibilitychange,true,,false,true,false,hidden unload,true,,false,false,false,hidden"
        )
    }

    @Test(arguments: [
        ("onbeforeunload = () => undefined", 0), ("onbeforeunload = () => false", 1),
        ("addEventListener('beforeunload', event => event.preventDefault())", 1),
        ("addEventListener('beforeunload', event => { event.returnValue = 'stay' })", 1),
    ])
    func unloadingAsksOnlyWhenAListenerWantsTo(script: String, prompts: Int) async throws {
        let requests = Mutex<[PageDialogKind]>([])
        let options = PageAutomationOptions(dialogHandler: { request in
            requests.withLock { $0.append(request.kind) }
            return PageDialogResponse(accept: false)
        })
        let page = try await open("<script>\(script)</script>", options: options)
        defer { page.close() }
        // Without an interaction the document cannot hold the user back.
        #expect(page.confirmUnload(session: session))
        page.windowDocument.notifyActivation(
            .key(KeyboardEventDetails(key: "a", code: "KeyA"), down: true),
            at: page.frameClock()
        )
        #expect(page.confirmUnload(session: session, prompting: false))
        #expect(page.confirmUnload(session: session) == (prompts == 0))
        #expect(requests.withLock { $0 } == Array(repeating: .beforeunload, count: prompts))
    }

    /// Nothing cancels these scripts from outside, and other realms and microtasks run some of them.
    @Test(arguments: [
        "onunload = spin", "onbeforeunload = spin",
        "frames[0].onunload = frames[0].eval('() => parent.spin()')",
        """
        onunload = () => {
          const frame = document.createElement("iframe");
          document.body.append(frame);
          frame.contentWindow.eval("while (true) {}");
        }
        """,
        "onunload = () => { Promise.resolve().then(spin); }",
    ])
    func endlessScriptsCannotKeepADocument(script: String) async throws {
        let page = try await open(
            """
            <body><iframe></iframe><script>
              function spin() { while (true) {} }
              \(script);
              addEventListener("unload", () => { document.title = "left"; });
            </script>
            """
        )
        defer { page.close() }
        let start = ContinuousClock.now
        #expect(page.confirmUnload(session: session, within: .milliseconds(50)))
        page.unload(session: session, within: .milliseconds(50))
        #expect(ContinuousClock.now - start >= .milliseconds(50))
        #expect(page.title == "left")
    }

    @Test func unloadingCannotReenterThroughAPendingRejection() async throws {
        let page = try await open(
            """
            <title>leaving</title><script>
              onunload = () => {
                onunhandledrejection = () => { document.title = "reentered"; };
                Promise.reject();
              };
            </script>
            """
        )
        page.unload(session: session)
        #expect(page.title == "leaving")
        #expect(page.nextTaskDeadline != nil)
        page.close()
        #expect(page.nextTaskDeadline == nil)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func waitingForAnAnswerTakesNoTimeFromTheListeners() async throws {
        let options = PageAutomationOptions(dialogHandler: { _ in
            Thread.sleep(forTimeInterval: 0.6)
            return PageDialogResponse(accept: true)
        })
        let page = try await open(
            """
            <script>onbeforeunload = () => false</script>
            <iframe srcdoc="<script>onbeforeunload = () => {
              for (let i = 0; i < 2000; i++);
              parent.document.title = 'asked';
            }</script>"></iframe>
            """,
            options: options
        )
        defer { page.close() }
        page.windowDocument.notifyActivation(
            .key(KeyboardEventDetails(key: "a", code: "KeyA"), down: true),
            at: page.frameClock()
        )
        #expect(page.confirmUnload(session: session, within: .milliseconds(500)))
        #expect(page.title == "asked")
    }

    @Test func documentEventsHaveTheirInterfaces() async throws {
        let page = try await open(
            """
            <body><script>
              const seen = [];
              const check = (label, valid) => { if (!valid) seen.push(label); };
              const before = document.createEvent("BeforeUnloadEvent");
              before.initEvent("beforeunload", false, true);
              check("initial", before.returnValue === "" && before instanceof Event);
              onbeforeunload = () => 7;
              dispatchEvent(before);
              check("handler", before.returnValue === "7" && before.defaultPrevented);
              const plain = new Event("beforeunload", { cancelable: true });
              dispatchEvent(plain);
              check("plain", !plain.defaultPrevented && plain.returnValue === true);
              try { new BeforeUnloadEvent("beforeunload"); check("constructor"); } catch (error) {
                check("constructor", error instanceof TypeError);
              }
              const transition = new PageTransitionEvent("x", { persisted: 1 });
              check("transition", transition.persisted === true &&
                new PageTransitionEvent("x").persisted === false &&
                Object.getPrototypeOf(PageTransitionEvent.prototype) === Event.prototype &&
                Object.hasOwn(PageTransitionEvent.prototype, "persisted") &&
                !Object.hasOwn(transition, "persisted"));
              const swap = new PageSwapEvent("swap", { activation: navigation.activation, bubbles: true });
              const reveal = new PageRevealEvent("reveal");
              const view = document.startViewTransition();
              check("view", new PageRevealEvent("x", { viewTransition: view }).viewTransition === view &&
                new PageSwapEvent("x", { viewTransition: view }).viewTransition === view);
              check("swap", swap instanceof Event && !swap.isTrusted && swap.bubbles &&
                swap.activation === navigation.activation && new PageSwapEvent("x").activation === null &&
                swap.viewTransition === null);
              check("reveal", reveal instanceof Event && reveal.viewTransition === null &&
                !("activation" in reveal) && !Object.hasOwn(reveal, "viewTransition"));
              try { new PageSwapEvent("x", { activation: {} }); check("activation type"); }
              catch (error) { check("activation type", error instanceof TypeError); }
              try { new PageRevealEvent("x", { viewTransition: {} }); check("transition type"); }
              catch (error) { check("transition type", error instanceof TypeError); }
              check("beforeUnloadProto",
                Object.getPrototypeOf(BeforeUnloadEvent.prototype) === Event.prototype &&
                Object.hasOwn(BeforeUnloadEvent.prototype, "returnValue") &&
                !Object.hasOwn(before, "returnValue"));
              check("onLineProto",
                Object.hasOwn(Navigator.prototype, "onLine") && !Object.hasOwn(navigator, "onLine"));
              const violation = new SecurityPolicyViolationEvent("x",
                { blockedURI: "inline", statusCode: 65537, lineNumber: 4, disposition: "report" });
              check("violation", violation.blockedURI === "inline" && violation.statusCode === 1 &&
                violation.lineNumber === 4 && violation.disposition === "report" && violation.sample === "" &&
                new SecurityPolicyViolationEvent("x").disposition === "enforce");
              try { new SecurityPolicyViolationEvent("x", { disposition: "other" }); check("enum"); }
              catch (error) { check("enum", error instanceof TypeError); }
              const state = {};
              const pop = new PopStateEvent("x", { state });
              check("pop", pop.state === state && !pop.hasUAVisualTransition &&
                new PopStateEvent("x").state === null);
              document.title = seen.join() || "clean";
            </script>
            """
        )
        defer { page.close() }
        #expect(page.title == "clean")
    }

    /// HTML §8.1.8.2.1. The body gives its window access to these handlers.
    @Test func bodyReflectsTheHandlersOfItsWindow() async throws {
        let page = try await open(
            """
            <body onoffline="document.title += event.type" onpagereveal="document.title += event.type">
            <p onoffline="0"></p><script>
              const body = document.body;
              const parsed = window.onoffline === body.onoffline && typeof onoffline === "function";
              dispatchEvent(new Event("offline"));
              dispatchEvent(new Event("pagereveal"));
              window.onpagereveal = null;
              window.onpageswap = function(event) {
                if (this === window && event.currentTarget === window) document.title += event.type;
              };
              dispatchEvent(new Event("pageswap"));
              body.onpageswap = null;
              dispatchEvent(new Event("pageswap"));
              const handler = () => {};
              body.onpagehide = handler;
              const set = window.onpagehide === handler;
              body.onpagehide = null;
              const handlers = ["onbeforeunload", "onpageshow", "onpagehide", "ononline", "onoffline",
                                "onpagereveal", "onpageswap"];
              const placed = handlers.every(name =>
                Object.hasOwn(window, name) &&
                Object.hasOwn(HTMLBodyElement.prototype, name) &&
                Object.hasOwn(HTMLFrameSetElement.prototype, name) &&
                !(name in HTMLElement.prototype) &&
                !(name in Document.prototype));
              document.title += [parsed, set, window.onpagehide, placed,
                "onoffline" in document.querySelector("p"),
                "onreadystatechange" in document, "onscrollend" in body, "ontouchstart" in window].join();
            </script>
            """
        )
        defer { page.close() }
        #expect(page.title == "offlinepagerevealpageswaptrue,true,,true,false,true,true,false")
    }

    @Test func overridesOfTheNavigatorNotifyTheWindow() async throws {
        let now = ContinuousClock.now
        let page = try await open(
            """
            <script>
              const log = [];
              for (const type of ["online", "offline"])
                window["on" + type] = () => log.push(type + navigator.onLine);
              onlanguagechange = () => log.push(navigator.language);
            </script>
            """,
            now: { now }
        )
        defer { page.close() }
        page.automationSetOffline(true)
        page.automationSetOffline(true)
        while try await page.runDueTask(session: session) != nil {}
        #expect(try await value("log.splice(0)", in: page) == "offlinefalse")
        page.automationSetOffline(false)
        page.automationSetUserAgent(nil, acceptLanguage: "nb-NO,en;q=0.8")
        page.automationSetUserAgent(nil, acceptLanguage: "nb-NO,en;q=0.8")
        while try await page.runDueTask(session: session) != nil {}
        let expected = NetworkStatus.shared.isOnline ? "onlinetrue,nb-NO" : "nb-NO"
        #expect(try await value("log", in: page) == expected)
    }

    @Test func revealWaitsForVisibilityAndSurvivesFrameCancellation() async throws {
        let clock = Mutex(ContinuousClock.now)
        let page = Page(
            html: """
                <script>
                  let log = "";
                  onpagereveal = () => { log += document.visibilityState; };
                  onpageswap = e => { log += e.activation === null ? " private" : " exposed"; };
                  document.onvisibilitychange = () => cancelAnimationFrame(requestAnimationFrame(() => {}));
                </script>
                """,
            url: URL(string: "https://other.test/")!
        )
        defer { page.close() }
        page.visibility.hidden = true
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        func advance() async throws {
            clock.withLock { $0 += .milliseconds(100) }
            while try await page.runDueTask(session: session) != nil {}
        }
        try await advance()
        #expect(try await value("log", in: page) == "")
        for hidden in [false, true, false] {
            page.updateVisibility(hidden: hidden)
            try await advance()
            try await advance()
        }
        #expect(try await value("log", in: page) == "visible")
        let destination = try await open("<p>next")
        defer { destination.close() }
        page.unload(session: session, replacingWith: destination)
        #expect(try await value("log", in: page) == "visible private")
    }

    @Test func scrollingEndsOnceItsPositionSettles() async throws {
        let clock = Mutex(ContinuousClock.now)
        let page = try await open(
            """
            <style>body { height: 4000px } #box { height: 50px; overflow: auto } p { height: 500px }</style>
            <div id="box"><p></p></div>
            <script>
              const log = [];
              const box = document.getElementById("box");
              document.addEventListener("scrollend", event => log.push("document" + event.bubbles));
              box.onscrollend = event => log.push("box" + event.bubbles);
              function move() {
                scrollTo(0, 40);
                scrollTo(0, 90);
                box.scrollTop = 30;
                return "moved";
              }
            </script>
            """,
            viewport: CGSize(width: 300, height: 200),
            now: { clock.withLock { $0 } }
        )
        defer { page.close() }
        #expect(try await value("move()", in: page) == "moved")
        while try await page.runDueTask(session: session) != nil {}
        #expect(try await value("log.join(',')", in: page) == "")
        clock.withLock { $0 += .milliseconds(100) }
        while try await page.runDueTask(session: session) != nil {}
        #expect(try await value("log.sort()", in: page) == "boxfalse,documenttrue")
    }

    @Test func aLineBreakSplitOverTwoWritesCountsOnce() async throws {
        let page = try await open(
            """
            <body><script>
              document.write("<p>a\\r");
              document.write("\\nb\\r");
              document.write("\\r\\nc</p>");
              document.title = JSON.stringify(document.querySelector("p").textContent);
            </script>
            """
        )
        defer { page.close() }
        #expect(page.title == #""a\nb\n\nc""#)
    }

    /// CSP §5.5 reports to the element, or to its document when the element has left it.
    @Test func blockedContentReportsItsPolicy() async throws {
        let now = ContinuousClock.now
        let page = Page(
            html: """
                <meta http-equiv="Content-Security-Policy"
                  content="script-src 'nonce-a' 'report-sample'; connect-src 'none'">
                <script nonce="a">
                  const log = [];
                  document.onsecuritypolicyviolation = event => log.push([event.target.nodeName,
                    event.effectiveDirective, event.violatedDirective, event.blockedURI, event.sample,
                    event.disposition, event.bubbles && event.composed,
                    event instanceof SecurityPolicyViolationEvent].join());
                </script>
                <p onclick="first()"></p>
                <script>second()</script>
                <script nonce="a">fetch("https://other.example/x#part").catch(() => {})</script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { now })
        while try await page.runDueTask(session: session) != nil {}
        let reported = try await value("log.join(' ')", in: page)
        #expect(
            reported == "P,script-src-attr,script-src-attr,inline,first(),enforce,true,true "
                + "SCRIPT,script-src-elem,script-src-elem,inline,second(),enforce,true,true "
                + "#document,connect-src,connect-src,https://other.example/x,,enforce,true,true"
        )
    }

    @Test func windowAndDocumentDescribeThePage() async throws {
        let page = try await open(
            """
            <body><form name="twin"></form><p id="twin"></p><p name="ignored"></p><script>
              const seen = [];
              const check = (label, valid) => { if (!valid) seen.push(label); };
              check("isolation", crossOriginIsolated === false && originAgentCluster === true);
              status = 5;
              check("status", status === "5");
              check("bars", [locationbar, menubar, personalbar, scrollbars, statusbar, toolbar]
                .every(bar => bar instanceof BarProp && bar.visible));
              check("external", external instanceof External && external.AddSearchProvider() === undefined);
              toolbar = 1;
              check("replaceable", toolbar === 1);

              const all = document.all;
              check("undetectable", typeof all === "undefined" && !all && all == null && null == all &&
                all !== undefined && (all ?? 1) === all && all === document.all);
              check("indexed", all.length === document.getElementsByTagName("*").length &&
                all[0] === document.documentElement && all("0") === all[0] && all.item("0") === all[0]);
              check("named", all.twin.length === 2 && all.namedItem("twin")[0] === document.forms[0] &&
                all("ignored") === null && all.missing === undefined);
              check("tag", String(all) === "[object HTMLAllCollection]" && [...all].length === all.length);

              check("applets", document.applets instanceof HTMLCollection && !document.applets.length);
              check("root", document.rootElement === null);
              const svg = new DOMParser().parseFromString(
                "<svg xmlns='http://www.w3.org/2000/svg'/>", "image/svg+xml");
              check("svg root", svg.rootElement === svg.documentElement && svg.rootElement);
              check("registry", document.customElementRegistry === customElements &&
                svg.customElementRegistry === null);

              const { timeline } = document;
              const early = timeline.currentTime;
              const later = new DocumentTimeline({ originTime: -1000 });
              check("timeline", timeline === document.timeline && timeline instanceof AnimationTimeline &&
                early >= 0 && later.currentTime - early >= 1000 && svg.timeline.currentTime === null);

              const isObject = value => typeof value === "function" && value.FILTER_SKIP === 3;
              check("filter", isObject(NodeFilter) &&
                !Object.getOwnPropertyDescriptor(window, "NodeFilter").enumerable);
              for (const run of [() => NodeFilter(), () => new NodeFilter(), () => new TimeRanges(),
                                 () => new WebGLObject(), () => new GeolocationPosition()]) {
                try { run(); check(String(run)); } catch (error) { check(String(run), error instanceof TypeError); }
              }
              check("webgl", Object.getPrototypeOf(WebGLTexture) === WebGLObject &&
                Object.getPrototypeOf(WebGLActiveInfo) !== WebGLObject);
              const ranges = document.createElement("video").buffered;
              check("ranges", ranges instanceof TimeRanges && ranges.length === 0);
              document.title = seen.join() || "clean";
            </script>
            """
        )
        defer { page.close() }
        #expect(page.title == "clean")
    }

    @Test func positionsHaveInterfaces() async throws {
        let page = try await open(
            "<p>",
            options: PageAutomationOptions(
                geolocation: PageGeolocationOverride(latitude: 60, longitude: 5, accuracy: 8)
            )
        )
        defer { page.close() }
        let script = """
            new Promise(resolve => navigator.geolocation.getCurrentPosition(resolve)).then(position => {
              const { coords } = position;
              const json = JSON.parse(JSON.stringify(position));
              return [position instanceof GeolocationPosition, coords instanceof GeolocationCoordinates,
                coords === position.coords, Object.keys(position).length, coords.latitude, coords.altitude,
                json.coords.longitude, json.coords.speed, json.timestamp === position.timestamp].join();
            })
            """
        #expect(try await value(script, in: page) == "true,true,true,0,60,,5,,true")
    }

    @Test func windowActionsPrintFocusGeometryAndCrossOriginProxy() async throws {
        let page = try await open(
            """
            <body onbeforeprint="log.push('attr-before')" onafterprint="log.push('attr-after')">
            <iframe sandbox="allow-scripts" srcdoc="<script>0</script>"></iframe>
            <script>
              const log = [];
              addEventListener("beforeprint", e => log.push("before:" + e.bubbles + ":" + e.cancelable));
              addEventListener("afterprint", e => log.push("after:" + e.bubbles + ":" + e.cancelable));
              const printRet = print();
              const focusRet = focus();
              const blurRet = blur();
              frames[0].focus();
              frames[0].blur();

              const coerced = [];
              const num = label => ({ valueOf() { coerced.push(label); return 12; } });
              let missing = 0;
              let threw = false;
              const sentinel = {};
              for (const name of ["moveTo", "moveBy", "resizeTo", "resizeBy"]) {
                if (window[name].length !== 2) log.push("len:" + name);
                try { window[name](1); } catch (e) { if (e instanceof TypeError) missing++; }
                if (window[name](num(name + "0"), num(name + "1")) !== undefined) log.push("ret:" + name);
              }
              try { moveTo({ valueOf() { throw sentinel; } }, 1); }
              catch (e) { threw = e === sentinel; }
              document.title = [
                print.length, focus.length, blur.length, stop.length,
                printRet === undefined && focusRet === undefined && blurRet === undefined,
                missing, threw, coerced.length, log.join(",")
              ].join("|");
            </script>
            """
        )
        defer { page.close() }
        #expect(
            page.title
                == "0|0|0|0|true|4|true|8|attr-before,before:false:false,attr-after,after:false:false"
        )
    }

    @Test func reportErrorDispatchesCancelableErrorEventAndLogsOnlyWhenUncanceled() async throws {
        let page = Page(
            html: """
                <script>
                  const log = [];
                  let missing = false;
                  try { reportError(); } catch (e) { missing = e instanceof TypeError; }
                  const first = new TypeError("logged");
                  const second = new RangeError("handled");
                  let nested = false;
                  addEventListener("error", event => {
                    log.push([event instanceof ErrorEvent, event.cancelable,
                      event.error === first, event.error === second, event.message].join());
                    if (event.error === first && !nested) {
                      nested = true;
                      reportError("reentrant");
                    }
                    if (event.error === second) event.preventDefault();
                  });
                  reportError(first);
                  reportError(second);
                  document.title = [reportError.length, missing, log.length, log[0], log[1]].join("|");
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(
            page.title
                == "1|true|2|true,true,true,false,TypeError: logged|true,true,false,true,RangeError: handled"
        )
        let errors = page.console.snapshot.filter { $0.level == .error }
        #expect(errors.contains { $0.text.contains("TypeError") })
        #expect(!errors.contains { $0.text.contains("RangeError") })

        let suppressed = try await open(
            """
            <script>
              addEventListener("error", event => event.preventDefault());
              reportError(new RangeError("quiet"));
              document.title = "suppressed";
            </script>
            """
        )
        defer { suppressed.close() }
        #expect(suppressed.title == "suppressed")
        #expect(suppressed.console.snapshot.isEmpty)
    }

    @Test func windowStopCancelsPendingNavigationWithoutClosingTheRealm() async throws {
        let navigating = try await open(
            """
            <script>
              location.href = "https://example.org/next";
            </script>
            """
        )
        defer { navigating.close() }
        #expect(navigating.navigation == .navigate(URL(string: "https://example.org/next")!))

        let page = try await open(
            """
            <script>
              location.href = "https://example.org/next";
              window.stop();
              document.title = "alive";
            </script>
            """
        )
        defer { page.close() }
        #expect(page.navigation == nil)
        #expect(page.location.pending == nil)
        #expect(page.title == "alive")
        #expect(try await value("1 + 2", in: page) == "3")
    }
}

@Suite struct ServerTimingTests {
    /// Server Timing §2 and its examples of malformed fields.
    @Test(arguments: [
        ("cache", [ServerTiming(name: "cache")]),
        (
            "db;dur=53.2, app;desc=\"a \\\"b\\\", c\";dur=4",
            [
                ServerTiming(name: "db", duration: 53.2),
                ServerTiming(name: "app", duration: 4, description: "a \"b\", c"),
            ]
        ),
        ("a ; DUR = 2 ; dur=3 ; other", [ServerTiming(name: "a", duration: 2)]),
        (
            "a;dur=x;desc=one two, , b",
            [ServerTiming(name: "a", description: "one"), ServerTiming(name: "b")]
        ),
    ])
    func fieldsParse(field: String, metrics: [ServerTiming]) {
        #expect(ServerTiming.parse(field) == metrics)
    }
}
