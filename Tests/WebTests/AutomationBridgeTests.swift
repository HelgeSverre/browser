import CoreGraphics
import DOM
import Foundation
import Layout
import Networking
import Synchronization
import Testing
import Web

@Suite("Web automation bridge hooks")
struct AutomationBridgeTests {
    private static let exampleURL = URL(string: "https://example.org/")!
    private static let defaultViewport = LayoutViewport(size: CGSize(width: 800, height: 600))

    private func makePreparedPage(
        html: String,
        url: URL = AutomationBridgeTests.exampleURL,
        session: BrowserSession = BrowserSession(),
        options: PageAutomationOptions = PageAutomationOptions()
    ) async throws -> Page {
        let page = Page(html: html, url: url, scripting: true)
        page.applyAutomationOptions(options)
        try await page.prepare(session: session, viewport: Self.defaultViewport)
        return page
    }

    @Test func evaluateAsyncPromisesAndCancellation() async throws {
        let session = BrowserSession()
        let page = try await makePreparedPage(
            html: "<!doctype html><html><body>ok</body></html>",
            session: session
        )

        let immediate = try await page.automationEvaluate(
            expression: "Promise.resolve({ answer: 42, ok: true })",
            awaitPromise: true,
            returnByValue: true,
            session: session
        )
        #expect(immediate.exceptionDetails == nil)
        #expect(immediate.result.value == .object(["answer": .int(42), "ok": .bool(true)]))

        let delayed = try await page.automationEvaluate(
            expression: "new Promise(resolve => setTimeout(() => resolve('timer-done'), 15))",
            awaitPromise: true,
            returnByValue: true,
            session: session
        )
        #expect(delayed.exceptionDetails == nil)
        #expect(delayed.result.value == .string("timer-done"))

        let rejected = try await page.automationEvaluate(
            expression: "Promise.reject(new Error('boom'))",
            awaitPromise: true,
            returnByValue: false,
            session: session
        )
        #expect(rejected.exceptionDetails != nil)
        #expect(rejected.exceptionDetails?.text.contains("boom") == true)

        let neverSettlingTask = Task {
            try await page.automationEvaluate(
                expression: "new Promise(() => {})",
                awaitPromise: true,
                returnByValue: true,
                session: session
            )
        }
        try await Task.sleep(for: .milliseconds(25))
        neverSettlingTask.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await neverSettlingTask.value
        }
    }

    @Test func callFunctionOnDOMNodeAndHandleRoundTrip() async throws {
        let session = BrowserSession()
        let page = try await makePreparedPage(
            html:
                "<!doctype html><html><body><div id='box' data-k='v'>hello</div><span id='other'>world</span></body></html>",
            session: session
        )

        let div = try #require(page.document.descendants.first { $0.tag == "div" && $0["id"] == "box" })
        let span = try #require(page.document.descendants.first { $0.tag == "span" && $0["id"] == "other" })

        let divHandle = try page.automationResolveNode(div, objectGroup: "grp1", session: session)
        let divId = try #require(divHandle.objectId)
        #expect(divHandle.type == "object")
        #expect(divHandle.subtype == "node")
        #expect(page.automationNode(forObjectId: divId) === div)

        let spanHandle = try page.automationResolveNode(span, objectGroup: "grp1", session: session)
        let spanId = try #require(spanHandle.objectId)

        let callResult = try await page.automationCallFunctionOn(
            functionDeclaration: """
                function(prefix, otherEl, nanVal, infVal, negZero, undefVal) {
                    return [
                        prefix,
                        this.id,
                        this.textContent,
                        otherEl.textContent,
                        Number.isNaN(nanVal),
                        infVal === Infinity,
                        Object.is(negZero, -0),
                        undefVal === undefined
                    ];
                }
                """,
            objectId: divId,
            arguments: [
                WebCallArgument(value: .string("tag")),
                WebCallArgument(objectId: spanId),
                WebCallArgument(unserializableValue: "NaN"),
                WebCallArgument(unserializableValue: "Infinity"),
                WebCallArgument(unserializableValue: "-0"),
                WebCallArgument(unserializableValue: "undefined"),
            ],
            awaitPromise: false,
            returnByValue: true,
            session: session
        )
        #expect(callResult.exceptionDetails == nil)
        #expect(
            callResult.result.value
                == .array([
                    .string("tag"),
                    .string("box"),
                    .string("hello"),
                    .string("world"),
                    .bool(true),
                    .bool(true),
                    .bool(true),
                    .bool(true),
                ])
        )

        let objEval = try await page.automationEvaluate(
            expression: "({ alpha: 1, beta: 'two' })",
            returnByValue: false,
            objectGroup: "inspect",
            session: session
        )
        let objId = try #require(objEval.result.objectId)
        let props = try page.automationGetProperties(objectId: objId, ownProperties: true)
        #expect(props.first(where: { $0.name == "alpha" })?.value?.value == .int(1))
        #expect(props.first(where: { $0.name == "beta" })?.value?.value == .string("two"))

        page.automationReleaseObject(objId)
        #expect(throws: WebAutomationError.objectNotFound(objId)) {
            _ = try page.automationGetProperties(objectId: objId, ownProperties: true)
        }

        page.automationReleaseObjectGroup("grp1")
        #expect(page.automationNode(forObjectId: divId) == nil)
        #expect(page.automationNode(forObjectId: spanId) == nil)
    }

    @Test func preloadScriptRunsBeforeInlineDocumentScripts() async throws {
        let session = BrowserSession()
        let html = """
            <!doctype html>
            <html><body>
            <script>
                window.order = window.order || [];
                window.order.push('page:' + window.injectedValue);
            </script>
            </body></html>
            """
        let options = PageAutomationOptions(preloadScripts: [
            "window.injectedValue = 'early'; window.order = ['preload'];"
        ])
        let page = try await makePreparedPage(html: html, session: session, options: options)

        let result = try await page.automationEvaluate(
            expression: "window.order",
            returnByValue: true,
            session: session
        )
        #expect(result.result.value == .array([.string("preload"), .string("page:early")]))
    }

    @Test func dialogHooksAndSafeNonBlockingDefaults() async throws {
        let session = BrowserSession()

        // Default page without dialog handler must not block.
        let defaultPage = try await makePreparedPage(
            html: "<!doctype html><html><body></body></html>",
            session: session
        )
        let defaultOutcome = try await defaultPage.automationEvaluate(
            expression: "[alert('x'), confirm('y'), prompt('z', 'd')]",
            returnByValue: true,
            session: session
        )
        #expect(defaultOutcome.result.value == .array([.null, .bool(false), .null]))

        let observed = Mutex<[PageDialogRequest]>([])
        let options = PageAutomationOptions(dialogHandler: { request in
            observed.withLock { $0.append(request) }
            switch request.kind {
            case .alert: return PageDialogResponse(accept: true)
            case .confirm: return PageDialogResponse(accept: true)
            case .prompt: return PageDialogResponse(accept: true, promptText: "typed-answer")
            case .beforeunload: return PageDialogResponse(accept: true)
            }
        })
        let hookedPage = try await makePreparedPage(
            html: "<!doctype html><html><body></body></html>",
            session: session,
            options: options
        )
        let hookedOutcome = try await hookedPage.automationEvaluate(
            expression: "alert('hi'); [confirm('proceed?'), prompt('name?', 'fallback')]",
            returnByValue: true,
            session: session
        )
        #expect(hookedOutcome.result.value == .array([.bool(true), .string("typed-answer")]))
        let requests = observed.withLock { $0 }
        #expect(requests.map(\.kind) == [.alert, .confirm, .prompt])
        #expect(requests.map(\.message) == ["hi", "proceed?", "name?"])
        #expect(requests[2].defaultPrompt == "fallback")
    }

    @Test func tabMovesFocusOnlyAfterAnUncanceledKeyDown() async throws {
        let session = BrowserSession()
        let page = try await makePreparedPage(
            html: """
                <button id="outside">Before</button>
                <div id="panel" tabindex="-1">
                  <button disabled>Disabled</button><button hidden>Hidden</button>
                  <button id="first">First</button><button id="last">Last</button>
                </div>
                <script>
                  document.getElementById("panel").focus();
                  document.addEventListener("keydown", e => e.preventDefault(), { once: true });
                  document.addEventListener("keyup", e => document.title += e.target.id + "/");
                </script>
                """,
            session: session
        )
        defer { page.close() }
        for reverse in [false, false, false, true] {
            var modifiers = DOMEventModifiers()
            modifiers.shiftKey = reverse
            for kind in [AutomationKeyKind.rawKeyDown, .keyUp] {
                _ = try await page.automationDispatchKey(
                    kind: kind,
                    key: "Tab",
                    code: "Tab",
                    text: "",
                    modifiers: modifiers,
                    session: session
                )
            }
        }
        #expect(page.title == "panel/first/last/first/")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func pointerMovesPreserveMeasurementsAndFollowChangedTargets() async throws {
        let session = BrowserSession()
        let page = try await makePreparedPage(
            html: """
                <style>
                  body { margin: 0; height: 1200px }
                  nav { height: 50px }
                  a { position: absolute; top: 0; padding: 10px; width: 60px; height: 20px }
                  #b { left: 100px }
                  @media (max-width: 500px) { #b { left: 200px } }
                </style>
                <body id=body><nav id=gap><a id=a href="#a">A</a><a id=b href="#b">B</a></nav>
                <script>
                  const hits = [];
                  document.addEventListener('pointermove', e => hits.push(e.target.id));
                  document.addEventListener('click', e => {
                    e.preventDefault();
                    hits.push('click-' + e.target.id);
                  });
                </script>
                """,
            session: session
        )
        defer { page.close() }
        func send(
            _ x: Double,
            _ phase: AutomationPointerPhase = .move,
            width: Double = 800,
            scroll: Double = 0
        )
            async throws
        {
            _ = try await page.automationDispatchPointer(
                phase: phase,
                x: x,
                y: 5,
                button: phase == .move ? "none" : "left",
                viewport: CGSize(width: width, height: 600),
                scroll: scroll,
                session: session
            )
        }
        func read(_ script: String) async throws -> WebEvalResult {
            try await page.automationEvaluate(expression: script, returnByValue: true, session: session)
        }
        // Enter the first link, settle hover and measure its box.
        try await send(20)
        try await send(24)
        let measure = "document.querySelector('#a').getBoundingClientRect().width"
        _ = try await read(measure)
        let trace = ForcedLayoutTrace()
        page.forcedLayoutTrace = trace
        try await send(3)
        _ = try await read(measure)
        #expect(trace.count == 0)
        try await send(90)
        try await send(105)
        let hovered = try await read("document.querySelector('a:hover').id")
        #expect(hovered.result.value == .string("b"))
        try await send(106, .down)
        try await send(106, .up)
        try await send(105)
        try await send(105, width: 400)
        try await send(205, width: 400)
        try await send(205, width: 400)
        _ = try await read("document.querySelector('#b').style.left = '300px'")
        try await send(205, width: 400)
        try await send(305, width: 400)
        try await send(305, width: 400)
        try await send(305, width: 400, scroll: 100)
        let result = try await read("hits.join(',')")
        #expect(result.result.value == .string("a,a,a,gap,b,click-b,b,gap,b,b,gap,b,b,body"))
    }

    @Test func pointerTargetFollowsAnImageGainingIntrinsicSize() async throws {
        let session = BrowserSession()
        let page = try await makePreparedPage(
            html: """
                <style>body { margin:0 } img, a { display:block } a { height:100px }</style>
                <body><img><a>Link</a><script>
                  const hits = [];
                  document.addEventListener('pointermove', e => hits.push(e.target.localName));
                  document.querySelector('img').src = 'data:image/svg+xml,' + encodeURIComponent(
                    '<svg xmlns="http://www.w3.org/2000/svg" width="80" height="70"></svg>');
                </script>
                """,
            session: session
        )
        defer { page.close() }
        func move(_ x: Double) async throws {
            _ = try await page.automationDispatchPointer(
                phase: .move,
                x: x,
                y: 32,
                viewport: Self.defaultViewport.size,
                session: session
            )
        }
        try await move(10)
        try await move(11)
        try await move(12)
        try await drainImports(on: page, session: session)
        try await move(13)
        let result = try await page.automationEvaluate(
            expression: "hits.join(',')",
            returnByValue: true,
            session: session
        )
        #expect(result.result.value == .string("a,a,a,img"))
    }

    @Test func programmaticFileInputAndSyntheticInputEvents() async throws {
        let session = BrowserSession()
        let html = """
            <!doctype html>
            <html><body style="margin:0;padding:0">
            <input id="text" type="text" style="display:block;width:200px;height:40px;margin:0;border:0;padding:0">
            <input id="file" type="file">
            <script>
                window.events = [];
                const textEl = document.getElementById('text');
                textEl.addEventListener('click', () => window.events.push('click'));
                textEl.addEventListener('input', () => window.events.push('input:' + textEl.value));
                const fileEl = document.getElementById('file');
                fileEl.addEventListener('input', () => window.events.push('file-input'));
                fileEl.addEventListener('change', () => window.events.push('file-change:' + fileEl.files.length));
            </script>
            </body></html>
            """
        let page = try await makePreparedPage(html: html, session: session)
        let viewport = CGSize(width: 800, height: 600)

        // Synthetic click on text input at (50, 20) to focus it, then type keys + insertText.
        _ = try await page.automationDispatchPointer(
            phase: .down,
            x: 50,
            y: 20,
            button: "left",
            buttons: 1,
            viewport: viewport,
            session: session
        )
        _ = try await page.automationDispatchPointer(
            phase: .up,
            x: 50,
            y: 20,
            button: "left",
            buttons: 0,
            viewport: viewport,
            session: session
        )
        _ = try await page.automationDispatchKey(
            kind: .keyDown,
            key: "A",
            code: "KeyA",
            text: "A",
            session: session
        )
        _ = try await page.automationDispatchKey(
            kind: .keyUp,
            key: "A",
            code: "KeyA",
            text: "",
            session: session
        )
        _ = try await page.automationInsertText("bc", session: session)

        let textVal = try await page.automationEvaluate(
            expression: "document.getElementById('text').value",
            returnByValue: true,
            session: session
        )
        #expect(textVal.result.value == .string("Abc"))

        // Programmatic file assignment on <input type="file">.
        let tempDir = FileManager.default.temporaryDirectory
        let tempFile = tempDir.appendingPathComponent("automation-upload-\(UUID().uuidString).txt")
        try Data("sample payload".utf8).write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let fileInput = try #require(
            page.document.descendants.first { $0.tag == "input" && $0["id"] == "file" }
        )
        try await page.automationSetFileInputFiles([tempFile.path], on: fileInput, session: session)

        let fileInfo = try await page.automationEvaluate(
            expression: """
                (async () => {
                    const f = document.getElementById('file');
                    return {
                        count: f.files.length,
                        name: f.files[0].name,
                        type: f.files[0].type,
                        text: await f.files[0].text(),
                        value: f.value,
                        events: window.events
                    };
                })()
                """,
            awaitPromise: true,
            returnByValue: true,
            session: session
        )
        guard case .object(let map) = fileInfo.result.value else {
            Issue.record("Expected object result, got \(String(describing: fileInfo.result.value))")
            return
        }
        #expect(map["count"] == .int(1))
        #expect(map["name"] == .string(tempFile.lastPathComponent))
        #expect(map["type"] == .string("text/plain"))
        #expect(map["text"] == .string("sample payload"))
        #expect(map["value"] == .string("C:\\fakepath\\\(tempFile.lastPathComponent)"))
        if case .array(let events) = map["events"] {
            #expect(events.contains(.string("click")))
            #expect(events.contains(.string("input:Abc")))
            #expect(events.contains(.string("file-input")))
            #expect(events.contains(.string("file-change:1")))
        } else {
            Issue.record("Expected events array")
        }
    }

    @Test func emulationOverridesAndGeometryQuery() async throws {
        let session = BrowserSession()
        let html = """
            <!doctype html>
            <html><body style="margin:0">
            <div id="box" style="width:120px;height:60px;padding:10px;border:5px solid black;margin:8px"></div>
            </body></html>
            """
        let page = try await makePreparedPage(html: html, session: session)
        let box = try #require(page.document.descendants.first { $0["id"] == "box" })

        let style = page.automationComputedStyle(for: box)
        #expect(style["width"] == "120px")

        let geometry = try #require(
            page.automationNodeGeometry(for: box, viewport: CGSize(width: 800, height: 600))
        )
        #expect(geometry.borderRect.width > 0)
        #expect(geometry.borderRect.height > 0)
        #expect(!geometry.quads.isEmpty)

        page.automationSetUserAgent("CustomBot/2.0", acceptLanguage: "nb-NO,en;q=0.8", platform: "TestOS")
        page.automationSetEmulatedMedia(
            media: "print",
            preferences: ClientHintPreferences(dark: true, reducedMotion: true, reducedTransparency: false)
        )
        page.automationSetOffline(true)
        page.automationSetGeolocation(PageGeolocationOverride(latitude: 60.39, longitude: 5.32, accuracy: 5))

        let check = try await page.automationEvaluate(
            expression: """
                (async () => {
                    const coords = await new Promise(resolve => {
                        navigator.geolocation.getCurrentPosition(pos => resolve(pos.coords));
                    });
                    return {
                        ua: navigator.userAgent,
                        appVersion: navigator.appVersion,
                        platform: navigator.platform,
                        lang: navigator.language,
                        online: navigator.onLine,
                        dark: matchMedia('(prefers-color-scheme: dark)').matches,
                        reduced: matchMedia('(prefers-reduced-motion: reduce)').matches,
                        isPrint: matchMedia('print').matches,
                        isScreen: matchMedia('screen').matches,
                        lat: coords.latitude,
                        lon: coords.longitude
                    };
                })()
                """,
            awaitPromise: true,
            returnByValue: true,
            session: session
        )
        guard case .object(let map) = check.result.value else {
            Issue.record("Expected object result")
            return
        }
        #expect(map["ua"] == .string("CustomBot/2.0"))
        #expect(map["appVersion"] == .string(""))
        #expect(map["platform"] == .string("TestOS"))
        #expect(map["lang"] == .string("nb-NO"))
        #expect(map["online"] == .bool(false))
        #expect(map["dark"] == .bool(true))
        #expect(map["reduced"] == .bool(true))
        #expect(map["isPrint"] == .bool(true))
        #expect(map["isScreen"] == .bool(false))
        #expect(map["lat"] == .double(60.39))
        #expect(map["lon"] == .double(5.32))

        page.automationSetUserAgent(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Example/1.2.3",
            acceptLanguage: nil,
            platform: nil
        )
        let appVersion = try await page.automationEvaluate(
            expression: "navigator.appVersion",
            awaitPromise: false,
            returnByValue: true,
            session: session
        )
        #expect(appVersion.result.value == .string("5.0 (Macintosh)"))

        page.automationSetUserAgent(
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) Example/1.2.3",
            acceptLanguage: nil,
            platform: nil
        )
        let windowsAppVersion = try await page.automationEvaluate(
            expression: "navigator.appVersion",
            awaitPromise: false,
            returnByValue: true,
            session: session
        )
        #expect(windowsAppVersion.result.value == .string("5.0 (Windows)"))
    }

    @Test func browserSessionCookiesOfflineBlockedURLsAndExtraHeaders() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AutomationStubProtocol.self]
        let session = BrowserSession(configuration: config)

        let url = URL(string: "https://example.org/app/page")!
        await session.setCookie(
            SessionCookie(
                name: "sid",
                value: "abc",
                domain: "example.org",
                path: "/",
                httpOnly: true,
                secure: true
            ),
            url: url
        )
        await session.setCookie(
            SessionCookie(name: "theme", value: "dark", domain: ".example.org", path: "/", hostOnly: false)
        )

        let all = await session.allCookies()
        #expect(all.count == 2)
        let matched = await session.allCookies(matching: [URL(string: "https://sub.example.org/app")!])
        #expect(matched.map(\.name) == ["theme"])

        await session.setExtraHTTPHeaders(["X-Automation-Header": "yes"])
        await session.setUserAgentOverride("AutomationAgent/1.0")
        await session.setCacheDisabled(true)

        let response = try await session.fetch(url)
        #expect(response.status == 200)
        let captured = AutomationStubProtocol.lastRequestHeaders()
        #expect(captured["X-Automation-Header"] == "yes")
        #expect(captured["User-Agent"] == "AutomationAgent/1.0")
        #expect(captured["Cookie"]?.contains("sid=abc") == true)
        #expect(captured["Cookie"]?.contains("theme=dark") == true)

        await session.setBlockedURLPatterns(["*blocked.js", "https://example.org/ads/*"])
        await #expect(throws: BrowserSessionError.blockedByClient) {
            _ = try await session.fetch(URL(string: "https://example.org/ads/banner.png")!)
        }
        await #expect(throws: BrowserSessionError.blockedByClient) {
            _ = try await session.fetch(URL(string: "https://example.org/static/blocked.js")!)
        }

        await session.setBlockedURLPatterns([])
        await session.setOffline(true)
        await #expect(throws: BrowserSessionError.offline) {
            _ = try await session.fetch(url)
        }
        await session.setOffline(false)

        await session.deleteCookies(name: "sid", domain: "example.org", path: "/")
        #expect(await session.allCookies().map(\.name) == ["theme"])
        await session.clearCookies()
        #expect(await session.allCookies().isEmpty)
    }

    @Test func checkVisibilityAndIntersectionObserverAwaitPromise() async throws {
        try await withTaskExecutorPreference(DocumentExecutor.shared) {
            let session = BrowserSession()
            let html = """
                <!doctype html>
                <html><head><style>
                  #shown { width: 100px; height: 40px; }
                  #none { display: none; }
                  #contents { display: contents; }
                  #hidden { visibility: hidden; width: 40px; height: 20px; }
                  #zero { opacity: 0; width: 40px; height: 20px; }
                </style></head><body>
                  <div id="shown">Visible</div>
                  <div id="none">None</div>
                  <div id="contents"><span>Child</span></div>
                  <div id="hidden">Hidden</div>
                  <div id="zero">Zero</div>
                </body></html>
                """
            let url = try #require(
                URL(
                    string:
                        "data:text/html;charset=utf-8,\(html.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")"
                )
            )
            let page = try await Page.loadAutomationPage(
                url,
                session: session,
                viewport: LayoutViewport(size: CGSize(width: 640, height: 480), scale: 1),
                waitingFor: .windowLoad()
            )
            defer { page.close() }

            let vis = try await page.automationEvaluate(
                expression: """
                    (() => {
                      const detached = document.createElement('div');
                      return {
                        shown: document.getElementById('shown').checkVisibility(),
                        none: document.getElementById('none').checkVisibility(),
                        contents: document.getElementById('contents').checkVisibility(),
                        hiddenDefault: document.getElementById('hidden').checkVisibility(),
                        hiddenCSS: document.getElementById('hidden').checkVisibility({ checkVisibilityCSS: true }),
                        zeroDefault: document.getElementById('zero').checkVisibility(),
                        zeroOpacity: document.getElementById('zero').checkVisibility({ checkOpacity: true }),
                        detached: detached.checkVisibility()
                      };
                    })()
                    """,
                returnByValue: true,
                session: session
            )
            #expect(vis.exceptionDetails == nil)
            if case .object(let fields) = vis.result.value {
                #expect(fields["shown"] == .bool(true))
                #expect(fields["none"] == .bool(false))
                #expect(fields["contents"] == .bool(false))
                #expect(fields["hiddenDefault"] == .bool(true))
                #expect(fields["hiddenCSS"] == .bool(false))
                #expect(fields["zeroDefault"] == .bool(true))
                #expect(fields["zeroOpacity"] == .bool(false))
                #expect(fields["detached"] == .bool(false))
            } else {
                Issue.record("Expected object result from checkVisibility()")
            }

            let io = try await page.automationEvaluate(
                expression: """
                    new Promise(resolve => {
                      const target = document.getElementById('shown');
                      const observer = new IntersectionObserver(entries => {
                        resolve(entries[0].intersectionRatio);
                        observer.disconnect();
                      });
                      observer.observe(target);
                    })
                    """,
                awaitPromise: true,
                returnByValue: true,
                session: session,
                timeout: eventWaitLimit
            )
            #expect(io.exceptionDetails == nil)
            if case .double(let ratio) = io.result.value {
                #expect(ratio > 0)
            } else if case .int(let ratio) = io.result.value {
                #expect(ratio > 0)
            } else {
                Issue.record(
                    "Expected positive intersectionRatio, got \(String(describing: io.result.value))"
                )
            }
        }
    }
}

private final class AutomationStubProtocol: URLProtocol, @unchecked Sendable {
    private static let headersLock = Mutex<[String: String]>([:])

    static func lastRequestHeaders() -> [String: String] {
        headersLock.withLock { $0 }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let fields = request.allHTTPHeaderFields ?? [:]
        Self.headersLock.withLock { $0 = fields }
        let url = request.url ?? URL(string: "https://example.org/")!
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/plain"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("ok".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
