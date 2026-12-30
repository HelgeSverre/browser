import Foundation
import Graphics
import Layout
import Networking
import Synchronization
import Testing

@testable import Web

@Suite("Frame navigation policy", .serialized)
struct FramePolicyTests {
    private let embedder = URL(string: "https://embedder.example.test/document")!

    @Test("Frame source policy applies to redirected navigation and mixed content")
    func appliesRequestPolicyAcrossNavigation() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let policy = FramePolicy(
            embedderURL: embedder,
            policy: ScriptPolicy(
                documentURL: embedder,
                headerValues: ["frame-src https://child.example.test"]
            ),
            sandbox: "allow-scripts"
        )
        let loaded = try await policy.load(URL(string: "https://child.example.test/allowed")!, using: session)
        #expect(loaded.url.path == "/allowed")

        await #expect(throws: BrowserSessionError.policyRejected) {
            try await policy.load(URL(string: "https://child.example.test/redirect")!, using: session)
        }
        let requests = FramePolicyProtocol.requests.withLock { $0 }
        #expect(requests == ["child.example.test/allowed", "child.example.test/redirect"])

        let object = FramePolicy(
            embedderURL: embedder,
            policy: ScriptPolicy(documentURL: embedder, headerValues: ["frame-src *; object-src 'none'"]),
            isObject: true
        )
        await #expect(throws: BrowserSessionError.policyRejected) {
            try await object.load(loaded.url, using: session)
        }

        let unrestricted = FramePolicy(embedderURL: embedder)
        await #expect(throws: BrowserSessionError.mixedContent) {
            try await unrestricted.load(URL(string: "http://child.example.test/insecure")!, using: session)
        }
    }

    @Test("Frame response policies check every ancestor and supported sandbox flags")
    func appliesResponsePoliciesAndSandboxRestrictions() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let outer = URL(string: "https://outer.example.test/container")!
        let policy = FramePolicy(embedderURL: embedder, ancestorURLs: [outer], sandbox: "allow-scripts")
        let permitted = try await policy.load(
            URL(string: "https://child.example.test/ancestors")!,
            using: session
        )
        #expect(permitted.status == 200)

        await #expect(throws: BrowserSessionError.policyRejected) {
            try await policy.load(
                URL(string: "https://child.example.test/restricted-ancestors")!,
                using: session
            )
        }
        await #expect(throws: BrowserSessionError.policyRejected) {
            try await policy.load(URL(string: "https://child.example.test/deny")!, using: session)
        }
        await #expect(throws: BrowserSessionError.policyRejected) {
            try await policy.load(URL(string: "https://child.example.test/same-origin")!, using: session)
        }

        let override = FramePolicy(embedderURL: embedder, sandbox: "allow-scripts")
        let overridden = try await override.load(
            URL(string: "https://child.example.test/csp-overrides-xfo")!,
            using: session
        )
        #expect(overridden.status == 200)

        let bareSandbox = FramePolicy(embedderURL: embedder, sandbox: "")
        #expect(
            bareSandbox.sandbox
                == FrameSandbox(
                    allowsScripts: false,
                    preservesOrigin: false,
                    allowsForms: false,
                    navigation: []
                )
        )
        let loadedBare = try await bareSandbox.load(
            URL(string: "https://child.example.test/allowed")!,
            using: session
        )
        #expect(loadedBare.status == 200)

        let navigations: [(String, FrameSandbox.Navigation)] = [
            ("allow-popups", .newWindows),
            ("allow-modals", []),
            ("allow-top-navigation allow-downloads", [.activatedTop, .unactivatedTop, .downloads]),
            ("allow-top-navigation-by-user-activation", .activatedTop),
        ]
        for (restricted, navigation) in navigations {
            let restrictedPolicy = FramePolicy(embedderURL: embedder, sandbox: restricted)
            #expect(
                restrictedPolicy.sandbox
                    == FrameSandbox(
                        allowsScripts: false,
                        preservesOrigin: false,
                        allowsForms: false,
                        navigation: navigation
                    )
            )
            let loaded = try await restrictedPolicy.load(
                URL(string: "https://child.example.test/allowed")!,
                using: session
            )
            #expect(loaded.status == 200)
        }

        let standardTokens = FramePolicy(
            embedderURL: embedder,
            sandbox:
                "allow-forms allow-popups allow-same-origin allow-scripts allow-top-navigation allow-modals allow-popups-to-escape-sandbox allow-storage-access-by-user-activation"
        )
        #expect(
            standardTokens.sandbox
                == FrameSandbox(
                    allowsScripts: true,
                    preservesOrigin: true,
                    allowsForms: true,
                    navigation: [.newWindows, .activatedTop, .unactivatedTop]
                )
        )
        let loadedStandard = try await standardTokens.load(
            URL(string: "https://child.example.test/allowed")!,
            using: session
        )
        #expect(loadedStandard.status == 200)

        for unknownTokens in ["allow-scripts allow-future-feature", "ALLOW-SCRIPTS\tallow-unknown-token\n"] {
            let unknownPolicy = FramePolicy(embedderURL: embedder, sandbox: unknownTokens)
            #expect(
                unknownPolicy.sandbox
                    == FrameSandbox(
                        allowsScripts: true,
                        preservesOrigin: false,
                        allowsForms: false,
                        navigation: []
                    )
            )
            let loadedUnknown = try await unknownPolicy.load(
                URL(string: "https://child.example.test/allowed")!,
                using: session
            )
            #expect(loadedUnknown.status == 200)
        }
    }

    @Test("Frame requests use the top-level site for cookies and constrain the referrer")
    func separatesTopLevelCookiesFromTheEmbedderAndLimitsReferrers() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let child = URL(string: "https://child.example.test/allowed")!
        await session.setDocumentCookie("strict=1; Path=/; SameSite=Strict", for: child)
        let nested = FramePolicy(
            embedderURL: URL(string: "https://parent.example.test/nested")!,
            ancestorURLs: [URL(string: "https://outer.other.test/document")!],
            sandbox: "allow-scripts"
        )
        _ = try await nested.load(child, using: session)
        #expect(FramePolicyProtocol.cookies.withLock { $0.allSatisfy { $0 == nil } })
        #expect(FramePolicyProtocol.referrers.withLock { $0.last } == "https://parent.example.test/")

        let privateEmbedder = URL(string: "https://embedder.example.test/private?token=secret#fragment")!
        let restricted = FramePolicy(embedderURL: privateEmbedder, referrerPolicy: .noReferrer)
        _ = try await restricted.load(child, using: session)
        let referrers = FramePolicyProtocol.referrers.withLock { $0 }
        #expect(referrers.count == 2)
        #expect(referrers[1].map { _ in false } ?? true)
    }

    @Test("Rejected frame responses cannot set cookies")
    func rejectedFrameResponsesDoNotStoreCookies() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let policy = FramePolicy(embedderURL: embedder)
        await #expect(throws: BrowserSessionError.policyRejected) {
            try await policy.load(URL(string: "https://child.example.test/deny-cookie")!, using: session)
        }
        _ = try await session.fetch(URL(string: "https://child.example.test/check")!)
        #expect(FramePolicyProtocol.cookies.withLock { $0.allSatisfy { $0 == nil } })
    }

    @Test("A redirect can tighten the frame referrer policy")
    func redirectsApplyResponseReferrerPolicy() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let policy = FramePolicy(
            embedderURL: URL(string: "https://embedder.example.test/path?token=secret#fragment")!
        )

        _ = try await policy.load(
            URL(string: "https://child.example.test/redirect-referrer")!,
            using: session
        )

        #expect(
            FramePolicyProtocol.referrers.withLock { $0 }
                == ["https://embedder.example.test/", nil]
        )
    }

    @Test(arguments: [false, true])
    func loadsExternalFrameIntoItsOwnDocument(inShadowTree: Bool) async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let markup =
            inShadowTree
            ? """
            <div id="host"></div><script>
              const root = document.getElementById('host').attachShadow({ mode: 'open' });
              const frame = document.createElement('iframe');
              frame.src = 'https://child.example.test/document';
              frame.setAttribute('style', 'display:block;width:40px;height:20px;border:0');
              root.append(frame);
              const previous = frame.contentWindow;
              frame.remove();
              root.append(frame);
              document.title = String(previous !== null && previous !== frame.contentWindow && previous.closed);
            </script>
            """
            : "<iframe src='https://child.example.test/document'></iframe>"
        let page = Page(
            html:
                "<style>body{margin:0}iframe{display:block;width:40px;height:20px;border:0}</style>\(markup)",
            url: embedder
        )
        try await page.prepare(session: session)
        let result = page.layout(viewport: CGSize(width: 80, height: 40))

        #expect(
            result.displayList.commands.contains {
                if case .fill(let rect, let color, _) = $0 {
                    return rect == CGRect(x: 0, y: 0, width: 40, height: 20) && color == Color(0, 1, 0, 1)
                }
                return false
            }
        )
        #expect(FramePolicyProtocol.requests.withLock { $0 } == ["child.example.test/document"])
        if inShadowTree {
            #expect(page.title == "true")
            let host = try #require(page.document.descendants.first { $0["id"] == "host" })
            #expect(page.inlineFrameCount == 1)
            #expect(host.parent?.remove(host) == true)
            _ = page.layout(viewport: CGSize(width: 80, height: 40))
            #expect(page.inlineFrameCount == 0)
        }
    }

    @Test func initialFrameConsoleUsesLocalCountersAndKeepsMessagesAfterRemoval() async throws {
        let page = Page(
            html: """
                <iframe></iframe><script>
                  console.count("step");
                  const child = document.querySelector("iframe");
                  child.contentWindow.eval("console.count('step')");
                  child.remove();
                  console.count("step");
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        let entries = page.console.snapshot
        #expect(entries.map(\.text) == ["step: 1", "step: 1", "step: 2"])
        #expect(Set(entries.map(\.id)).count == entries.count)
    }

    @Test func tabConsoleReceivesNestedFrameMessagesOnceAndAfterClearing() async throws {
        let page = Page(
            html: """
                <iframe srcdoc="<iframe srcdoc=&quot;<script>
                  onmessage = event => console.log(event.data); console.log('first');
                </script>&quot;></iframe>"></iframe>
                """,
            url: embedder
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.console.snapshot.map(\.text) == ["first"])

        page.console.clear()
        #expect(page.console.snapshot.isEmpty)
        _ = try await page.evaluateConsole(
            "void frames[0].frames[0].postMessage('second', '*')",
            in: page.console,
            session: session
        )
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.console.snapshot.filter { $0.origin == .console }.map(\.text) == ["second"])
    }

    @Test func tabConsoleIncludesInitialAndLaterErrorsFromAnExternalFrame() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: "<iframe src='https://child.example.test/console'></iframe>",
            url: embedder
        )
        defer { page.close() }

        try await page.prepare(session: session)
        while try await page.runDueTask(session: session) != nil {}

        let errors = page.console.snapshot.filter { $0.level == .error }
        #expect(errors.map(\.text) == ["before", "Error", "after"])
        #expect(errors.allSatisfy { $0.position?.address == "https://child.example.test/console" })
        #expect(errors.map(\.position?.line) == [2, 3, 4])
    }

    @Test func embeddedStorageIsPartitionedByTheOutermostOriginAndInheritsSandboxing() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let child = URL(string: "https://child.example.test/start")!
        let first = Page(html: "<script>localStorage.value = 'private'</script>", url: child)
        try await first.prepare(session: session)

        func embedded(_ url: URL, headers: [String] = []) async throws -> String {
            let page = Page(
                html: "<iframe src='https://child.example.test/storage'></iframe>",
                url: url
            )
            try await page.prepare(session: session, policyHeaders: headers)
            return try #require(page.inlineFrames.values.first).page.title
        }

        #expect(try await embedded(embedder) == "empty")
        #expect(try await embedded(embedder) == "seen")
        #expect(try await embedded(URL(string: "https://other.test/")!) == "empty")
        #expect(try await embedded(child, headers: ["sandbox allow-scripts"]) == "SecurityError")
        #expect(try await embedded(child, headers: ["sandbox allow-scripts allow-same-origin"]) == "private")
    }

    @Test func nestedFramesInheritVisibilityAndObserveEachTransitionInOrder() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(html: "<iframe src='/container'></iframe>", url: embedder)
        page.visibility.hidden = true
        try await page.prepare(session: session)
        let child = try #require(page.inlineFrames.values.first).page
        let nested = try #require(child.inlineFrames.values.first).page
        #expect(nested.title == "hidden")

        for hidden in [false, false, true] {
            page.visibility.hidden = hidden
            page.updateVisibility(hidden: hidden)
        }
        #expect(nested.title == "hidden")
        while try await page.runDueTask(session: session) != nil {}
        #expect(nested.diagnostics.isEmpty)
        #expect(nested.title == "hidden/visible:false!*/hidden:true!*")
    }

    @Test func sessionStorageIsSharedWithSameOriginFramesAndNotifiesOtherWindows() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <title>top</title><script>
                  sessionStorage.count = 'parent';
                  window.addEventListener('storage', e => {
                    if (e.storageArea === sessionStorage && e.key === 'count' &&
                        e.url === location.origin + '/session')
                      document.title += '/' + e.oldValue + '/' + e.newValue;
                  });
                </script>
                <iframe src="/session"></iframe>
                <iframe src="https://other.test/session"></iframe>
                """,
            url: embedder
        )
        try await page.prepare(session: session)
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.title == "top/parent/child")
        #expect(page.inlineFrames.values.map { $0.page.title }.sorted() == ["empty", "parent"])
        #expect(page.diagnostics.isEmpty)
    }

    @Test(arguments: [0, 120])
    func childWindowUsesItsOwnContentBoxBeforeFirstPaintAndOnResize(offset: Int) async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <style>body{margin:0}iframe{display:block;width:50%;height:40px;border:2px solid;padding:3px;margin-top:\(offset)px}</style>
                <iframe src="https://child.example.test/size"></iframe>
                <script>document.title = String(innerWidth); onresize = () => document.title += '!';</script>
                """,
            url: embedder
        )
        let size = CGSize(width: 320, height: 100)
        try await page.prepare(
            session: session,
            viewport: .init(size: size, scale: 2),
            screen: ScreenMetrics(size: CGSize(width: 640, height: 480))
        )
        let frame = try #require(page.inlineFrames.values.first)
        #expect(frame.page.title == "160x40@640")
        _ = page.layout(viewport: size)
        frame.element.attributes["style"] = "width:25%"
        _ = page.layout(viewport: size)
        _ = page.layout(viewport: size)
        try await drainImports(on: page, session: session)
        #expect(FramePolicyProtocol.requests.withLock { $0.last } == "child.example.test/resized")
        #expect(frame.page.title == "160x40@640/80x40@640")
        page.updateScreen(ScreenMetrics(size: CGSize(width: 480, height: 640), angle: 90))
        while try await page.runDueTask(session: session) != nil {}
        #expect(frame.page.title == "160x40@640/80x40@640/80x40@480")
        #expect(page.title == "320")
        #expect(frame.page.diagnostics.isEmpty)
        #expect(page.diagnostics.isEmpty)
    }

    /// The parent repaints a frame's new picture from its retained layout. It rebuilds
    /// when scripts have access to both documents, because they can change either.
    /// Access to another frame makes no difference.
    @Test(arguments: [
        ("document.body.textContent = 'after'", false, true),
        ("frameElement.nextSibling.data = 'after'", true, true),
        ("parent.document.body.lastChild.data = 'after'", true, true),
        ("top.document.body.append('after')", true, true),
        ("window.unused = 1", false, false),
    ])
    func frameChangesRepaintTheParent(script: String, rebuilds: Bool, paints: Bool) async throws {
        for nested in [false, true] {
            let inner = "<body>before<script>onmessage = () => { \(script) }</script>"
            let other = "<iframe hidden></iframe><script>frames[0].document.title = 'other'</script>"
            let holder = "\(other)<iframe srcdoc=\"\(inner)\"></iframe>before"
            let escaped = holder.replacingOccurrences(of: "\"", with: "&quot;")
            let page = Page(html: nested ? "<iframe srcdoc=\"\(escaped)\"></iframe>" : holder, url: embedder)
            let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
            try await page.prepare(session: session)
            let owner = nested ? try #require(page.inlineFrames.values.first).page : page
            let frame = try #require(owner.inlineFrames.values.first { $0.element["srcdoc"] != nil })
            var layout: LayoutEngine? = page.makeLayout(viewport: CGSize(width: 400, height: 300), scale: 1)
            _ = layout?.paint(scroll: 0)
            while let update = try await page.runDueTask(session: session) {
                if update.applyLayout(to: &layout), layout == nil {
                    layout = page.makeLayout(viewport: CGSize(width: 400, height: 300), scale: 1)
                }
                _ = layout?.paint(scroll: 0)
            }
            let retained = try #require(layout)

            _ = try await frame.page.evaluateConsole(
                "postMessage(0)",
                in: frame.page.console,
                session: session
            )
            var painted = false
            while let update = try await page.runDueTask(session: session) {
                if update.applyLayout(to: &layout) { painted = true }
            }
            #expect(painted == paints)
            let reachesTop = !nested || script.hasPrefix("top")
            #expect((layout !== retained) == (rebuilds && reachesTop))
            let current = layout ?? page.makeLayout(viewport: CGSize(width: 400, height: 300), scale: 1)
            let text = current.paint(scroll: 0).displayList.commands.compactMap { command -> String? in
                if case .text(let text, _, _, _, _) = command { return text }
                return nil
            }
            #expect(text.contains("after") == paints)
        }
    }

    @Test func viewportAliasesTrackEachFrameIndependently() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <style>body{height:200px}iframe{height:8px}</style>
                <iframe src="https://child.example.test/document"></iframe>
                <script>document.title = [pageXOffset, pageYOffset].join();</script>
                """,
            url: embedder
        )
        try await page.prepare(session: session)
        #expect(page.title == "0,0")
        let size = CGSize(width: 150, height: 80)
        let layout = page.makeLayout(viewport: size, scale: 2)
        _ = layout.paint(scroll: 7)
        let frame = try #require(page.inlineFrames.values.first)
        #expect(frame.scroll(by: 11))
        _ = layout.paint(scroll: 7)
        for document in [page, frame.page] {
            _ = try await document.evaluateConsole(
                "document.title = [window.scrollY, pageYOffset].join()",
                in: document.console,
                session: session
            )
        }
        #expect(page.title == "7,7")
        #expect(frame.page.title == "11,11")
    }

    @Test("Frames inserted by a timer load independently and removal cancels an outstanding request")
    func navigatesAfterParentLoadAndCancelsRemovedFrames() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <body><script>
                history.replaceState('parent', '');
                const pending = document.createElement('iframe');
                const child = document.createElement('iframe');
                window.onload = () => setTimeout(() => {
                    pending.src = '/held';
                    child.src = 'https://child.example.test/redirect-referrer';
                    child.addEventListener('load', () => {
                        document.title = 'loaded';
                        pending.remove();
                    });
                    document.body.append(pending, child);
                }, 0);
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        let update = try await page.runDueTask(session: session)
        #expect(update?.needsLayout == true)
        let (stream, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { wake.finish() }
        let pending = page.observeTasks(wake)
        try #require(pending.fetching || pending.deadline != nil)
        // A navigation that never responds must not prevent its sibling from committing.
        try await waitUntil { FramePolicyProtocol.requests.withLock { $0.count } >= 3 }
        try #require(FramePolicyProtocol.requests.withLock { $0.contains("embedder.example.test/held") })
        if pending.deadline != nil { wake.yield() }
        let alarm = Task {
            try await Task.sleep(for: eventWaitLimit)
            wake.finish()
        }
        defer { alarm.cancel() }
        for await _ in stream {
            guard let update = try await page.runDueTask(session: session) else { continue }
            #expect(update.needsLayout)
            #expect(update.title == "loaded")
            break
        }
        #expect(page.title == "loaded")
        #expect(page.url == embedder)
        #expect(page.inlineFrameCount == 1)
        let child = try #require(page.inlineFrames.values.first)
        #expect(child.page.url.absoluteString == "https://other.example.test/final")
        #expect(child.page.title == "child")
        let childUpdate = try await page.runDueTask(session: session)
        #expect(childUpdate?.title == nil)
        #expect(childUpdate?.history == nil)
        #expect(child.page.title == "timer")
        #expect(child.page.url.path == "/child-state")
        #expect(page.url == embedder)
        #expect(page.history.previous == nil)
        #expect(page.title == "loaded")
        try await waitUntil { FramePolicyProtocol.cancelled.withLock { $0 } }
        #expect(FramePolicyProtocol.cancelled.withLock { $0 })
        #expect(!page.observeTasks(wake).fetching)
    }

    @Test(arguments: [false, true])
    func messagesReachTheParsingFrame(_ preparingParent: Bool) async throws {
        var context = InlineFrameContext.root
        if preparingParent { context.window = WindowIdentity() }
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <body><script>
                const child = document.createElement('iframe');
                setTimeout(() => {
                  child.src = 'https://child.example.test/parsing';
                  child.onload = () => child.contentWindow.postMessage('late', '*');
                  document.body.append(child);
                  child.contentWindow.postMessage('stale', '*');
                }, 0);
                </script>
                """,
            url: embedder,
            scripting: true,
            navigationContext: .sameSite,
            inlineFrameContext: context
        )
        defer { page.close() }
        try await page.prepare(session: session)
        _ = try await page.runDueTask(session: session)
        let frame = try #require(page.inlineFrames.values.first)
        try await waitUntil { FramePolicyProtocol.paused.withLock { $0 != nil } }
        let releaseScript = try #require(FramePolicyProtocol.paused.withLock { $0 })
        // Acknowledge delivery from the listener before unblocking the parser.
        _ = try await page.evaluateConsole(
            """
            child.contentWindow.postMessage('wrong', 'https://other.example.test');
            child.contentWindow.postMessage('early', 'https://child.example.test');
            """,
            in: page.console,
            session: session
        )
        try await waitUntil {
            FramePolicyProtocol.requests.withLock { $0.contains("child.example.test/received") }
        }
        releaseScript()
        try await drainImports(on: page, session: session)
        if preparingParent { page.activateWindow() }
        while try await page.runDueTask(session: session) != nil {}
        #expect(frame.page.title == "early-loading:script:late-complete:")
    }

    @Test func messagesToSiblingFramesUsePostingOrder() async throws {
        let page = Page(
            html: """
                <title>received</title>
                <iframe srcdoc="<script>onmessage = e => parent.record(e.data)</script>"></iframe>
                <iframe srcdoc="<script>onmessage = e => parent.record(e.data)</script>"></iframe>
                <script>
                function record(value) { document.title += value; }
                onload = () => {
                    frames[1].postMessage("a", "*");
                    frames[0].postMessage("b", "*");
                    frames[1].postMessage("c", "*");
                    frames[0].postMessage("d", "*");
                };
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        #expect(page.title == "receivedabcd")
        #expect(page.diagnostics.isEmpty)
    }

    @Test(arguments: ["", "sandbox='allow-scripts'"])
    func windowMessagesRespectOriginsAndTransferPorts(_ sandbox: String) async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <body><iframe name=peer \(sandbox) src="https://child.example.test/echo"></iframe>
                <script>
                const frame = document.querySelector('iframe'), peerWindow = frame.contentWindow;
                const {port1, port2} = new MessageChannel();
                port1.onmessage = e => document.title += ':' + e.data;
                onmessage = e => {
                  if (e.source === peerWindow && e.isTrusted) document.title += ':' + e.origin + ':' + e.data;
                };
                frame.onload = () => {
                  if (peerWindow !== frame.contentWindow || peerWindow !== frames[0] ||
                      frames.peer !== peerWindow || peerWindow.closed) return;
                  try { peerWindow.document; } catch(e) { document.title = e.name; }
                  peerWindow.postMessage('wrong');
                  peerWindow.postMessage('tuple', 'https://CHILD.example.test:443/path');
                  const data = {value: 'echo', port: port2};
                  peerWindow.postMessage(data, {targetOrigin: '*', transfer: [port2]});
                  data.value = 'changed';
                  Promise.resolve().then(() => document.title += ':sent');
                };
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.title == "SecurityError:sent")
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        let origin = sandbox.isEmpty ? "https://child.example.test" : "null"
        let tuple = sandbox.isEmpty ? ":\(origin):tuple" : ""
        #expect(page.title == "SecurityError:sent\(tuple):\(origin):echo:port")
        #expect(page.diagnostics.isEmpty)
    }

    @Test(arguments: ["", "sandbox='allow-scripts'", "sandbox"])
    func inlineFrameSenderUsesItsOwnOrigin(_ sandbox: String) async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <title>ready</title><body>
                <iframe \(sandbox) srcdoc="<script>
                  let result = origin;
                  if (location.href !== 'about:srcdoc' || document.URL !== location.href) result = 'unexpected';
                  if (origin === 'null' && document.domain) result = 'unexpected';
                  try { document.cookie; } catch (e) { result += '/' + e.name; }
                  try { localStorage; } catch (e) { result += '/' + e.name; }
                  const initial = Object.getOwnPropertyDescriptor(window, 'origin');
                  if (typeof initial.get !== 'function' || typeof initial.set !== 'function') result = 'no accessor';
                  const replacement = {};
                  if (self !== window || frames !== window) result = 'wrong window alias';
                  window.frames = [];
                  window.self = replacement;
                  if (!Array.isArray(frames) || self !== replacement || window === self) result = 'alias not replaced';
                  window.origin = replacement;
                  const own = Object.getOwnPropertyDescriptor(window, 'origin');
                  if (origin !== replacement || !own.writable || !own.enumerable || !own.configurable)
                    result = 'not replaced';
                  parent.postMessage('same');
                  parent.postMessage(result, '*');
                </script>"></iframe>
                <script>
                onmessage = e => {
                  if (e.source === frames[0]) document.title += '|' + e.origin + ':' + e.data;
                };
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        let expected =
            switch sandbox {
            case "":
                "ready|https://embedder.example.test:same|https://embedder.example.test:https://embedder.example.test"
            case "sandbox": "ready"
            default: "ready|null:null/SecurityError/SecurityError"
            }
        #expect(page.title == expected)
    }

    @Test(arguments: [false, true])
    func nestedParserMessagesReachTheEmbeddingDocument(_ indirect: Bool) async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let frame =
            indirect
            ? #"<iframe srcdoc="<iframe src='/notify'></iframe>"></iframe>"#
            : #"<iframe src="https://child.example.test/relay"></iframe>"#
        let page = Page(
            html: """
                \(frame)
                <script>
                onmessage = e => {
                  if (frames[0].length === 1 && (e.source === frames[0] || e.source === frames[0][0]))
                    document.title = e.data;
                };
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        #expect(page.title == "ready")
    }

    @Test func srcdocInheritsAnOpaqueOriginUntilNavigation() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <base href="/assets/"><title>start</title>
                <iframe srcdoc="<script>
                  const a = document.createElement('a');
                  a.href = 'item';
                  parent.postMessage(a.href);
                </script>"></iframe>
                <script>
                const f = document.querySelector('iframe');
                f.onload = () => {
                  document.title += ':load';
                  f.setAttribute('sandbox', 'allow-scripts');
                };
                onmessage = e => document.title += ':' + e.origin + ':' + e.data;
                </script>
                """,
            url: URL(fileURLWithPath: "/sample/index.html")
        )
        defer { page.close() }
        try await page.prepare(session: session)
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        #expect(page.title == "start:load:null:file:///assets/item")
    }

    @Test func popupEscapeSandboxTokenKeepsSameOriginAccess() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <title>start</title>
                <iframe sandbox="allow-same-origin allow-popups allow-popups-to-escape-sandbox"
                        srcdoc="<p>Inside</p>"></iframe>
                <script>
                const frame = document.querySelector('iframe');
                frame.onload = () => {
                  try {
                    const body = frame.contentWindow.document.body;
                    frame.style.height = body.scrollHeight + 50 + 'px';
                    document.title = [body.textContent, frame.contentDocument.body.textContent,
                      frame.style.height].join('|');
                  } catch (error) {
                    document.title = error.name;
                  }
                };
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        #expect(page.title.hasPrefix("Inside|Inside|"))
    }

    @Test func sandboxIgnoresUnsupportedAndUnknownTokensWhileEnforcingRecognizedFlags() async throws {
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())

        // Standard unimplemented tokens alongside recognized tokens load cleanly
        // and preserve scripts, same-origin access, and form submission.
        FramePolicyProtocol.reset()
        let full = Page(
            html: """
                <iframe sandbox="allow-forms allow-popups allow-same-origin allow-scripts allow-top-navigation allow-modals allow-popups-to-escape-sandbox allow-storage-access-by-user-activation"
                        src="/editor"></iframe>
                <script>
                const frame = document.querySelector('iframe');
                frame.onload = () => {
                  document.title = frame.contentDocument ? frame.contentWindow.location.pathname : 'opaque';
                };
                </script>
                """,
            url: embedder
        )
        defer { full.close() }
        try await full.prepare(session: session)
        #expect(full.inlineFrames.values.first?.page.url.path == "/save")
        #expect(full.title == "/save")
        #expect(FramePolicyProtocol.submissions.withLock { $0 } == ["GET /save?q=updated"])

        // Unknown/future tokens do not block frame loads, and omitted flags stay enforced.
        FramePolicyProtocol.reset()
        let unknown = Page(
            html: """
                <iframe sandbox="allow-scripts allow-future-feature" src="/echo"></iframe>
                <iframe sandbox="allow-scripts allow-future-feature" src="/editor"></iframe>
                <script>
                const [echo, editor] = document.querySelectorAll('iframe');
                onmessage = e => {
                  if (e.source === echo.contentWindow) {
                    document.title = [
                      e.origin,
                      e.data,
                      echo.contentDocument === null,
                      editor.contentDocument === null,
                    ].join(':');
                  }
                };
                echo.onload = () => echo.contentWindow.postMessage('ping', '*');
                </script>
                """,
            url: embedder
        )
        defer { unknown.close() }
        try await unknown.prepare(session: session)
        while unknown.nextTaskDeadline != nil { _ = try await unknown.runDueTask(session: session) }
        #expect(unknown.title == "null:ping:true:true")
        #expect(FramePolicyProtocol.submissions.withLock { $0 }.isEmpty)

        // Bare sandbox and unimplemented-only tokens still load the frame while
        // keeping scripts, same-origin access, and forms restricted.
        for attribute in ["sandbox", "sandbox='allow-modals'"] {
            FramePolicyProtocol.reset()
            let restricted = Page(
                html: """
                    <iframe \(attribute) src="/editor"></iframe>
                    <script>
                    const frame = document.querySelector('iframe');
                    frame.onload = () => {
                      document.title = frame.contentDocument === null ? 'opaque' : 'exposed';
                    };
                    </script>
                    """,
                url: embedder
            )
            defer { restricted.close() }
            try await restricted.prepare(session: session)
            let child = try #require(restricted.inlineFrames.values.first?.page)
            #expect(child.url.path == "/editor")
            #expect(child.document.descendants.contains { $0.tag == "form" })
            #expect(restricted.title == "opaque")
            #expect(FramePolicyProtocol.submissions.withLock { $0 }.isEmpty)
        }
    }

    @Test func sandboxedDocumentHasWindowGlobalsButDoesNotRunAuthorScripts() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <title>start</title><body>
                <iframe sandbox="allow-same-origin" srcdoc="
                  <button onclick='parent.document.title += 1'>test</button>
                  <script>parent.document.title += 2</script>"></iframe>
                <iframe sandbox></iframe>
                <script>
                  const [local, opaque] = document.querySelectorAll('iframe');
                  function inspect() {
                    const w = local.contentWindow;
                    return [w.document === local.contentDocument, typeof w.Array, typeof w.eval].join('/');
                  }
                  document.title = inspect();
                  local.onload = () => {
                    document.title += '|' + inspect();
                    const doc = local.contentDocument;
                    doc.querySelector('button').click();
                    const script = doc.createElement('script');
                    script.textContent = 'parent.document.title += 3';
                    doc.body.appendChild(script);
                    try { opaque.contentWindow.Array; }
                    catch (e) { document.title += '|' + e.name; }
                  };
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.title == "true/function/function|true/function/function|SecurityError")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func scriptlessSrcdocExposesLayoutMetricsToItsEmbedder() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <title>start</title>
                <iframe sandbox="allow-same-origin allow-popups-to-escape-sandbox"
                        srcdoc="<style>body{margin:0}</style><div style='height:240px'>Inside</div>"></iframe>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        _ = page.layout(viewport: CGSize(width: 800, height: 600))
        _ = try await page.evaluateConsole(
            "document.title = String(document.querySelector('iframe').contentWindow.document.body.scrollHeight)",
            in: page.console,
            session: session
        )
        #expect(page.title == "240")
    }

    @Test(arguments: [false, true])
    func frameNavigationUsesParentPolicyAndSubresourcesRequireDelegation(_ delegated: Bool) async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let url = embedder.appendingPathComponent(delegated ? "allow" : "deny")
        let log = NetworkLog()
        log.isRecording = true
        let page = try await Page.load(
            url,
            session: session,
            viewport: .init(size: .init(width: 640, height: 480), scale: 1.5),
            preferences: .init(dark: true, reducedMotion: false, reducedTransparency: true),
            networkLog: log,
            waitingFor: .windowLoad()
        )
        defer { page.close() }
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        let requests = log.snapshot
        func headers(_ path: String) throws -> [String: [String]] {
            try #require(requests.first { $0.address.hasSuffix(path) }).requestHeaders
        }
        let frame = try headers("/embedded")
        #expect(frame["sec-ch-ua-arch"] != nil)
        #expect(frame["sec-ch-ua-mobile"] == nil)
        #expect(frame["sec-ch-viewport-width"] == nil)
        let child = try headers("/child.css")
        #expect((child["sec-ch-ua-arch"] != nil) == delegated)
        #expect(child["sec-ch-ua-mobile"] == nil)
        #expect(child["sec-ch-ua-bitness"] == nil)
        let top = try headers("/parent.css")
        #expect(top["sec-ch-viewport-width"] == ["640"])
        #expect(top["sec-ch-dpr"] == ["1.5"])
        #expect(top["sec-ch-prefers-color-scheme"] == ["\"dark\""])
        #expect(top["sec-ch-prefers-reduced-transparency"] == ["\"reduce\""])
        #expect(page.title == "brands,mobile,platform")
        let next = try await session.navigate(to: URL(string: "https://child.example.test/other")!)
        #expect(next.acceptedClientHints.isEmpty)
    }

    @Test(arguments: [false, true])
    func frameFetchUsesTheActiveDocumentsBaseAndPolicy(_ dynamic: Bool) async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <iframe src="/view\(dynamic ? "?dynamic" : "")" allow="ch-ua-mobile 'none'"></iframe>
                <script>
                const child = document.querySelector("iframe");
                async function read() {
                  const request = child.contentWindow.fetch;
                  const reason = {};
                  try { await request("cancelled", {signal: AbortSignal.abort(reason)}); return; }
                  catch (error) { if (error !== reason) return; }
                  const response = await request("result");
                  if (request !== child.contentWindow.fetch || !(response instanceof Response)) return;
                  const text = await response.text();
                  try { await request("https://other.example.test/blocked"); }
                  catch (e) { document.title = text + ":" + e.name; }
                }
                child.onload = () => \(dynamic ? "child.contentWindow.postMessage('move', '*')" : "read()");
                onmessage = read;
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session, policyHeaders: ["connect-src 'none'"])
        try await drainImports(on: page, session: session)
        let path = dynamic ? "/moved/result" : "/assets/result"
        #expect(page.title == "restricted:TypeError")
        #expect(
            FramePolicyProtocol.requests.withLock { $0 } == [
                "embedder.example.test/view", "embedder.example.test" + path,
            ]
        )
        #expect(
            FramePolicyProtocol.headers.withLock { $0[path] } == "https://embedder.example.test/"
                + (dynamic ? "updated" : "view")
        )
    }

    @Test func initialFrameFetchInheritsTheParentBaseAndRechecksAfterCoercion() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <base href="/initial/"><iframe allow="ch-ua-mobile 'none'"></iframe>
                <script>
                const frame = document.querySelector("iframe");
                const request = frame.contentWindow.fetch;
                request("result").then(r => r.text()).then(text => {
                  request({toString() { frame.remove(); return "detached" }})
                    .catch(e => document.title = text + ":" + e.name);
                });
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.title == "restricted:TypeError")
        #expect(FramePolicyProtocol.requests.withLock { $0 } == ["embedder.example.test/initial/result"])
    }

    @Test(arguments: ["", "sandbox='allow-same-origin'"])
    func savedFrameGlobalsCannotFollowAWindowAcrossDocuments(sandbox: String) async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <title>start</title><iframe \(sandbox) src=/one></iframe><script>
                const frame = document.querySelector("iframe");
                let saved, originalArray, raw;
                frame.onload = async () => {
                  if (!saved) {
                    saved = frame.contentWindow.fetch;
                    originalArray = frame.contentWindow.Array;
                    raw = frame.contentWindow.JSON.rawJSON("1");
                    frame.src = "/two";
                    return;
                  }
                  if (frame.getAttribute("src") === "/two") {
                    if (saved === frame.contentWindow.fetch) return;
                    try { originalArray.isArray([]); }
                    catch (e) { document.title += ':' + e.name; }
                    try { JSON.isRawJSON(raw); }
                    catch (e) { document.title += ':' + e.name; }
                    try { await saved("/stale"); }
                    catch { document.title += ":stale"; }
                    frame.src = "https://child.example.test/next";
                  } else {
                    try { frame.contentWindow.fetch; }
                    catch (e) { document.title += ":" + e.name; }
                  }
                };
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.title == "start:SecurityError:SecurityError:stale:SecurityError")
        #expect(
            FramePolicyProtocol.requests.withLock { $0 } == [
                "embedder.example.test/one", "embedder.example.test/two", "child.example.test/next",
            ]
        )
    }

    @Test func detachingTheFetchClientCancelsItsTransfer() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <title>start</title><iframe src=/one></iframe><script>
                const frame = document.querySelector("iframe");
                frame.onload = () => frame.contentWindow.fetch("/held")
                  .catch(e => document.title = e.name);
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await waitUntil {
            FramePolicyProtocol.requests.withLock { $0.contains("embedder.example.test/held") }
        }
        try #require(FramePolicyProtocol.requests.withLock { $0.contains("embedder.example.test/held") })
        _ = try await page.evaluateConsole(
            "document.querySelector('iframe').remove()",
            in: page.console,
            session: session
        )
        try #require(page.inlineFrameCount == 0)
        try await drainImports(on: page, session: session)
        // URLProtocol.stopLoading runs independently of promise rejection.
        try await waitUntil { FramePolicyProtocol.cancelled.withLock { $0 } }
        #expect(FramePolicyProtocol.cancelled.withLock { $0 })
        #expect(page.title == "TypeError")
    }

    @Test(
        "A frame commits the document its response type calls for, never parsing text or images as HTML",
        arguments: [
            ("note.txt", "0|1|pre|true|undefined|CSS1Compat|<p>x</p><script>parent.ran = true</script>"),
            ("script.js", "0|1|pre|true|undefined|CSS1Compat|<p>x</p><script>parent.ran = true</script>"),
            ("data.json", #"0|1|pre|true|undefined|CSS1Compat|{"value":"<p>å</p>"}"#),
            ("data+json", #"0|1|pre|true|undefined|CSS1Compat|{"value":"<p>å</p>"}"#),
            ("pixel.png", "0|1|img|true|undefined|CSS1Compat|"),
            ("vector.svg", "0|0|svg|http://www.w3.org/2000/svg|undefined|CSS1Compat|"),
            ("data.xml", "0|0|root||undefined|CSS1Compat|"),
            ("custom.xml", "0|0|root||undefined|CSS1Compat|"),
            (
                "broken.xml",
                "0|0|parsererror|http://www.mozilla.org/newlayout/xml/parsererror.xml|undefined|CSS1Compat|"
            ),
        ]
    )
    func frameDocumentFollowsResponseType(path: String, expected: String) async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <iframe src="https://embedder.example.test/\(path)"></iframe>
                <script>
                const frame = document.querySelector('iframe');
                frame.onload = () => {
                  const d = frame.contentDocument;
                  const first = d.body ? d.body.firstElementChild : d.documentElement;
                  document.title = [
                    d.getElementsByTagName('p').length,
                    d.body ? d.body.children.length : 0,
                    first.localName,
                    d.body ? (first.localName !== 'img' || first.src.endsWith('/\(path)')) : first.namespaceURI,
                    typeof ran,
                    d.compatMode,
                    d.body ? d.body.textContent : '',
                  ].join('|');
                };
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        #expect(page.title == expected)
        #expect(page.diagnostics.isEmpty, "\(page.detailedDiagnosticSummary ?? "") ")
    }

    @Test func visitedLinkColorIsPaintOnlyAfterFrameNavigation() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <style>
                a:link {color:blue; -webkit-text-fill-color:currentcolor}
                a:visited {color:red; display:none}
                </style>
                <iframe src="/one?x"></iframe>
                <a href="./one?x#part">seen</a> <a href="/one?y">new</a>
                <script>onload = () => {
                    const a = document.querySelector('a');
                    document.title = [a.matches(':visited'), a.matches(':link'), getComputedStyle(a).color].join('|')
                }</script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.title == "false|true|rgb(0, 0, 255)")
        let layout = page.layout(viewport: CGSize(width: 640, height: 320))
        var colors = [String: Color]()
        for case .text(let text, _, let color, _, _) in layout.displayList.commands {
            colors[text] = color
        }
        #expect(colors["seen"] == Color(1, 0, 0, 1))
        #expect(colors["new"] == Color(0, 0, 1, 1))
    }

    @Test func elementsNameTheDestinationOfTheirRequests() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <link rel="stylesheet" href="/parent.css">
                <script src="/script.js"></script>
                <img src="/pixel.png">
                <iframe src="/note.txt"></iframe>
                <object data="/vector.svg"></object>
                <script>fetch("/data.xml")</script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        let expected = [
            "/parent.css": "style", "/script.js": "script", "/pixel.png": "image", "/note.txt": "iframe",
            "/vector.svg": "object", "/data.xml": "empty",
        ]
        try await waitUntil { FramePolicyProtocol.destinations.withLock { $0.count == expected.count } }
        #expect(FramePolicyProtocol.destinations.withLock { $0 } == expected)
        let referrers = FramePolicyProtocol.headers.withLock { $0 }
        for path in expected.keys { #expect(referrers[path] == embedder.absoluteString, "\(path)") }
    }

    @Test func framesReportTheirAncestorsAndStorageAccess() async throws {
        let report = """
            document.hasStorageAccess().then(access => top.postMessage(
              [name, access, location.ancestorOrigins.length, ...location.ancestorOrigins].join(), `*`));
            """
        let page = Page(
            html: """
                <title>waiting</title><script>
                const log = [];
                onmessage = async event => {
                  if (log.push(event.data) < 3) return;
                  const own = location.ancestorOrigins, frame = frames[0].location.ancestorOrigins;
                  const inactive = new Document().hasStorageAccess().catch(e => e.name);
                  document.title = [...log.sort(), own instanceof DOMStringList, own === location.ancestorOrigins,
                    own.length, own.item(0), frame.contains(origin), await document.hasStorageAccess(),
                    await inactive].join(" ");
                };
                </script>
                <iframe name="a" srcdoc="<script>\(report)</script>"></iframe>
                <iframe name="b" sandbox="allow-scripts" srcdoc="<script>\(report)</script>
                  <iframe name='c' srcdoc='<script>\(report)</script>'></iframe>"></iframe>
                """,
            url: embedder
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        for _ in 0..<200 where page.title == "waiting" {
            while try await page.runDueTask(session: session) != nil {}
            try await Task.sleep(for: .milliseconds(5))
        }
        let origin = "https://embedder.example.test"
        #expect(
            page.title
                == "a,true,1,\(origin) b,false,1,\(origin) c,false,2,null,\(origin) true true 0 true true InvalidStateError"
        )
    }

    @Test func windowNamesCanChangeAndSurviveNavigation() async throws {
        let page = Page(
            html: """
                <title>waiting</title><script>
                const log = [name];
                name = 7;
                log.push(typeof name, name);
                onmessage = event => {
                  if (log.push(event.data) < 5) document.querySelector("iframe").srcdoc += " ";
                  else document.title = log.join();
                };
                </script>
                <iframe name="first" srcdoc="<script>parent.postMessage(name, '*'); name = 'second'</script>"></iframe>
                """,
            url: embedder
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        for _ in 0..<200 where page.title == "waiting" {
            while try await page.runDueTask(session: session) != nil {}
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(page.title == ",string,7,first,second")
    }

    @Test func lastModifiedIsTheResponseTimeInLocalTime() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <iframe src="/data.xml"></iframe>
                <script>
                document.querySelector('iframe').onload = event => {
                  const text = event.target.contentDocument.lastModified;
                  const format = /^\\d{2}\\/\\d{2}\\/\\d{4} \\d{2}:\\d{2}:\\d{2}$/;
                  document.title = [
                    new Date(text).getTime() === Date.UTC(2024, 0, 2, 3, 4, 5),
                    format.test(text), format.test(document.lastModified),
                    Math.abs(new Date(document.lastModified) - Date.now()) < 5000
                  ].join();
                };
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await waitUntil { !page.title.isEmpty }
        #expect(page.title == "true,true,true,true")
    }

    @Test func embeddedDocumentsAndImageFallback() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <object data="/vector.svg" onload="document.title = this.getSVGDocument() === this.contentDocument &amp;&amp; this.contentDocument.documentElement.localName">missing</object>
                <object data="/tile.gif?absent"><object data="/tile.gif"><span>alternative</span></object></object>
                <object data="/pixel.png"><span>invalid</span></object>
                <object data="https://child.example.test/allowed"></object>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.title == "svg")
        let layout = page.layout(viewport: CGSize(width: 640, height: 320))
        let objects = page.document.descendants.filter { $0.tag == "object" }
        let spans = page.document.descendants.filter { $0.tag == "span" }
        #expect(layout.frames[ObjectIdentifier(objects[2])]?.size == CGSize(width: 2, height: 1))
        #expect(layout.frames[ObjectIdentifier(spans[0])] == nil)
        #expect(layout.frames[ObjectIdentifier(spans[1])] != nil)
        _ = try await page.evaluateConsole(
            "document.title = Array.from(document.querySelectorAll('object'), o => o.contentDocument === null).join()",
            in: page.console,
            session: session
        )
        #expect(page.title == "false,true,true,true,true")
    }

    @Test func topLevelNavigationHonorsTheResponseType() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let origin = embedder.deletingLastPathComponent()
        let xml = try await Page.load(
            origin.appendingPathComponent("page.xhtml"),
            session: session,
            waitingFor: .windowLoad()
        )
        defer { xml.close() }
        #expect(xml.title == "application/xhtml+xml")

        let text = try await Page.load(
            origin.appendingPathComponent("note.txt"),
            session: session,
            waitingFor: .windowLoad()
        )
        defer { text.close() }
        let pre = try #require(text.document.descendants.first { $0.tag == "pre" })
        #expect(pre.textContent.contains("<script>"))
        #expect(!text.document.descendants.contains { $0.tag == "script" })

        let legacy = try await Page.load(
            origin.appendingPathComponent("legacy.txt"),
            session: session,
            waitingFor: .windowLoad()
        )
        defer { legacy.close() }
        let legacyPre = try #require(legacy.document.descendants.first { $0.tag == "pre" })
        #expect(legacyPre.textContent == "あ")

        let json = try await Page.load(
            origin.appendingPathComponent("data.json"),
            session: session,
            waitingFor: .windowLoad()
        )
        defer { json.close() }
        #expect(json.document.documentCharset == "UTF-8")
        let jsonPre = try #require(json.document.descendants.first { $0.tag == "pre" })
        #expect(jsonPre.textContent == #"{"value":"<p>å</p>"}"#)
    }

    @Test(arguments: [
        ("windows-1252", "/unlabelled", "", "windows-1252", "€"),
        ("windows-1252", "/unlabelled?meta", "", "UTF-8", "�"),
        ("windows-1252", "/unlabelled?header", "", "UTF-8", "�"),
        ("windows-1252", "/unlabelled", "sandbox", "UTF-8", "�"),
        ("windows-1252", "/unlabelled?sandbox", "", "UTF-8", "�"),
        ("windows-1252", "https://child.example.test/unlabelled", "", "UTF-8", "�"),
        ("UTF-16BE", "/unlabelled", "", "UTF-8", "�"),
    ])
    func htmlFramesInheritOnlyAnEligibleParentEncoding(
        parent: String,
        source: String,
        sandbox: String,
        charset: String,
        text: String
    ) async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(html: "<iframe \(sandbox) src='\(source)'></iframe>", url: embedder)
        defer { page.close() }
        page.document.documentCharset = parent
        try await page.prepare(session: session)
        let child = try #require(page.inlineFrames.values.first?.page)
        #expect(child.document.documentCharset == charset)
        #expect(child.title == text)
    }

    @Test func xhrDecodesTheResponseCharset() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <script>
                const request = new XMLHttpRequest();
                request.open("GET", "legacy.txt");
                request.onload = () => document.title = request.responseText;
                request.send();
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await waitForResult(on: page, session: session) {
            $0.title == "あ" || !$0.diagnostics.isEmpty
        }
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "あ")
    }

    @Test func onlyWellFormedXHTMLScriptsCanCallTheParent() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <title>log</title><script>function record(value) { document.title += value }</script>
                <iframe src="/markup.xml"></iframe><iframe src="/markup.xml?other"></iframe>
                <iframe src="/markup.xml?broken"></iframe>
                <iframe sandbox="allow-same-origin" src="/markup.xml?disabled"></iframe>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.title == "log:ok:loading:ready:loaded")
    }

    @Test func sameOriginShadowFrameExposesEvalAndContentDocument() async throws {
        let page = Page(
            html: """
                <div id="host"></div><script>
                const root = document.getElementById("host").attachShadow({mode: "open"});
                const frame = document.createElement("iframe");
                root.append(frame);
                const child = frame.contentWindow;
                const documentChild = frame.contentDocument;
                if (documentChild.URL !== "about:blank" || documentChild.location !== child.location)
                  throw new Error("wrong initial document");
                let result = typeof child.eval + ":" + child.eval("1 + 2");
                result += ":" + (child.document === documentChild);
                result += ":" + (documentChild.defaultView === child) + ":" + (child.frameElement === frame);
                result += ":" + (child.eval("window.frameElement !== null"));
                documentChild.title = "child";
                result += ":" + documentChild.title + ":" + child.eval("document.title");
                result += ":" + child.eval("window.fromChild = 7") + ":" + child.fromChild;
                child.fromParent = "ok";
                result += ":" + child.eval("window.fromParent");
                document.title = result;
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "function:3:true:true:true:true:child:child:7:7:ok")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func frameGlobalsUseTheOwningRealmAndRoundTripObjects() async throws {
        let page = Page(
            html: """
                <iframe srcdoc="<p>example</p>"></iframe><script>
                const f = document.querySelector('iframe');
                f.onload = () => {
                  const w = f.contentWindow;
                  const run = w.eval, marker = {};
                  w.input = marker;
                  run("let privateValue = 1; window.item = {count: 2, add(n) { this.count += n; }}");
                  run("Object.defineProperty(window, 'answer', {get() { item.count++; return 42; }})");
                  if (!("answer" in w) || !Object.getOwnPropertyNames(w).includes("answer"))
                    throw new Error("missing property");
                  const item = w.item;
                  item.add(3);
                  const list = run("[item, input]");
                  const raw = w.JSON.rawJSON("1.00");
                  const boxed = run("Object.assign(new Number(2), { valueOf() { return 4; } })");
                  let thrown;
                  try { run("throw input"); } catch (e) { thrown = e; }
                  const checks = {
                    lexical: run("typeof privateValue") === "undefined",
                    raw: JSON.isRawJSON(raw) && JSON.stringify(raw) === "1.00" &&
                      !JSON.isRawJSON(new Proxy(raw, {})) && !JSON.isRawJSON(run("new Proxy(JSON.rawJSON('1'), {})")),
                    boxed: JSON.stringify([boxed, new w.Boolean(false), new w.String("s")]) === '[4,false,"s"]',
                    options: JSON.stringify({a: 1, b: 2}, [new w.String("a")], new w.Number(1)) ===
                      '{\\n "a": 1\\n}',
                    getter: w.item.count === 5 && w.answer === 42,
                    identity: item === run("item") && run === w.eval && w.eval(marker) === marker,
                    globals: run("window") === w && run("document") === f.contentDocument,
                    array: list[0] === item && list[1] === marker && Array.isArray(list),
                    exception: thrown === marker,
                    constructor: new w.Array() instanceof w.Array,
                    buffers: w.crypto.getRandomValues(new Uint8Array(3)).length === 3 &&
                      new w.TextDecoder().decode(new TextEncoder().encode("ab")) === "ab" &&
                      new TextDecoder().decode(run("new Uint8Array([99]).buffer")) === "c",
                    symbols: w.Symbol.iterator === Symbol.iterator && w.Symbol.for("a") === Symbol.for("a") &&
                      w.Symbol.keyFor(Symbol.for("a")) === "a" && w.Symbol("a") !== Symbol("a"),
                    iteration: [...run("[1, 2]")].join() === "1,2" && new w.Map([[1, 2]]).get(1) === 2,
                    definition: Object.defineProperty(w, "fixed", {value: 7}).fixed === 7 && run("fixed") === 7 &&
                      Object.getOwnPropertyDescriptor(w, "fixed").configurable === false &&
                      Object.defineProperty(item, "size", {get: () => 9, configurable: true}).size === 9,
                    frozen: Object.isFrozen(Object.freeze(run("window.kept = {a: 1}"))) &&
                      run("Object.isFrozen(kept)"),
                    species: w.Array.prototype.slice.call([1, 2, 3], 1).join() === "2,3" &&
                      Array.prototype.map.call(list, x => 1).join() === "1,1",
                    window: w instanceof w.Window && Object.getPrototypeOf(w) === w.Window.prototype &&
                      Object.prototype.toString.call(w) === "[object Window]",
                    deletion: delete w.kept && run("typeof kept") === "undefined",
                    missing: !("absent" in w)
                  };
                  let reads = 0;
                  const original = w.Array;
                  const derived = run("(class extends Array {})");
                  Object.defineProperty(original, Symbol.species, {get() { reads++; return Array; }});
                  w.Array = function Replacement() {};
                  const copy = Array.prototype.slice.call(list);
                  checks.localDefault = Object.getPrototypeOf(copy) === Array.prototype && reads === 0;
                  checks.customSpecies = [new Proxy(original, {}), derived].every(C => {
                    const before = reads;
                    list.constructor = C;
                    Array.prototype.slice.call(list);
                    return reads === before + 1;
                  });
                  document.title = Object.keys(checks).filter(k => !checks[k]).join() || w.document.URL;
                };
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "about:srcdoc")
    }

    @Test func constructorFallbackUsesTheRealmOfTheNewTarget() async throws {
        let page = Page(
            html: """
                <iframe srcdoc="<p>example</p>"></iframe><script>
                const frame = document.querySelector("iframe");
                frame.onload = () => {
                  const other = frame.contentWindow;
                  const target = other.eval("(function C() {})");
                  const arrayPrototype = other.Array.prototype;
                  target.prototype = null;
                  const first = Reflect.construct(WebAssembly.Memory, [{initial: 0}], target);
                  const memoryPrototype = other.WebAssembly.Memory.prototype;
                  const errorPrototype = other.WebAssembly.CompileError.prototype;
                  other.Array = function Replacement() {};
                  other.WebAssembly = {};
                  const bound = target.bind(null);
                  let reads = 0;
                  const wrapped = new Proxy(bound, {get(obj, name) {
                    if (name === "prototype") { reads++; return false; }
                    return Reflect.get(obj, name);
                  }});
                  const proto = (ctor, next, args = []) => Object.getPrototypeOf(Reflect.construct(ctor, args, next));
                  const checks = {
                    direct: proto(Array, target) === arrayPrototype,
                    nested: proto(Array, wrapped) === arrayPrototype && reads === 1,
                    foreign: proto(Object, target) === other.Object.prototype,
                    first: Object.getPrototypeOf(first) === memoryPrototype,
                    memory: proto(WebAssembly.Memory, bound, [{initial: 0}]) === memoryPrototype,
                    error: proto(WebAssembly.CompileError, target) === errorPrototype,
                    ordinary: proto(function Local() {}, bound) === other.Object.prototype
                  };
                  const explicit = {};
                  target.prototype = explicit;
                  checks.explicit = proto(Array, target) === explicit;
                  checks.custom = proto(WebAssembly.Memory, target, [{initial: 0}]) === explicit;
                  document.title = Object.keys(checks).filter(k => !checks[k]).join() || 'ok';
                };
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func movingAFrameDiscardsItsBrowsingContext() async throws {
        let page = Page(
            html: """
                <div></div><iframe></iframe>
                <script>
                const frame = document.querySelector('iframe'), original = frame.contentWindow;
                document.querySelector('div').appendChild(frame);
                if (original.closed && frame.contentWindow !== original) document.title = 'new window';
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "new window")
    }

    @Test(arguments: ["", "srcdoc='<p>example</p>'"])
    func aRemovedFrameKeepsItsRealm(attribute: String) async throws {
        let page = Page(
            html: """
                <iframe \(attribute)></iframe><script>
                addEventListener('load', () => {
                  const frame = document.querySelector('iframe'), w = frame.contentWindow, d = w.document;
                  const run = w.eval, mine = {count: 1};
                  w.setTimeout(() => document.title += ':timer', 0);
                  frame.remove();
                  w.item = mine;
                  run("item.count++; var list = [item]");
                  const checks = {};
                  for (const [name, check] of Object.entries({
                    state: () => w.closed && w.parent === null && w.top === null && w.frameElement === null,
                    location: () => w.location.href === "about:blank",
                    document: () => w.document === d && d.defaultView === null && d.createElement("p").tagName === "P",
                    builtIns: () => w.Array.prototype.slice.call([1, 2]).length === 2 && new w.Map([[1, 2]]).get(1) === 2,
                    events: () => {
                      let count = 0;
                      w.addEventListener("example", e => { if (e.target === w) count++; });
                      w.dispatchEvent(new w.Event("example"));
                      return count === 1;
                    },
                    identity: () => w.list[0] === mine && mine.count === 2 && w.list instanceof w.Array,
                    detached: () => frame.contentWindow === null && window.length === 0
                  })) {
                    try { checks[name] = check(); } catch (e) { checks[name + ' ' + e] = false; }
                  }
                  document.title = Object.keys(checks).filter(k => !checks[k]).join() || 'kept';
                });
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "kept")
        #expect(page.nextTaskDeadline == nil)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func droppingTheLastReferenceReleasesARemovedFrame() async throws {
        let page = Page(
            html: """
                <iframe></iframe><button></button><script>
                let saved = frames[0], list = saved.Array.of(1);
                document.querySelector('iframe').remove();
                document.querySelector('button').onclick = () => { saved = list = null; };
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        weak var child: Page?
        autoreleasepool { child = page.detachedFrames.allObjects.first }
        let context = try #require(page.scripts?.context)
        autoreleasepool { _ = context.collectCycles() }
        #expect(child != nil)
        _ = try context.evaluate("document.querySelector('button').click()")
        autoreleasepool { _ = context.collectCycles() }
        #expect(child == nil)
    }

    /// Frames that a script removes after both documents saved each other's objects.
    private static let entangled = """
        const enter = () => {
          const frame = document.createElement('iframe');
          document.body.append(frame);
          const inner = frame.contentWindow, own = { list: inner.Array.of(1) };
          own.window = () => inner;
          own.read = inner.Function('own', 'this.saved = own; return () => saved').call(inner, own);
          frame.remove();
          return own;
        };
        """

    @Test func collectingFreesOnlyRemovedFramesThatNoScriptCanReach() async throws {
        let page = Page(
            html: "<body><script>\(Self.entangled) enter(); let kept = enter(); enter();</script>",
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        let context = try #require(page.scripts?.context)
        func removedFrames() -> Int { page.detachedFrames.allObjects.count }
        _ = context.collectCycles()
        #expect(removedFrames() == 1)
        let works = try context.evaluate(
            "kept.read() === kept && kept.list[0] === 1 && kept.window().Array.of(2)[0] === 2 && kept.window().closed"
        )
        guard case .boolean(true) = works else {
            Issue.record("The kept frame no longer works")
            return
        }
        _ = try context.evaluate("kept = null")
        _ = context.collectCycles()
        #expect(removedFrames() == 0)
    }

    @Test(arguments: [
        "document.querySelector('iframe').remove()", "document.querySelector('iframe').srcdoc = 'x'",
    ])
    func replacingAnEmbedderFreesTheFramesItRemoved(action: String) async throws {
        let page = Page(
            html: """
                <iframe srcdoc="<body><script>\(Self.entangled) enter(); enter();</script>"></iframe><script></script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        weak var middle: Page?
        weak var child: Page?
        autoreleasepool {
            middle = page.inlineFrames.values.first?.page
            child = middle?.detachedFrames.allObjects.first
        }
        #expect(middle != nil && child != nil)
        let context = try #require(page.scripts?.context)
        try autoreleasepool { _ = try context.evaluate(action) }
        try await page.prepare(session: BrowserSession())
        autoreleasepool { _ = context.collectCycles() }
        #expect(child == nil)
        #expect(middle == nil)
    }

    @Test func aBlankFrameMeasuresItsWindowBeforeThePagePaints() async throws {
        let page = Page(
            html: """
                <style>iframe { border: 0 }</style><iframe></iframe><iframe width=120 height=40></iframe><script>
                document.title = [frames[0], frames[1]].map(w => w.innerWidth + 'x' + w.innerHeight).join();
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 640, height: 480))
        )
        #expect(page.title == "300x150,120x40")
    }

    @Test func aRemovedFrameEndsWithThePageThatSavedIt() async throws {
        let page = Page(
            html: """
                <iframe></iframe><script>
                const saved = frames[0];
                document.querySelector('iframe').remove();
                document.title = saved.Array.name;
                </script>
                """,
            url: embedder
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "Array")
        weak var child: Page?
        autoreleasepool { child = page.detachedFrames.allObjects.first }
        #expect(child != nil)
        autoreleasepool { page.close() }
        #expect(child == nil)
    }

    @Test func windowArgumentsAreConvertedBeforeOriginValidationAndSerialization() async throws {
        let page = Page(
            html: """
                <iframe></iframe><script>
                const w = frames[0], buffer = new ArrayBuffer(1), sentinel = {};
                let result = '';
                try { w.postMessage(0, {targetOrigin:'bad url', get transfer() { throw sentinel; }}); }
                catch (e) { if (e === sentinel) result += 'getter'; }
                const options = Object.create({
                  get transfer() {
                    result += ':transfer';
                    return { [Symbol.iterator]() {
                      return { next() { result += ':next'; return {done:true}; } };
                    }};
                  }
                });
                Object.defineProperty(options, 'targetOrigin', {
                  get() { result += ':target'; return '*'; }
                });
                w.postMessage(0, options);
                try { w.postMessage({get x(){ throw sentinel; }}, undefined, [buffer]); }
                catch (e) { result += ':' + e.name; }
                document.title = result + ':' + buffer.byteLength;
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "getter:transfer:next:target:SyntaxError:1")
    }

    @Test func windowProxiesSurviveNavigationButCloseOnRemoval() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <body><iframe src="/echo?key=value"></iframe><script>
                const f = document.querySelector('iframe'), w = f.contentWindow;
                let saved, evaluate, record;
                function denied(read) {
                  try { read(); } catch (e) { return e.name === "SecurityError"; }
                  return false;
                }
                onmessage = () => document.title += 'stale';
                f.onload = () => {
                  if (!saved) {
                    saved = w.location;
                    evaluate = w.eval;
                    record = evaluate("({value:42})");
                    if (record.value !== 42 || f.contentDocument !== w.document) return;
                    if (saved !== w.location || saved.search !== "?key=value" ||
                        new URL(saved).href !== origin + "/echo?key=value") return;
                    const ch = new MessageChannel();
                    try { w.postMessage(0, '*', [ch.port1, ch.port1]); }
                    catch (e) {
                      if (e instanceof w.DOMException && !(e instanceof DOMException)) document.title = e.name;
                    }
                    w.postMessage('discard');
                    f.src = 'https://child.example.test/echo';
                  } else {
                    if (w === f.contentWindow && w.parent === window) document.title += ':same';
                    try { w.DOMException; } catch (e) { document.title += ':' + e.name; }
                    if (!denied(() => w.location) || !denied(() => String(saved))) return;
                    if (f.contentDocument !== null || !denied(() => w.document) || !denied(() => w.frameElement) ||
                        !denied(() => evaluate("0")) || !denied(() => record.value)) return;
                    f.remove();
                    if (f.contentWindow === null && w.closed && denied(() => saved.search))
                      document.title += ':closed';
                    w.postMessage('ignore', '*');
                  }
                };
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.title == "DataCloneError:same:SecurityError:closed")
        #expect(page.nextTaskDeadline == nil)
        #expect(page.diagnostics.isEmpty)
    }

    @Test("Replacing a child with srcdoc releases its timers and does not navigate the parent")
    func replacesChildDocument() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <body><iframe id=child src=/final></iframe>
                <script>
                let loads = 0;
                const child = document.getElementById("child");
                child.addEventListener("load", () => {
                    if (++loads === 1) child.srcdoc = "<p>replacement</p>";
                    else document.title = "replaced";
                });
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.title == "replaced")
        #expect(page.url == embedder)
        #expect(page.inlineFrames.values.first?.page.document.textContent == "replacement")
        #expect(page.nextTaskDeadline == nil)
        #expect(FramePolicyProtocol.requests.withLock { $0 } == ["embedder.example.test/final"])
    }

    @Test("Reloading a network frame reloads its current document and keeps its window")
    func reloadsNetworkFrame() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <title>parent</title>
                <iframe name="widget" src="/reload-start"></iframe>
                <script>
                  const frame = document.querySelector('iframe');
                  const original = frame.contentWindow;
                  frame.setAttribute('name', 'renamed-attr');
                  let loads = 0, savedLocation;
                  frame.addEventListener('load', () => {
                    loads++;
                    const w = frame.contentWindow;
                    if (loads === 1) {
                      w.marker = 'old';
                      w.eval('location.reload()');
                    } else if (loads === 2) {
                      const selfReload = [
                        w === original,
                        w.name,
                        w.document.title,
                        w.marker === undefined,
                      ].join('/');
                      savedLocation = w.location;
                      frames[0].location.reload();
                      document.title = selfReload;
                    } else if (loads === 3) {
                      let staleError = 'none';
                      try { savedLocation.reload(); }
                      catch (e) { staleError = e.name; }
                      document.title += '|' + [
                        w === original,
                        w.name,
                        w.document.title,
                        staleError,
                      ].join('/');
                    }
                  });
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.title == "true/widget/visit 2/true|true/widget/visit 3/SecurityError")
        #expect(page.url == embedder)
        #expect(
            FramePolicyProtocol.requests.withLock { $0 } == [
                "embedder.example.test/reload-start",
                "embedder.example.test/reload-current",
                "embedder.example.test/reload-current",
                "embedder.example.test/reload-current",
            ]
        )
    }

    @Test("Reloading a srcdoc frame resets its document and keeps its window")
    func reloadsSrcdocFrame() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <title>parent</title>
                <iframe id="srcdoc" name="doc" srcdoc="<p>fresh</p><script>
                  onmessage = () => {
                    parent.selfReloads = (parent.selfReloads || 0) + 1;
                    location.reload();
                  };
                </script>"></iframe>
                <script>
                  const docFrame = document.getElementById('srcdoc');
                  const originalDoc = docFrame.contentWindow;
                  let docLoads = 0;
                  let firstCheck = '';
                  docFrame.addEventListener('load', () => {
                    docLoads++;
                    const w = docFrame.contentWindow;
                    if (docLoads === 1) {
                      w.marker = 'dirty';
                      w.document.querySelector('p').textContent = 'dirty';
                      w.postMessage('reload', '*');
                    } else if (docLoads === 2) {
                      firstCheck = [
                        w === originalDoc,
                        w.name,
                        w.location.href,
                        w.document.querySelector('p').textContent,
                        w.marker === undefined,
                        parent.selfReloads,
                      ].join('/');
                      w.marker = 'dirty2';
                      w.document.querySelector('p').textContent = 'dirty2';
                      frames[0].location.reload();
                    } else if (docLoads === 3) {
                      document.title = firstCheck + '|' + [
                        w === originalDoc,
                        w.name,
                        w.location.href,
                        w.document.querySelector('p').textContent,
                        w.marker === undefined,
                      ].join('/');
                    }
                  });
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(
            page.title
                == "true/doc/about:srcdoc/fresh/true/1|true/doc/about:srcdoc/fresh/true"
        )
        #expect(page.url == embedder)
    }

    @Test("Reloading an about:blank frame resets its document and keeps its window")
    func reloadsBlankFrame() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <title>parent</title>
                <iframe id="blank" name="empty"></iframe>
                <script>
                  const blankFrame = document.getElementById('blank');
                  const originalBlank = blankFrame.contentWindow;
                  let blankLoads = 0;
                  blankFrame.addEventListener('load', () => {
                    blankLoads++;
                    const w = blankFrame.contentWindow;
                    if (blankLoads === 1) {
                      w.marker = 'dirty';
                      w.document.body.textContent = 'dirty';
                      w.eval('location.reload()');
                    } else if (blankLoads === 2) {
                      w.document.body.textContent = 'again';
                      frames[0].location.reload();
                    } else if (blankLoads === 3) {
                      document.title = [
                        w === originalBlank,
                        w.name,
                        w.location.href,
                        w.document.body.textContent,
                        w.marker === undefined,
                      ].join('/');
                    }
                  });
                  blankFrame.contentWindow.marker = 'initial';
                  blankFrame.contentDocument.body.textContent = 'initial';
                  blankFrame.contentWindow.eval('location.reload()');
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.title == "true/empty/about:blank//true")
        #expect(page.url == embedder)
    }

    @Test("Cross-origin frame location reload throws SecurityError")
    func crossOriginFrameReloadThrowsSecurityError() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <title>parent</title>
                <iframe src="/one"></iframe>
                <script>
                  const frame = document.querySelector('iframe');
                  let saved, loads = 0;
                  frame.addEventListener('load', () => {
                    loads++;
                    if (loads === 1) {
                      saved = frames[0].location;
                      frame.src = 'https://child.example.test/next';
                    } else if (loads === 2) {
                      let direct = 'none', stale = 'none';
                      try { frames[0].location.reload(); }
                      catch (e) { direct = e.name; }
                      try { saved.reload(); }
                      catch (e) { stale = e.name; }
                      document.title = direct + '/' + stale;
                    }
                  });
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.title == "SecurityError/SecurityError")
    }

    @Test("A direct POST navigates the named frame without validation or a submit event")
    func directSubmissionTargetsTheFrame() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <form method=post action="https://child.example.test/save">
                  <input required><input name=label value=before>
                </form>
                <script>
                const form = document.forms[0], frame = document.createElement('iframe');
                let loads = 0, submits = 0;
                form.addEventListener('submit', e => { submits++; e.preventDefault(); });
                form.target = frame.name = 'sink';
                frame.addEventListener('load', () => {
                    if (++loads === 1) {
                        form.submit();
                        form.action = '/changed';
                    } else {
                        document.title = [loads, submits, frame.getAttribute('name')].join('/');
                        form.remove();
                    }
                });
                form.appendChild(frame);
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.title == "2/0/sink")
        #expect(page.url == embedder)
        #expect(page.inlineFrames.isEmpty)
        #expect(FramePolicyProtocol.requests.withLock { $0 } == ["child.example.test/save"])
        #expect(FramePolicyProtocol.submissions.withLock { $0 } == ["POST /save"])
    }

    @Test("A data URL form GET stays in its named, opaque frame")
    func dataFormTargetsAnOpaqueFrame() async throws {
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        func submit(
            _ policy: String = "",
            target: String = "result",
            sandbox: String = "",
            method: String = "get"
        ) async throws
            -> String
        {
            FramePolicyProtocol.reset()
            let page = Page(
                html: """
                    <title>idle</title><iframe name=result \(sandbox)></iframe>
                    <form target="\(target)" method="\(method)" accept-charset=iso-2022-jp><input name=q value="あ🙂z"></form>
                    <script nonce="cGFnZQ==">
                      const form = document.forms[0];
                      const code = "let access; try { access = parent.document.title } catch(e) { access = e.name }" +
                        "parent.postMessage([location.search, access, document.characterSet, isSecureContext, location.pathname.startsWith('text/html;')], '*')";
                      form.action = 'data:text/html;charset=iso-2022-jp,' +
                        encodeURIComponent('<script>' + code + '<\\/script>');
                      addEventListener('message', event => {
                        const frame = document.querySelector('iframe');
                        document.title = [event.origin, ...event.data, frame.contentDocument === null].join('|');
                      });
                      form.submit();
                    </script>
                    """,
                url: embedder
            )
            defer { page.close() }
            try await page.prepare(session: session, policyHeaders: [policy])
            try await drainImports(on: page, session: session)
            #expect(page.url == embedder)
            #expect(page.location.pending == nil)
            #expect(FramePolicyProtocol.requests.withLock { $0.isEmpty })
            return page.title
        }
        let expected =
            "null|?q=%1B%24B%24%22%1B%28B%26%23128578%3Bz|SecurityError|ISO-2022-JP|false|true|true"
        let direct = try await submit()
        #expect(direct == expected)
        let sandboxed = try await submit(
            "form-action data:; frame-src data:",
            sandbox: "sandbox=allow-scripts"
        )
        #expect(sandboxed == expected)
        #expect(try await submit("form-action 'none'") == "idle")
        #expect(try await submit("frame-src 'self'") == "idle")
        #expect(try await submit("script-src 'nonce-cGFnZQ=='") == "idle")
        #expect(try await submit("sandbox allow-scripts") == "idle")
        #expect(try await submit(sandbox: "sandbox") == "idle")
        #expect(try await submit(target: "_top") == "idle")
        #expect(try await submit(method: "post") == "idle")
    }

    @Test("An uncanceled click replaces a requested submission to the same frame")
    func requestedSubmissionAndButtonDefaultAction() async throws {
        for cancelClick in [false, true] {
            FramePolicyProtocol.reset()
            let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
            let page = Page(
                html: """
                    <iframe name=sink></iframe>
                    <form method=post target=_blank>
                      <input required name=q><input type=submit name=s value=first
                          formmethod=get formtarget=sink formaction=/save formnovalidate>
                    </form>
                    <script>
                    const form = document.forms[0], [field, button] = form.elements, log = [];
                    button.onclick = e => {
                        form.requestSubmit(button);
                        button.value = "second";
                        if (\(cancelClick)) e.preventDefault();
                    };
                    form.onsubmit = e => log.push(e.submitter.value);
                    form.onformdata = e => log.push(e.formData.get("s"));
                    button.click();
                    document.title = log.join();
                    </script>
                    """,
                url: embedder
            )
            defer { page.close() }
            try await page.prepare(session: session)
            #expect(page.diagnostics.isEmpty)
            #expect(page.title == (cancelClick ? "first,first" : "first,first,second,second"))
            let value = cancelClick ? "first" : "second"
            #expect(FramePolicyProtocol.submissions.withLock { $0 } == ["GET /save?q=&s=\(value)"])
        }
    }

    @Test("Form actions respect CSP and sandbox independently of the iframe request policy")
    func submissionPolicies() async throws {
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        func requests(_ policy: String, from source: URL? = nil) async throws -> [String] {
            FramePolicyProtocol.reset()
            let page = Page(
                html: """
                    <iframe name=destination></iframe>
                    <form target=destination action="https://embedder.example.test/save"><input name=q value="a b"></form>
                    <script>document.forms[0].submit()</script>
                    """,
                url: source ?? embedder
            )
            defer { page.close() }
            try await page.prepare(session: session, policyHeaders: [policy])
            return FramePolicyProtocol.submissions.withLock { $0 }
        }
        #expect(try await requests("form-action 'none'").isEmpty)
        #expect(try await requests("frame-src 'none'").isEmpty)
        #expect(try await requests("sandbox allow-scripts allow-same-origin").isEmpty)
        #expect(try await requests("", from: URL(filePath: "/local/form.html")).isEmpty)
        #expect(try await requests("sandbox allow-scripts allow-forms") == ["GET /save?q=a+b"])
        #expect(FramePolicyProtocol.headers.withLock { $0["/save"] } == "")
        let allowed = "default-src 'none'; script-src 'unsafe-inline'; frame-src 'self'"
        #expect(try await requests(allowed) == ["GET /save?q=a+b"])
    }

    @Test("An initial script navigates only its own context, once, with the last submission")
    func initialFormNavigation() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let address = embedder.deletingLastPathComponent().appendingPathComponent("editor")
        let top = try await Page.load(address, session: session)
        defer { top.close() }
        #expect(top.url.path == "/save")
        #expect(top.url.query == "q=updated")
        #expect(FramePolicyProtocol.submissions.withLock { $0 } == ["GET /save?q=updated"])
        #expect(FramePolicyProtocol.headers.withLock { $0["/save"] } == address.absoluteString)

        FramePolicyProtocol.reset()
        let page = Page(
            html: "<iframe sandbox='allow-forms allow-scripts allow-same-origin' src=/editor></iframe>",
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.url == embedder)
        #expect(page.inlineFrames.values.first?.page.url.path == "/save")
        #expect(FramePolicyProtocol.submissions.withLock { $0 } == ["GET /save?q=updated"])
    }

    @Test(arguments: ["load", "message"])
    func locationNavigationKeepsTheFrameAndItsDeclaredOrigin(_ event: String) async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <iframe src="https://child.example.test/forward?\(event)" allow=ch-ua-high-entropy-values></iframe>
                <script>
                const frame = document.querySelector("iframe"), proxy = frame.contentWindow;
                frame.onload = () => {
                  if (frame.contentWindow !== proxy || proxy.closed) return;
                  try { document.title = proxy.origin; }
                  catch { proxy.postMessage("continue", "*"); }
                };
                </script>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session)
        let frame = try #require(page.inlineFrames.values.first)
        if event == "message" {
            let update = try await page.runDueTask(session: session)
            #expect(update?.navigation == nil)
            try await waitForResult(on: page, session: session) { _ in !frame.isLoading }
        }
        #expect(page.title == "https://embedder.example.test")
        #expect(page.url == embedder)
        #expect(frame.page.url.path == "/arrived")
        #expect(frame.page.framePolicy?.network?.clientHints.policy?.allowsHighEntropyValues == false)
        #expect(page.nextTaskDeadline == nil)
        #expect(
            FramePolicyProtocol.requests.withLock { $0 } == [
                "child.example.test/forward", "embedder.example.test/arrived",
            ]
        )
        #expect(FramePolicyProtocol.headers.withLock { $0["/arrived"] } == "https://child.example.test/")
    }

    @Test func pendingScriptInOldFrameDoesNotBlockReplacement() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = try await Page.load(
            embedder.appendingPathComponent("pending"),
            session: session,
            waitingFor: .windowLoad(timeout: eventWaitLimit)
        )
        defer { page.close() }
        #expect(page.inlineFrames.values.first?.page.url.path == "/arrived")
        #expect(page.nextTaskDeadline == nil)
    }

    @Test(arguments: ["frame-src 'self'", "frame-src https://child.example.test"])
    func childLocationStillChecksEmbeddingPolicies(_ policy: String) async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <iframe srcdoc="<script>location.assign('https://child.example.test/deny')</script>"></iframe>
                """,
            url: embedder
        )
        defer { page.close() }
        try await page.prepare(session: session, policyHeaders: [policy])
        let requests = FramePolicyProtocol.requests.withLock { $0 }
        #expect(requests == (policy == "frame-src 'self'" ? [] : ["child.example.test/deny"]))
        #expect(page.inlineFrames.values.first?.page.url == embedder)
        #expect(page.nextTaskDeadline == nil)
    }

    @Test("The iframe referrer attribute takes priority over document policy")
    func frameRequestReferrer() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <meta name=referrer content=no-referrer>
                <iframe src=/inherited></iframe><iframe src=/override referrerpolicy=origin></iframe>
                """,
            url: embedder
        )
        try await page.prepare(session: session)
        let headers = FramePolicyProtocol.headers.withLock { $0 }
        #expect(headers["/inherited"] == "")
        #expect(headers["/override"] == "https://embedder.example.test/")
    }

    @Test("Frame load is delivered before the embedding document load")
    func deliversFrameLoadBeforeParentLoad() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html: """
                <script>
                const frame = document.createElement('iframe');
                frame.src = 'https://child.example.test/document';
                frame.addEventListener('load', () => { document.title = 'frame'; });
                document.body.append(frame);
                window.addEventListener('load', () => { document.title += '-parent'; });
                </script>
                """,
            url: embedder
        )

        try await page.prepare(session: session)

        #expect(page.title == "frame-parent")
        #expect(FramePolicyProtocol.requests.withLock { $0 } == ["child.example.test/document"])
    }
}

private final class FramePolicyProtocol: URLProtocol, @unchecked Sendable {
    static let requests = Mutex<[String]>([])
    static let submissions = Mutex<[String]>([])
    static let referrers = Mutex<[String?]>([])
    static let cookies = Mutex<[String?]>([])
    static let headers = Mutex<[String: String]>([:])
    static let destinations = Mutex<[String: String]>([:])
    static let cancelled = Mutex(false)
    static let reloadCount = Mutex(0)
    static let paused = Mutex<(@Sendable () -> Void)?>(nil)

    func finishScript() {
        Self.paused.withLock { $0 = nil }
        client?.urlProtocol(self, didLoad: Data("document.title += 'script:'".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    static func configuration() -> URLSessionConfiguration {
        .mocked(by: FramePolicyProtocol.self)
    }

    static func reset() {
        requests.withLock { $0.removeAll() }
        submissions.withLock { $0.removeAll() }
        referrers.withLock { $0.removeAll() }
        cookies.withLock { $0.removeAll() }
        headers.withLock { $0.removeAll() }
        destinations.withLock { $0.removeAll() }
        cancelled.withLock { $0 = false }
        reloadCount.withLock { $0 = 0 }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {
        if request.url?.path == "/held" { Self.cancelled.withLock { $0 = true } }
        if request.url?.path == "/pause.js" { Self.paused.withLock { $0 = nil } }
    }

    override func startLoading() {
        guard let url = request.url else { return }
        if url.path == "/save" {
            let query = url.query.map { "?" + $0 } ?? ""
            Self.submissions.withLock { $0.append((request.httpMethod ?? "") + " " + url.path + query) }
        }
        Self.requests.withLock { $0.append("\(url.host ?? "")\(url.path)") }
        Self.referrers.withLock { $0.append(request.value(forHTTPHeaderField: "Referer")) }
        Self.cookies.withLock { $0.append(request.value(forHTTPHeaderField: "Cookie")) }
        Self.headers.withLock { $0[url.path] = request.value(forHTTPHeaderField: "Referer") ?? "" }
        Self.destinations.withLock {
            $0[url.path] = request.value(forHTTPHeaderField: "Sec-Fetch-Dest")
        }
        guard url.path != "/held" else { return }
        let response: HTTPURLResponse
        switch (url.host, url.path) {
        case ("embedder.example.test", "/document/allow"), ("embedder.example.test", "/document/deny"):
            response = makeResponse(
                url,
                200,
                [
                    "Content-Type": "text/html",
                    "Accept-CH": "Sec-CH-UA-Arch, Sec-CH-Viewport-Width, Sec-CH-DPR, "
                        + "Sec-CH-Prefers-Color-Scheme, Sec-CH-Prefers-Reduced-Transparency",
                    "Permissions-Policy":
                        #"ch-ua-arch=(self "https://child.example.test"), ch-ua-mobile=(), ch-ua-high-entropy-values=()"#,
                ]
            )
        case ("child.example.test", "/embedded"):
            response = makeResponse(
                url,
                200,
                ["Content-Type": "text/html", "Accept-CH": "Sec-CH-UA-Bitness"]
            )
        case (_, "/unlabelled"):
            var fields = ["Content-Type": "text/html"]
            if url.query == "header" { fields["Content-Type"] = "text/html;charset=utf-8" }
            if url.query == "sandbox" { fields["Content-Security-Policy"] = "sandbox" }
            response = makeResponse(url, 200, fields)
        case ("embedder.example.test", "/note.txt"):
            response = makeResponse(url, 200, ["Content-Type": "text/plain; charset=utf-8"])
        case ("embedder.example.test", "/data.json"):
            response = makeResponse(url, 200, ["Content-Type": "application/json; charset=windows-1252"])
        case ("embedder.example.test", "/data+json"):
            response = makeResponse(
                url,
                200,
                ["Content-Type": "application/example+json; charset=windows-1252"]
            )
        case ("embedder.example.test", "/legacy.txt"):
            response = makeResponse(url, 200, ["Content-Type": "text/plain; charset=shift_jis"])
        case ("embedder.example.test", "/script.js"):
            response = makeResponse(url, 200, ["Content-Type": "text/javascript"])
        case ("embedder.example.test", "/tile.gif"):
            response = makeResponse(url, url.query == nil ? 200 : 404, ["Content-Type": "image/gif"])
        case ("embedder.example.test", "/markup.xml"):
            response = makeResponse(url, 200, ["Content-Type": "text/xml"])
        case ("embedder.example.test", "/page.xhtml"):
            response = makeResponse(url, 200, ["Content-Type": "application/xhtml+xml"])
        case ("embedder.example.test", "/pixel.png"):
            response = makeResponse(url, 200, ["Content-Type": "image/png"])
        case ("embedder.example.test", "/vector.svg"):
            response = makeResponse(url, 200, ["Content-Type": "image/svg+xml"])
        case ("embedder.example.test", "/data.xml"), ("embedder.example.test", "/broken.xml"):
            response = makeResponse(
                url,
                200,
                ["Content-Type": "application/xml", "Last-Modified": "Tue, 02 Jan 2024 03:04:05 GMT"]
            )
        case ("embedder.example.test", "/custom.xml"):
            response = makeResponse(url, 200, ["Content-Type": "text/vnd.example+xml"])
        case (_, "/child.css"), (_, "/parent.css"):
            response = makeResponse(url, 200, ["Content-Type": "text/css"])
        case ("child.example.test", "/redirect"):
            response = makeResponse(url, 302, ["Location": "https://blocked.example.test/final"])
        case ("child.example.test", "/redirect-referrer"):
            response = makeResponse(
                url,
                302,
                [
                    "Location": "https://other.example.test/final",
                    "Referrer-Policy": "no-referrer",
                ]
            )
        case ("child.example.test", "/ancestors"):
            response = makeResponse(
                url,
                200,
                [
                    "Content-Security-Policy":
                        "frame-ancestors https://embedder.example.test https://outer.example.test"
                ]
            )
        case ("child.example.test", "/restricted-ancestors"):
            response = makeResponse(
                url,
                200,
                ["Content-Security-Policy": "frame-ancestors https://embedder.example.test"]
            )
        case ("child.example.test", "/deny"):
            response = makeResponse(url, 200, ["X-Frame-Options": "DENY"])
        case ("child.example.test", "/deny-cookie"):
            response = makeResponse(
                url,
                200,
                [
                    "X-Frame-Options": "DENY",
                    "Set-Cookie": "leaked=1; Path=/; SameSite=None; Secure",
                ]
            )
        case ("child.example.test", "/same-origin"):
            response = makeResponse(url, 200, ["X-Frame-Options": "SAMEORIGIN"])
        case ("child.example.test", "/csp-overrides-xfo"):
            response = makeResponse(
                url,
                200,
                [
                    "Content-Security-Policy": "frame-ancestors https://embedder.example.test",
                    "X-Frame-Options": "DENY",
                ]
            )
        default:
            response = makeResponse(url, 200)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if url.path == "/unlabelled" {
            let declaration = url.query == "meta" ? "<meta charset=utf-8>" : ""
            let bytes = Data((declaration + "<title>").utf8) + [0x80] + Data("</title>".utf8)
            client?.urlProtocol(self, didLoad: bytes)
        }
        if url.path == "/parsing" {
            let html = """
                <script>
                onmessage = e => {
                  if (e.source !== parent || e.origin !== 'https://embedder.example.test') return;
                  document.title += e.data + '-' + document.readyState + ':';
                  if (e.data === 'early') fetch('/received', {mode:'no-cors'});
                };
                </script><script src="/pause.js"></script>
                """
            client?.urlProtocol(self, didLoad: Data(html.utf8))
        }
        if url.path == "/console" {
            let html = """
                <script>
                  console.error('before');
                  queueMicrotask(() => { throw new Error('uncaught'); });
                  setTimeout(() => console.error('after'));
                </script>
                """
            client?.urlProtocol(self, didLoad: Data(html.utf8))
        }
        if url.path == "/pause.js" {
            Self.paused.withLock { $0 = { [self] in finishScript() } }
            return
        }
        if url.path == "/document/allow" || url.path == "/document/deny" {
            let allow = url.lastPathComponent == "allow" ? "allow=ch-ua-arch" : ""
            let html = """
                <link rel=stylesheet href=/parent.css>
                <script>onmessage = event => document.title = event.data</script>
                <iframe src=https://child.example.test/embedded \(allow)></iframe>
                """
            client?.urlProtocol(self, didLoad: Data(html.utf8))
        }
        if url.path == "/embedded" {
            let html = """
                <link rel=stylesheet href=/child.css>
                <script>navigator.userAgentData.getHighEntropyValues(['architecture']).then(
                  values => parent.postMessage(Object.keys(values).sort().join(','), '*')
                )</script>
                """
            client?.urlProtocol(self, didLoad: Data(html.utf8))
        }
        if url.path == "/view" {
            var html = """
                <meta http-equiv="Content-Security-Policy" content="connect-src 'self'">
                <base href="/assets/">
                """
            if url.query == "dynamic" {
                html += """
                    <script>onmessage = () => {
                      document.querySelector("base").setAttribute("href", "/moved/");
                      history.replaceState(null, "", "/updated");
                      parent.postMessage("ready", "*");
                    }</script>
                    """
            }
            client?.urlProtocol(self, didLoad: Data(html.utf8))
        }
        if url.lastPathComponent == "result" {
            let restricted = request.value(forHTTPHeaderField: "sec-ch-ua-mobile") == nil
            client?.urlProtocol(self, didLoad: Data((restricted ? "restricted" : "enabled").utf8))
        }
        if url.host == "embedder.example.test" {
            let markup = "<p>x</p><script>parent.ran = true</script>"
            let svg = "<svg xmlns='http://www.w3.org/2000/svg' width='4' height='4'/>"
            let bodies = [
                "/note.txt": markup, "/script.js": markup, "/pixel.png": markup,
                "/vector.svg": svg, "/data.xml": "<root><item/></root>",
                "/custom.xml": "<root><item/></root>",
                "/page.xhtml": """
                <html xmlns="http://www.w3.org/1999/xhtml"><head><title>pending</title>
                <script><![CDATA[document.title = document.contentType;]]></script></head><body/></html>
                """,
            ]
            var body = Data((bodies[url.path] ?? "").utf8)
            if url.path == "/legacy.txt" { body = Data([0x82, 0xA0]) }
            if url.path == "/data.json" || url.path == "/data+json" {
                body = Data(#"{"value":"<p>å</p>"}"#.utf8)
            }
            if url.path == "/tile.gif" {
                body = Data(base64Encoded: "R0lGODlhAgABAIAAAAAAAP///ywAAAAAAgABAAACAkwKADs=")!
            }
            if url.path == "/markup.xml" {
                let namespace = url.query == "other" ? "urn:other" : "http://www.w3.org/1999/xhtml"
                let end = url.query == "broken" ? "</bad>" : "</html>"
                body = Data(
                    """
                    <html xmlns='\(namespace)'><script>
                    parent.record(':\(url.query ?? "ok"):' + document.readyState);
                    document.addEventListener('DOMContentLoaded', () => parent.record(':ready'));
                    window.addEventListener('load', () => parent.record(':loaded'));
                    </script>\(end)
                    """
                    .utf8
                )
            }
            // An unpaired continuation byte is not UTF-8, so the XML must be rejected.
            if url.path == "/broken.xml" { body = Data("<root>".utf8) + [0x80] + Data("</root>".utf8) }
            client?.urlProtocol(self, didLoad: body)
        }
        if url.path == "/notify" {
            let html = "<script>top.postMessage('ready', '*')</script>"
            client?.urlProtocol(self, didLoad: Data(html.utf8))
        }
        if url.path == "/relay" {
            let html = """
                <iframe srcdoc="<script>if (parent !== top && parent[0] === self) parent.postMessage('ready');</script>"></iframe>
                <script>onmessage = e => { if (e.source === frames[0]) top.postMessage(e.data, '*'); };</script>
                """
            client?.urlProtocol(self, didLoad: Data(html.utf8))
        }
        if url.path == "/echo" {
            let html = """
                <script>
                onmessage = e => {
                  if (parent === window || e.source !== parent || top !== parent) return;
                  const port = e.ports[0];
                  e.source.postMessage(port ? e.data.value : e.data, e.origin);
                  if (port && port === e.data.port) port.postMessage('port');
                };
                </script>
                """
            client?.urlProtocol(self, didLoad: Data(html.utf8))
        }
        if url.path == "/document/pending" {
            let html = """
                <iframe srcdoc="<script>
                    const pending = document.createElement('script');
                    pending.src = '/held';
                    document.head.appendChild(pending);
                    location.href = '/arrived';
                </script>"></iframe>
                """
            client?.urlProtocol(self, didLoad: Data(html.utf8))
        }
        if url.path == "/forward" {
            let html = """
                <script>
                window.on\(url.query == "message" ? "message" : "load") = () => {
                    setTimeout(() => parent.postMessage("stale", "*"), 60000);
                    document.location = "/superseded";
                    location.replace("https://embedder.example.test/arrived");
                };
                </script>
                """
            client?.urlProtocol(self, didLoad: Data(html.utf8))
        }
        if url.path == "/editor" {
            let html = """
                <form action=/ignore><input name=q value=initial></form><script>
                const f = document.forms[0];
                f.submit();
                f.action = '/save';
                f.elements[0].value = 'updated';
                f.submit();
                f.elements[0].value = 'later';
                </script>
                """
            client?.urlProtocol(self, didLoad: Data(html.utf8))
        }
        if url.path == "/final" {
            let html = """
                <script>
                  document.title = history.state === null ? 'child' : 'unexpected';
                  setTimeout(() => {
                    history.pushState(1, '', '/child-state');
                    document.title = 'timer';
                  }, 0);
                </script>
                """
            client?.urlProtocol(self, didLoad: Data(html.utf8))
        }
        if url.path == "/container" {
            client?.urlProtocol(self, didLoad: Data("<iframe hidden src='/visibility'></iframe>".utf8))
        }
        if url.path == "/visibility" {
            let html = """
                <script>
                  document.title = document.visibilityState;
                  document.onvisibilitychange = event => {
                    if (event.isTrusted && event.bubbles && !event.cancelable)
                      document.title += '/' + document.visibilityState + ':' + document.hidden;
                  };
                  window.addEventListener('visibilitychange', event => {
                    if (event.target === document) document.title += '!';
                    queueMicrotask(() => document.title += '*');
                  });
                </script>
                """
            client?.urlProtocol(self, didLoad: Data(html.utf8))
        }
        if url.path == "/session" {
            let html = """
                <script>
                  document.title = sessionStorage.count || 'empty';
                  sessionStorage.count = 'child';
                  onstorage = () => document.title = 'self';
                </script>
                """
            client?.urlProtocol(self, didLoad: Data(html.utf8))
        }
        if url.path == "/storage" {
            let html = """
                <script>
                  try {
                    document.title = localStorage.value || "empty";
                    localStorage.value = "seen";
                  } catch (e) { document.title = e.name; }
                </script>
                """
            client?.urlProtocol(self, didLoad: Data(html.utf8))
        }
        if url.path == "/size" {
            let html = """
                <script>
                  function size() { return innerWidth + 'x' + innerHeight + '@' + screen.width; }
                  screen.orientation.onchange = () => document.title += '/' + size();
                  document.title = size();
                  window.addEventListener('resize', () => {
                    document.title += '/' + size();
                    fetch('/resized');
                  });
                </script>
                """
            client?.urlProtocol(self, didLoad: Data(html.utf8))
        }
        if url.path == "/reload-start" {
            client?.urlProtocol(
                self,
                didLoad: Data("<script>location.href = '/reload-current';</script>".utf8)
            )
        }
        if url.path == "/reload-current" {
            let visit = Self.reloadCount.withLock {
                $0 += 1
                return $0
            }
            client?.urlProtocol(
                self,
                didLoad: Data("<title>visit \(visit)</title><p>visit \(visit)</p>".utf8)
            )
        }
        if url.path == "/document" {
            client?.urlProtocol(
                self,
                didLoad: Data(
                    "<style>body{margin:0}div{width:100%;height:20px;background:#00ff00}</style><div></div>"
                        .utf8
                )
            )
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    private func makeResponse(_ url: URL, _ status: Int, _ headers: [String: String] = [:]) -> HTTPURLResponse
    {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    }
}
