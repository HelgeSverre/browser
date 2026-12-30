import CryptoKit
import Foundation
import Layout
import Networking
import Testing
import Web

// Precomputed independently for the exact bytes of document.title='authorized'.
private let scriptSHA256 = "sha256-jMDGHIqnYPbQVUCBoN9NGXuHpWg7nfkbGhgISMO26bw="
private let scriptSHA384 = "sha384-KgG0B7EFbhzrsMMepWsDlZeO8GrB+JTmQz9iodBEKW3IxSCSoMjqea8RKxK5MY1Z"
private let scriptSHA512 =
    "sha512-/8GNvhJ4kkfKXZwjrRgV8gEs976064lu1dfAOwszkK+cS+B2En4ShkRptjhHweZd8/tOi6mHV8oDz5cpJAbazQ=="

private let insertedScript = """
    const s = document.createElement('script');
    s.src = 'https://assets.example.test/allowed.js';
    document.head.append(s);
    """
private let insertedText = """
    const s = document.createElement('script');
    s.text = 'document.title = "text"';
    document.head.append(s);
    """
private let strictSelf = "'self' 'strict-dynamic'"
private let eval = " 'unsafe-eval'"
/// Runs what follows after a script with other fetch options has run.
private let afterInsertedScript = """
    const s = document.createElement('script');
    s.src = 'data:text/javascript,0';
    document.head.append(s);
    s.onload = () =>
    """ + " "

@Suite("Page navigation session")
struct NavigationSessionTests {
    @Test func sessionStorageFollowsTheTabAcrossOriginsReloadsAndTraversal() async throws {
        let session = BrowserSession(configuration: configuration())
        let url = URL(string: "https://origin.example.test/session")!
        let other = URL(string: "https://other.example.test/session")!
        let first = try await Page.load(
            url,
            session: session,
            options: Page.LoadOptions(history: NavigationHistory())
        )
        #expect(first.title == "1")
        let copy = NavigationHistory(opener: first.history)
        let entry = try #require(first.history.current)
        let reloaded = try await Page.load(
            url,
            session: session,
            options: Page.LoadOptions(history: first.history, replacing: entry, restoring: true)
        )
        #expect(reloaded.title == "2")
        let away = try await Page.load(
            other,
            session: session,
            options: Page.LoadOptions(history: reloaded.history)
        )
        #expect(away.title == "1")
        let back = try await Page.load(
            url,
            session: session,
            options: Page.LoadOptions(history: away.history, replacing: entry, restoring: true)
        )
        #expect(back.title == "3")
        let child = try await Page.load(url, session: session, options: Page.LoadOptions(history: copy))
        #expect(child.title == "2")
        let independent = try await Page.load(
            url,
            session: session,
            options: Page.LoadOptions(history: NavigationHistory())
        )
        #expect(independent.title == "1")
    }

    @Test func historyStateIsClonedAndTraversalRunsInOrder() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  document.title = [history instanceof History, history.length, history.state === null].join('/');
                  const initial = { n: 1 };
                  initial.self = initial;
                  history.replaceState(initial, '', 'folder/first');
                  initial.n = 9;
                  document.title += '/' + (history.state.self === history.state) + '/' + history.state.n;
                  history.state.n = 8;
                  onpopstate = e => {
                    if (e instanceof PopStateEvent && e.target === window) {
                      document.title += '/' + (e.state === history.state) + ':' + e.state.n + location.pathname;
                    }
                  };
                  history.pushState({ n: 2 }, '', 'second');
                  history.pushState({ n: 3 }, '');
                  history.back();
                  history.go(-1);
                  history.forward();
                  document.title += '/' + history.length + ':' + history.state.n + ':' + document.URL;
                </script>
                """,
            url: URL(string: "https://origin.example.test/start")!
        )
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        let first = "true/1/true/true/1/3:3:https://origin.example.test/folder/second"
        #expect(page.title == first)
        for _ in 0..<3 { _ = try await page.runDueTask(session: session) }
        #expect(page.title == first + "/true:2/folder/second/true:1/folder/first/true:2/folder/second")
        #expect(page.url.path == "/folder/second")
    }

    @Test func failedHistoryUpdatesLeaveTheActiveEntryAlone() async throws {
        let url = URL(string: "https://origin.example.test/start#old")!
        let page = Page(
            html: """
                <script>
                  history.replaceState(4, '', '');
                  let results = [];
                  for (const bad of ['//other.test/', 'http://origin.example.test/', '//u@origin.example.test/',
                                     '//origin.example.test:81/', 'https://[']) {
                    try { history.pushState(5, '', bad); } catch (e) { results.push(e.name); }
                  }
                  try { history.replaceState(() => 1, '', '/other'); } catch (e) { results.push(e.name); }
                  try { history.pushState(6); } catch (e) { results.push(e.name); }
                  const thrown = {};
                  try { history.pushState({ get a() { throw thrown; } }, ''); }
                  catch (e) { results.push(e === thrown); }
                  document.title = results.concat(history.length, history.state, location.hash).join('/');
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        let failures = String(repeating: "SecurityError/", count: 5)
        #expect(
            page.title == failures + "DataCloneError/TypeError/true/1/4/#old"
        )
        #expect(page.url == url)
    }

    @Test func historyBranchesAfterTraversalAndPreservesTheFirstAddedState() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  history.replaceState('start', '');
                  for (let i = 1; i <= 70; i++) history.pushState(i, '', '?' + i);
                  document.title = '' + history.length;
                  onpopstate = e => {
                    document.title += '/' + e.state;
                    if (e.state === 'start') {
                      history.pushState(new ArrayBuffer(300000), '', '/end');
                      document.title += '/' + history.state.byteLength;
                      history.forward();
                      history.go();
                    }
                  };
                  history.go(5);
                  history.go(2 - history.length);
                  history.back();
                </script>
                """,
            url: URL(string: "https://origin.example.test/start")!
        )
        try await page.prepare(session: session)
        for _ in 0..<4 { _ = try await page.runDueTask(session: session) }
        #expect(page.title == "71/1/start/300000")
        #expect(page.url.path == "/end")
        #expect(page.history.next == nil)
        #expect(page.history.previous?.url.path == "/start")
        #expect(try await page.runDueTask(session: session)?.navigation == .reload)
    }

    @Test func sameDocumentURLsRebaseSubresourcesAndKeepFragmentTraversal() async throws {
        let session = BrowserSession(configuration: configuration())
        let page = Page(
            html: """
                <script>history.pushState(7, '', '/chapter#one')</script>
                <script src="allowed.js"></script>
                <script>
                  const check = e => e.isTrusted && e.target === window && !e.bubbles && !e.cancelable;
                  onhashchange = e => {
                    document.title += check(e) && e instanceof HashChangeEvent
                      ? '/' + e.oldURL.split('#')[1] + '>' + e.newURL.split('#')[1] : '/bad hash';
                  };
                  onpopstate = e => {
                    document.title += check(e) && e instanceof PopStateEvent && e.state === history.state
                      ? '/' + e.state : '/bad pop';
                  };
                  location.hash = 'two';
                  document.title += '/assigned';
                  history.back();
                </script>
                """,
            url: URL(string: "https://origin.example.test/old/start")!
        )
        try await page.prepare(session: session)
        #expect(page.title == "external/null/assigned")
        #expect(page.url.fragment == "two")
        for _ in 0..<2 { _ = try await page.runDueTask(session: session) }
        #expect(page.title == "external/null/assigned/one>two/7/two>one")
        #expect(page.url.fragment == "one")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func fragmentHandlersCanNavigateAgainBeforeTheAssignmentReturns() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  let log = "";
                  onpopstate = () => {
                    log += location.hash;
                    if (location.hash === "#b") location.hash = "c";
                    else location.assign("/next");
                  };
                  onhashchange = e => { document.title += "/" + e.newURL.split("#")[1]; };
                  setTimeout(() => { location.hash = "b"; document.title = log; }, 0);
                </script>
                """,
            url: URL(string: "https://example.test/#a")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        let update = try await page.runDueTask(session: session)
        #expect(page.title == "#b#c")
        #expect(update?.navigation == .navigate(URL(string: "https://example.test/next")!))
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.title == "#b#c/b/c")
    }

    @Test func constructedHashChangeEventsKeepTheirURLStringsDuringDispatch() async throws {
        let page = Page(
            html: """
                <script>
                  const empty = new HashChangeEvent("hashchange");
                  const event = new HashChangeEvent("hashchange", {
                    oldURL: 7, newURL: "#next", cancelable: true, bubbles: true
                  });
                  event.newURL = "ignored";
                  onhashchange = e => {
                    if (e === event && e instanceof Event && !e.isTrusted && e.bubbles) {
                      document.title = [empty.oldURL, empty.newURL, e.oldURL, e.newURL, e.cancelable].join();
                    }
                  };
                  dispatchEvent(event);
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == ",,7,#next,true")
    }

    @Test(arguments: ["href", "assign", "replace", "window", "document"])
    func scriptsResolveRelativeAddresses(_ action: String) async throws {
        let session = BrowserSession(configuration: configuration())
        let url = URL(string: "https://origin.example.test/script/\(action)#start")!
        let page = try await Page.load(url, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.url.absoluteString == "https://origin.example.test/article?mode=read#first")
        #expect(page.title == "https://origin.example.test/article?mode=read#first")
        #expect(await session.documentCookie(for: page.url) == "opened=yes")
    }

    @Test(arguments: [
        ("https://APP.example.test:443", "app.example.test", ""),
        ("http://[::1]:8080", "[::1]", "8080"),
    ])
    func canonicalLocation(_ address: String, _ hostname: String, _ port: String) async throws {
        let page = Page(
            html: """
                <script>
                  document.title = [location.origin, location.host, location.hostname, location.port].join('|');
                </script>
                """,
            url: URL(string: address)!
        )
        try await page.prepare(session: BrowserSession())
        let host = hostname + (port.isEmpty ? "" : ":" + port)
        #expect(page.title == "\(page.url.scheme!)://\(host)|\(host)|\(hostname)|\(port)")
    }

    @Test func navigationWithoutScripts() async throws {
        let url = URL(string: "https://origin.example.test/script/assign")!
        let session = BrowserSession(configuration: configuration())
        let page = try await Page.load(url, session: session, scripting: false)
        #expect(page.url == url)
        #expect(page.title == "Waiting")
        #expect(await session.documentCookie(for: page.url).isEmpty)
    }

    @Test func scriptReloadRemainsSameSite() async throws {
        let url = URL(string: "https://origin.example.test/reload")!
        let page = try await Page.load(url, session: BrowserSession(configuration: configuration()))
        #expect(page.url == url)
        #expect(page.title == "Reloaded")
    }

    @Test func scriptFragmentNavigationRetainsTheDocument() async throws {
        let url = URL(string: "https://origin.example.test/hash")!
        let page = try await Page.load(url, session: BrowserSession(configuration: configuration()))
        #expect(page.url.fragment == "second")
        #expect(page.title == "#second")
        #expect(page.diagnostics.isEmpty)
        let target = try #require(page.document.descendants.first { $0["id"] == "second" })
        let result = page.layout(viewport: CGSize(width: 120, height: 50))
        #expect(result.frames[ObjectIdentifier(target)]?.minY == 0)
    }

    @Test func scriptNavigationPreservesItsInitiatorForStrictCookies() async throws {
        let session = BrowserSession(configuration: configuration())
        let destination = URL(string: "https://target.other.test/strict")!
        await session.setDocumentCookie("strict=1; Path=/; SameSite=Strict", for: destination)

        let typed = try await Page.load(destination, session: session, scripting: false)
        #expect(typed.title == "strict=1")

        let page = try await Page.load(
            URL(string: "https://source.example.test/script-cross-site")!,
            session: session
        )
        #expect(page.url == destination)
        #expect(page.title.isEmpty)
    }

    @Test func responsePolicyRestrictsInlineScriptsAndRedirectTargets() async throws {
        let session = BrowserSession(configuration: configuration())
        let page = try await Page.load(URL(string: "https://origin.example.test/policy")!, session: session)
        #expect(page.title == "external")
        #expect(page.diagnostics == [.scriptPolicyRejected])
        #expect(await session.documentCookie(for: URL(string: "https://destination.example.test/")!).isEmpty)
    }

    @Test(arguments: [
        ("", "https://assets.example.test/allowed.js", "https://assets.example.test", true),
        ("type=module", "https://assets.example.test/site.js?cors", "https://assets.example.test", true),
        ("nonce=wrong", "/allowed.js", "'self'", true),
        ("nonce=AbC", "https://assets.example.test/allowed.js", "", true),
        ("nonce=AbC", "/allowed.js", "'strict-dynamic'", true),
        ("type=module nonce=AbC", "/graph.js", "", true),
        ("type=module nonce=AbC", "https://assets.example.test/allowed.js", "", false),
        ("nonce=abc", "/allowed.js", "", false),
        ("nonce=abc", "/allowed.js", "'nonce-abc'X", false),
        ("nonce='in.valid'", "/allowed.js", "'nonce-in.valid'", false),
        ("nonce=AbC nonce=other", "/allowed.js", "", false),
        ("nonce=AbC data-info='<StYle'", "/allowed.js", "", false),
        ("", "/script-hop", "'self'", false),
        ("", "/allowed.js", "'self' 'strict-dynamic'", false),
        ("nonce=AbC", "/raw.js", "", false),
        ("integrity='\(scriptSHA256)'", "/site.js", "'\(scriptSHA256)' 'strict-dynamic'", true),
        ("integrity='\(scriptSHA256)'", "/site.js", "'strict-dynamic'", false),
        ("integrity='\(scriptSHA256) sha384-other'", "/site.js", "'\(scriptSHA256)'", false),
        ("integrity=sha256-other", "/site.js", "'sha256-other'", false),
        ("integrity=unknown-value", "/site.js", "'\(scriptSHA256)'", false),
    ])
    func scriptNoncesAndURLSourcesAreIndependentAlternatives(
        _ attributes: String,
        _ path: String,
        _ sources: String,
        _ allowed: Bool
    ) async throws {
        let page = Page(
            html: "<title>initial</title><script src='\(path)' \(attributes)></script>",
            url: URL(string: "https://origin.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(configuration: configuration()),
            policyHeaders: ["script-src 'nonce-AbC' \(sources)"]
        )
        #expect((page.title != "initial") == allowed)
        #expect(page.diagnostics == (allowed ? [] : [.scriptPolicyRejected]))
    }

    /// CSP §8.2. The first script is trusted by a nonce, or by its hash alone.
    @Test(arguments: [
        ("nonce=good", insertedScript, "'strict-dynamic'", "", true),
        ("nonce=good", insertedScript, "'Strict-Dynamic' 'none'", "", true),
        ("", insertedScript, "'strict-dynamic'", "", true),
        ("type=module nonce=good", insertedScript, "'strict-dynamic'", "", true),
        ("nonce=good", insertedScript, "", "", false),
        ("nonce=good", insertedScript, "'strict-dynamic'", "script-src 'nonce-good'", false),
        ("nonce=good", insertedScript, "'strict-dynamic'", "script-src 'nonce-good' 'self'", false),
        ("nonce=good", insertedScript, "'strict-dynamic'", "script-src * 'nonce-good'", true),
        ("nonce=good", insertedText, "'strict-dynamic'", "", true),
        ("nonce=good", insertedText, "'strict-dynamic'", "script-src * 'nonce-good'", false),
        ("nonce=good", #"document.write("<script src='/allowed.js'><\/script>")"#, strictSelf, "", false),
        ("nonce=good", #"document.write("<script>document.title = 1<\/script>")"#, strictSelf, "", false),
        (
            "nonce=good", #"document.write("<script nonce=good src='/allowed.js'><\/script>")"#, strictSelf,
            "", true
        ),
        ("nonce=good", "import('/allowed.js')", strictSelf, "", true),
        ("nonce=other", "import('/allowed.js')", strictSelf, "", false),
        ("nonce=other", "import('/allowed.js')", "'self'", "", true),
        ("type=module nonce=good", "import '/allowed.js'", strictSelf, "", true),
        ("type=module", "import '/allowed.js'", strictSelf, "", false),
        ("type=module", "import('/allowed.js')", strictSelf, "", false),
        ("type=module", "import '/allowed.js'", "'self'", "", true),
        (
            "",
            "const s = document.createElement('script'); s.text = `import('/allowed.js')`; document.head.append(s)",
            strictSelf, "", true
        ),
        (
            "",
            "const s = document.createElement('script'); s.text = '0'; document.head.append(s); import('/allowed.js')",
            strictSelf, "", false
        ),
        (
            "",
            """
            const s = document.createElement('script');
            s.src = "data:text/javascript,import('https://origin.example.test/allowed.js')";
            document.head.append(s);
            """,
            strictSelf, "", true
        ),
        ("", afterInsertedScript + "(0, eval)(`import('/allowed.js')`)", strictSelf + eval, "", false),
        ("", afterInsertedScript + "(0, eval)(`import('/allowed.js')`)", "'self' data:" + eval, "", true),
        (
            "",
            """
            const s = document.createElement('script');
            s.text = "setTimeout(() => (0, eval)(`import('/allowed.js')`))";
            document.head.append(s);
            """,
            strictSelf + eval, "", true
        ),
        ("", "new Function(`import('/allowed.js')`)()", strictSelf + eval, "", false),
        ("", "new Function(`import('/allowed.js')`)()", "'self'" + eval, "", true),
        (
            "",
            """
            const s = document.createElement('script');
            s.src = 'data:text/javascript,0';
            s.setAttribute('onload', "import('/allowed.js')");
            document.head.append(s);
            """,
            strictSelf + "; script-src-attr 'unsafe-inline'", "", true
        ),
    ])
    func strictDynamicTrustsScriptsAddedByScriptsButNotByTheParser(
        _ attributes: String,
        _ source: String,
        _ sources: String,
        _ secondPolicy: String,
        _ allowed: Bool
    ) async throws {
        let hash = Data(SHA256.hash(data: Data(source.utf8))).base64EncodedString()
        let page = Page(
            html: "<head><title>initial</title><script \(attributes)>\(source)</script></head>",
            url: URL(string: "https://origin.example.test/")!
        )
        defer { page.close() }
        let session = BrowserSession(configuration: configuration())
        try await page.prepare(
            session: session,
            policyHeaders: ["script-src 'nonce-good' 'sha256-\(hash)' \(sources)", secondPolicy]
        )
        try await drainImports(on: page, session: session)
        #expect((page.title != "initial") == allowed)
    }

    @Test func inlineScriptNoncesRespectEveryPolicyAndLeaveHandlersBlocked() async throws {
        let page = Page(
            html: """
                <title>initial</title>
                <script nonce="Qx+/=">document.title = 'first'</script>
                <script nonce="Qx+/=" type=importmap>{"imports":{"label":"/label.js"}}</script>
                <script>document.title = 'missing'</script>
                <script nonce="qx+/=">document.title = 'case'</script>
                <script nonce=other>document.title = 'other'</script>
                <script nonce="Qx+/=" type=module>
                  if (import.meta.resolve("label").endsWith("/label.js")) document.title += '/module';
                </script>
                <body nonce="Qx+/=" onload="document.title = 'handler'"></body>
                """,
            url: URL(string: "https://origin.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(configuration: configuration()),
            policyHeaders: [
                "default-src 'nonce-Qx+/=' 'nonce-other' 'unsafe-inline'",
                "script-src 'nonce-Qx+/=' 'unsafe-inline'",
            ]
        )
        #expect(page.title == "first/module")
        #expect(page.diagnostics == [.scriptPolicyRejected])
    }

    @Test(arguments: [
        ("'\(scriptSHA256)'", true),
        ("'\(scriptSHA384)'", true),
        ("'\(scriptSHA512)'", true),
        ("'SHA256-\(scriptSHA256.dropFirst(7))'", true),
        (
            "'\(scriptSHA512.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_"))'",
            true
        ),
        ("'\(scriptSHA256.dropLast())' 'unsafe-inline'", false),
        ("'sha256-\(String(scriptSHA256.dropFirst(7)).lowercased())'", false),
        ("'sha384-\(scriptSHA256.dropFirst(7))'", false),
        ("'sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=' 'unsafe-inline'", false),
        ("'sha256-invalid' 'unsafe-inline'", false),
    ])
    func inlineScriptHashesFollowAlgorithmAndBase64Rules(
        _ sources: String,
        _ allowed: Bool
    ) async throws {
        let page = Page(
            html: "<title>initial</title><script>document.title='authorized'</script>",
            url: URL(string: "https://origin.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(configuration: configuration()),
            policyHeaders: ["script-src \(sources)"]
        )
        #expect(page.title == (allowed ? "authorized" : "initial"))
        #expect(page.diagnostics == (allowed ? [] : [.scriptPolicyRejected]))
    }

    @Test func inlineScriptHashesAuthorizeImportMapAndModuleAcrossEveryPolicy() async throws {
        let importMapHash = "sha256-3ZmLmjY1b7AXCGCSVme2ZZuT3IORP1f1TWZcT+ICBPs="
        let moduleHash = "sha256-FPqlCrUynKQzNoSeh48m2TG8Hm6S+MdiKR0Us8B74bM="
        let onlyFirstPolicyHash = "sha256-1zmEdsOAdHmHJM03DpaHZNqdD6rDNzQTHe6r8KQgFqM="
        let shared = "'self' '\(scriptSHA256)' '\(importMapHash)' '\(moduleHash)' 'unsafe-inline'"
        let page = Page(
            html: """
                <title>initial</title>
                <script>document.title='authorized'</script>
                <script>document.title+='/dyn'</script>
                <script type=importmap>{"imports":{"entry":"/graph.js"}}</script>
                <script type=module>import "entry";</script>
                <body onload="document.title='handler'"></body>
                """,
            url: URL(string: "https://origin.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(configuration: configuration()),
            policyHeaders: [
                "default-src \(shared) '\(onlyFirstPolicyHash)'",
                "script-src \(shared)",
            ]
        )
        #expect(page.title == "external!")
        #expect(page.diagnostics == [.scriptPolicyRejected])
    }

    @Test(arguments: [true, false])
    func nonceAttributeHidingAndSynchronousClassicExecution(_ header: Bool) async throws {
        let policy = "script-src 'nonce-good'"
        let meta = header ? "" : "<meta http-equiv=\"Content-Security-Policy\" content=\"\(policy)\">"
        let page = Page(
            html: """
                \(meta)<script nonce=good>
                const outer = document.currentScript;
                const log = [outer.nonce, outer.getAttribute("nonce"), outer.matches("[nonce=good]")];
                const s = document.createElement("script");
                s.setAttribute("nonce", "original");
                s.nonce = "good";
                s.text = "log.push(document.currentScript === s, s.getAttribute('nonce'))";
                document.head.appendChild(s);
                log.push(document.currentScript === outer, s.cloneNode().nonce);
                document.head.append(s, s.cloneNode(true));
                const blocked = document.createElement("script");
                blocked.nonce = "good";
                blocked.removeAttribute("nonce");
                blocked.setAttribute("nonce", "different");
                blocked.text = "log.push('unexpected')";
                document.head.appendChild(blocked);
                blocked.nonce = "good";
                document.head.appendChild(blocked);
                document.title = log.join("/");
                </script>
                """,
            url: URL(string: "https://origin.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession(), policyHeaders: header ? [policy] : [])
        #expect(
            page.title == (header ? "good//false/true//true/good" : "good/good/true/true/original/true/good")
        )
        #expect(page.diagnostics == [.scriptPolicyRejected])
    }

    @Test func contentPolicyCanAuthorizeAnExternalClassicScript() async throws {
        let session = BrowserSession(configuration: configuration())
        let page = try await Page.load(
            URL(string: "https://origin.example.test/authorized-script")!,
            session: session
        )
        #expect(page.title == "authorized")
        #expect(page.diagnostics.isEmpty)
    }

    @Test(arguments: [
        ("", "//assets.example.test/cors.js", "-", true),
        ("crossorigin", "//assets.example.test/cors.js?wildcard", "https://origin.example.test", false),
        ("crossorigin=invalid", "//assets.example.test/cors.js", "https://origin.example.test", false),
        ("crossorigin=anonymous", "/cors.js", "-", true),
        ("crossorigin=anonymous", "/redirect-script", "https://origin.example.test", false),
        ("crossorigin=Use-Credentials", "//assets.example.test/cors.js", "https://origin.example.test", true),
    ])
    func classicScriptCredentialsFollowTheCORSSetting(
        _ attributes: String,
        _ path: String,
        _ origin: String,
        _ credentials: Bool
    ) async throws {
        let session = BrowserSession(configuration: configuration())
        let url = URL(string: "https://origin.example.test/")!
        await session.setDocumentCookie("sent=1; Domain=example.test; Path=/", for: url)
        let page = Page(html: "<script src='\(path)' \(attributes)></script>", url: url)
        try await page.prepare(session: session)
        #expect(page.title == origin + (credentials ? "|sent=1" : "|-"))
        #expect(page.diagnostics.isEmpty)
        let cookies = await session.documentCookie(for: url)
        #expect(cookies.contains("received=1") == credentials)
    }

    @Test(arguments: [
        ("assets.example.test/site.js", "", "require-corp", true),
        ("assets.example.test/allowed.js", "", "require-corp", false),
        ("assets.other.test/site.js", "", "", false),
        ("assets.other.test/site.js?cors", "", "credentialless", false),
        ("assets.other.test/site.js?cors", "crossorigin", "credentialless", true),
        ("assets.other.test/site.js?cors", "crossorigin", "require-corp", true),
        ("assets.example.test/restricted-hop", "", "", false),
        ("assets.example.test/allowed.js", "crossorigin", "", false),
        ("assets.example.test/cors.js?wildcard", "crossorigin=use-credentials", "", false),
        ("assets.example.test/cors.js?missing", "crossorigin=use-credentials", "", false),
        ("assets.example.test/cors.js", "crossorigin integrity='\(scriptSHA256)'", "", false),
        ("origin.example.test/redirect-script", "crossorigin integrity=sha256-invalid", "", false),
        ("assets.example.test/site.js?cors", "crossorigin integrity='\(scriptSHA256)'", "", true),
        ("assets.example.test/site.js?cors", "crossorigin integrity=unknown-value", "", true),
        ("assets.example.test/site.js?cors", "integrity='\(scriptSHA256)'", "", false),
        ("assets.example.test/site.js?cors", "integrity=unknown-value", "", false),
        ("assets.example.test/site.js", "crossorigin integrity='\(scriptSHA256)'", "", false),
        ("origin.example.test/raw.js", "integrity='\(scriptSHA256)'", "", false),
        (
            "origin.example.test/empty.js", "integrity='sha256-47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU='",
            "", false
        ),
        ("origin.example.test/script-hop", "crossorigin integrity='\(scriptSHA384)'", "", true),
        ("origin.example.test/script-hop", "integrity='\(scriptSHA384)'", "", false),
        ("assets.example.test/cors.js?nosniff", "crossorigin", "", false),
        ("assets.example.test/redirect-script", "crossorigin", "", false),
        ("origin.example.test/raw.js", "", "", false),
    ])
    func scriptResponsesRespectResourceAndTypeRestrictions(
        _ address: String,
        _ attributes: String,
        _ embedderPolicy: String,
        _ allowed: Bool
    ) async throws {
        let html = "<title>initial</title><script src='https://\(address)' \(attributes)></script>"
        let page = Page(html: html, url: URL(string: "https://origin.example.test/")!)
        try await page.prepare(
            session: BrowserSession(configuration: configuration()),
            embedderPolicy: embedderPolicy
        )
        #expect(page.title == (allowed ? "authorized" : "initial"))
        #expect(page.diagnostics == (allowed ? [] : [.scriptPolicyRejected]))
    }

    @Test func dataResourcesBypassRequireCorpButNotCSP() async throws {
        let session = BrowserSession(configuration: configuration())
        let dataImage =
            "data:image/svg+xml,%3Csvg%20xmlns=%22http://www.w3.org/2000/svg%22%20width=%221%22%20height=%221%22/%3E"
        let loadDataImage = """
            <script>
              const image = new Image();
              image.onload = () => { document.title = 'loaded'; };
              image.onerror = () => { document.title = 'blocked'; };
              image.src = '\(dataImage)';
            </script>
            """
        let dataPage = Page(
            html: loadDataImage,
            url: URL(string: "https://origin.example.test/")!
        )
        try await dataPage.prepare(session: session, embedderPolicy: "require-corp")
        try await drainImports(on: dataPage, session: session)
        #expect(dataPage.title == "loaded")
        #expect(dataPage.diagnostics.isEmpty)

        let cspPage = Page(
            html: loadDataImage,
            url: URL(string: "https://origin.example.test/")!
        )
        try await cspPage.prepare(
            session: session,
            policyHeaders: ["img-src 'self'"],
            embedderPolicy: "require-corp"
        )
        try await drainImports(on: cspPage, session: session)
        #expect(cspPage.title == "blocked")
        #expect(cspPage.diagnostics == [.resourceLoadFailure])

        let loadCrossOriginImage = """
            <script>
              const image = new Image();
              image.onload = () => { document.title = 'loaded'; };
              image.onerror = () => { document.title = 'blocked'; };
              image.src = 'https://assets.other.test/unmarked.svg';
            </script>
            """
        let unisolatedPage = Page(
            html: loadCrossOriginImage,
            url: URL(string: "https://origin.example.test/")!
        )
        try await unisolatedPage.prepare(session: session)
        try await drainImports(on: unisolatedPage, session: session)
        #expect(unisolatedPage.title == "loaded")
        #expect(unisolatedPage.diagnostics.isEmpty)

        let crossOriginPage = Page(
            html: loadCrossOriginImage,
            url: URL(string: "https://origin.example.test/")!
        )
        try await crossOriginPage.prepare(session: session, embedderPolicy: "require-corp")
        try await drainImports(on: crossOriginPage, session: session)
        #expect(crossOriginPage.title == "blocked")
        #expect(crossOriginPage.diagnostics == [.resourceLoadFailure])
    }

    @Test(arguments: [
        ("unknown-value", true),
        ("?option SHA256-invalid", true),
        ("sha256", false),
        ("sha256-invalid", false),
        ("sha256-CEEY0LB6MSqds2teWrPdcJ860Mfkd86aqLsXn+J+Nv8=", false),
        ("unknown-value \(scriptSHA256)?option", true),
        ("\(scriptSHA256) sha384-invalid", false),
        ("sha384-invalid\t\(scriptSHA384)\nsha256-invalid", true),
        ("\(scriptSHA384) sha512-invalid\r\n\(scriptSHA512)", true),
        ("sha512-invalid \(scriptSHA384)", false),
    ])
    func integrityChecksOnlyTheStrongestSupportedHashes(_ metadata: String, _ allowed: Bool) async throws {
        let page = Page(
            html: "<title>initial</title><script src='/site.js' integrity='\(metadata)'></script>",
            url: URL(string: "https://origin.example.test/")!
        )
        try await page.prepare(session: BrowserSession(configuration: configuration()))
        #expect(page.title == (allowed ? "authorized" : "initial"))
        #expect(page.diagnostics == (allowed ? [] : [.scriptPolicyRejected]))
    }

    @Test func integrityUsesResponseBytesBeforeDecodingScriptText() async throws {
        let page = Page(
            html: """
                <script integrity="sha256-dP99kK0fqGGj5zlTCixTgdkeDkKJcl44hq0paV4EkDI="
                        src="data:text/javascript,document.title%3D%27bytes%27%20%2F%2F%FF"></script>
                """,
            url: URL(string: "https://origin.example.test/")!
        )
        try await page.prepare(session: BrowserSession(configuration: configuration()))
        #expect(page.title == "bytes")
        #expect(page.diagnostics.isEmpty)
    }

    @Test(arguments: [true, false])
    func moduleIntegrityAppliesToTheEntryBeforeLoadingItsGraph(_ matches: Bool) async throws {
        let digest = matches ? "sha256-nibyczagf9QTy01i18ndSJgK2a4R2JLe5Q3LDOO6fbw=" : scriptSHA256
        let page = Page(
            html: "<title>initial</title><script type=module src='/graph.js' integrity='\(digest)'></script>",
            url: URL(string: "https://origin.example.test/")!
        )
        try await page.prepare(session: BrowserSession(configuration: configuration()))
        #expect(page.title == (matches ? "external!" : "initial"))
        #expect(page.diagnostics == (matches ? [] : [.scriptPolicyRejected]))
    }

    @Test(arguments: [false, true])
    func crossOriginCallbackErrorsFollowEachFetchOfTheSameURL(corsFirst: Bool) async throws {
        let session = BrowserSession(configuration: configuration())
        let page = Page(
            html: """
                <title>start</title><script>
                  window.onerror = (message, filename, line, column, error) => {
                    if (message === "Script error." && !filename && !line && !column && error === null)
                      document.title += "/muted";
                    if (error instanceof Error && filename === "https://assets.example.test/throw.js")
                      document.title += "/" + error.name;
                    return true;
                  };
                </script>
                <script \(corsFirst ? "crossorigin" : "") src="//assets.example.test/throw.js"></script>
                <script \(corsFirst ? "" : "crossorigin") src="//assets.example.test/throw.js"></script>
                """,
            url: URL(string: "https://origin.example.test/")!
        )
        try await page.prepare(session: session)
        for _ in 0..<4 { _ = try await page.runDueTask(session: session) }
        let visible = "/Error/TypeError"
        let hidden = "/muted/muted"
        #expect(page.title == "start" + (corsFirst ? visible + hidden : hidden + visible))
        #expect(page.diagnostics.isEmpty)
    }

    @Test func classicScriptsSkipHTTPErrorBodiesAndContinueWithLocalData() async throws {
        let page = Page(
            html: """
                <title>initial</title>
                <script crossorigin src="//assets.example.test/cors.js?denied"></script>
                <script crossorigin src="data:text/javascript,document.title%2B%3D%27!%27"></script>
                """,
            url: URL(string: "https://origin.example.test/")!
        )
        try await page.prepare(session: BrowserSession(configuration: configuration()))
        #expect(page.title == "initial!")
        #expect(page.diagnostics == [.resourceLoadFailure])
    }

    @Test func classicScriptsResolveParentSegmentsAtTheOriginRoot() async throws {
        let page = Page(
            html: "<title>initial</title><script src='../allowed.js'></script>",
            url: URL(string: "https://origin.example.test/")!
        )

        try await page.prepare(session: BrowserSession(configuration: configuration()))

        #expect(page.title == "external")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func moduleEntriesAreDeferredAndUseTheirOwnSourceURL() async throws {
        let origin = URL(string: "https://origin.example.test/path/document")!
        let page = Page(
            html: """
                <script defer src="/allowed.js"></script>
                <script type="module">
                  var local = 3;
                  let bare;
                  try { import.meta.resolve('library') } catch (error) { bare = error instanceof TypeError }
                  if (bare && this === undefined && Object.getPrototypeOf(import.meta) === null)
                    document.title += '/' + document.readyState + '/' + import.meta.url;
                </script>
                <script type="module" src="/entry.js"></script>
                <script type="module" src="../entry.js"></script>
                <script>
                  document.title = 'early';
                  document.addEventListener('DOMContentLoaded', () => document.title += '/' + typeof local);
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession(configuration: configuration()))
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "external/interactive/\(origin.absoluteString)/https://assets.example.test/js/sibling.js/undefined"
        )
    }

    @Test(arguments: [
        "<script type=module>document.title = 'inline'</script>",
        "<script type=importmap>{\"imports\":{\"value\":\"/allowed.js\"}}</script>",
        "<script type=module src='https://assets.example.test/allowed.js'></script>",
        "<script type=module src='/plain.js'></script>",
        "<script type=module src='/multiple-types.js'></script>",
        "<script type=module src='https://blocked.example.test/site.js'></script>",
        "<script type=module crossorigin=use-credentials src='/entry.js'></script>",
    ])
    func moduleEntriesRequireCORSAndJavaScriptMIMEAndRespectCSP(_ script: String) async throws {
        let page = Page(
            html: "<title>initial</title>" + script,
            url: URL(string: "https://origin.example.test/")!
        )
        try await page.prepare(
            session: BrowserSession(configuration: configuration()),
            policyHeaders: ["script-src 'self' https://assets.example.test"]
        )
        #expect(page.title == "initial")
        #expect(page.diagnostics == [.scriptPolicyRejected])
    }

    @Test func invalidScriptTargetsAreRejected() async throws {
        let url = URL(string: "https://origin.example.test/blocked")!
        let page = try await Page.load(url, session: BrowserSession(configuration: configuration()))
        #expect(page.url == url)
        #expect(page.title == "Stayed")
        #expect(page.diagnostics == [.navigationPolicyRejected])
    }

    @Test func consecutiveScriptNavigationsCanReachTheirDestination() async throws {
        let session = BrowserSession(configuration: configuration())
        let url = URL(string: "https://origin.example.test/chain?10")!
        let page = try await Page.load(url, session: session)
        #expect(page.title == "Arrived")
        #expect(page.url.query == "0")
    }

    @Test func redirectedPageKeepsTheSessionAndFinalURL() async throws {
        let session = BrowserSession(configuration: configuration())
        let first = try await Page.load(
            URL(string: "https://origin.example.test/start#saved")!,
            session: session,
            scripting: false
        )
        let second = try await Page.load(
            URL(string: "https://destination.example.test/again")!,
            session: session,
            scripting: false
        )
        let protected = URL(string: "https://destination.example.test/again")!
        await session.setDocumentCookie("strict=1; Path=/; SameSite=Strict", for: protected)
        let direct = try await Page.load(protected, session: session, scripting: false)
        let redirected = try await Page.load(
            URL(string: "https://origin.unrelated.test/cross-reload")!,
            session: session,
            scripting: false
        )
        let reloaded = try await Page.load(
            redirected.url,
            source: .userReload(redirected.navigationContext),
            session: session,
            scripting: false
        )

        #expect(first.url.absoluteString == "https://destination.example.test/next#saved")
        #expect(first.title == "Reached")
        #expect(second.title == "visit=accepted")
        #expect(direct.title == "visit=accepted; strict=1")
        #expect(redirected.navigationContext == .crossSite)
        #expect(redirected.title == "visit=accepted")
        #expect(reloaded.title == "visit=accepted")
    }

    @Test func locationFragmentReplacesTheOriginalFragment() async throws {
        let session = BrowserSession(configuration: configuration())
        let page = try await Page.load(
            URL(string: "https://origin.example.test/rewrite#old")!,
            session: session,
            scripting: false
        )

        #expect(page.url.absoluteString == "https://destination.example.test/next#new")
    }

    @Test func lifecycleEventsShareARealmAndKeepTheWindowLoadTarget() async throws {
        let session = BrowserSession(configuration: configuration())
        let origin = URL(string: "https://origin.example.test/")!
        let page = Page(
            html: """
                <title></title><script defer src="/allowed.js"></script>
                <script>
                  document.title = 'inline';
                  let trace = document.readyState;
                  let saved;
                  function ready(event) {
                    saved = event;
                    if (this === document && event.target === document)
                      trace += '/' + document.readyState + '/' + document.title;
                  }
                  document.addEventListener('DOMContentLoaded', ready);
                  document.addEventListener('DOMContentLoaded', ready);
                  window.addEventListener('DOMContentLoaded', function(event) {
                    if (event === saved && event.currentTarget === window) trace += '/bubble';
                  });
                  addEventListener('load', function(event) {
                    if (this === window && event.target === document && saved.currentTarget === null) {
                      document.title = trace + '/' + document.readyState;
                      document.cookie = 'loaded=yes';
                    }
                  });
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: session)
        #expect(page.title == "loading/interactive/external/bubble/complete")
        #expect(await session.documentCookie(for: origin) == "loaded=yes")
        #expect(page.diagnostics.isEmpty)
    }

    private func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NavigationProtocol.self]
        return configuration
    }
}

private final class NavigationProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let result: (HTTPURLResponse, Data)
        func page(_ source: String) -> (HTTPURLResponse, Data) {
            response(url, 200, ["Content-Type": "text/html"], Data(source.utf8))
        }
        switch (url.host, url.path) {
        case (_, "/session"):
            result = page(
                """
                <script>
                  sessionStorage.count = Number(sessionStorage.count || 0) + 1;
                  document.title = sessionStorage.count;
                </script>
                """
            )
        case ("source.example.test", "/script-cross-site"):
            result = page("<script>location.href = 'https://target.other.test/strict'</script>")
        case ("origin.example.test", let path) where path.hasPrefix("/script/"):
            let destination = "'../article?mode=read#first'"
            let command =
                switch url.lastPathComponent {
                case "href": "location.href = \(destination)"
                case "assign": "location.assign(\(destination))"
                case "replace": "window.location.replace(\(destination))"
                case "window": "window.location = \(destination)"
                default: "document.location.href = \(destination)"
                }
            result = page(
                """
                <title>Waiting</title><script>
                document.cookie = "opened=yes; Path=/";
                \(command);
                </script>
                """
            )
        case ("origin.example.test", "/article"):
            result = page(
                """
                <title>Start</title><script>
                document.title = location.origin + location.pathname + location.search + location.hash;
                </script>
                """
            )
        case ("origin.example.test", "/hash"):
            result = page(
                """
                <title>Start</title><div style="height:80px"></div>
                <div id="second" style="height:120px"></div>
                <script>location.hash = 'second'; document.title = location.hash;</script>
                """
            )
        case ("origin.example.test", "/reload"):
            if request.value(forHTTPHeaderField: "Cookie") == "seen=1" {
                result = page("<title>Reloaded</title>")
            } else {
                result = page(
                    "<script>document.cookie = 'seen=1; SameSite=Strict'; location.reload();</script>"
                )
            }
        case ("origin.example.test", "/policy"):
            let html = """
                <title>initial</title><script src="/allowed.js"></script>
                <script>document.title = 'inline'</script><script src="/moved.js"></script>
                <script crossorigin=use-credentials src="/moved.js"></script>
                <script crossorigin integrity="\(scriptSHA256)" src="https://assets.example.test/site.js?cors"></script>
                """
            result = response(
                url,
                200,
                ["Content-Security-Policy": "default-src 'none'; script-src-elem 'self'"],
                Data(html.utf8)
            )
        case ("origin.example.test", "/authorized-script"):
            result = response(
                url,
                200,
                [
                    "Content-Security-Policy":
                        "default-src 'none'; script-src-elem https://assets.example.test"
                ],
                Data(
                    "<title>initial</title><script src='https://assets.example.test/allowed.js'></script>"
                        .utf8
                )
            )
        case ("origin.example.test", "/empty.js"):
            result = response(url, 204, ["Content-Type": "text/javascript"])
        case ("origin.example.test", "/script-hop"):
            result = response(url, 302, ["Location": "https://assets.example.test/site.js?cors"])
        case ("origin.example.test", "/graph.js"):
            result = response(
                url,
                200,
                ["Content-Type": "text/javascript"],
                Data("import './allowed.js'; document.title += '!';".utf8)
            )
        case (_, "/redirect-script"):
            result = response(url, 302, ["Location": "https://assets.example.test/cors.js"])
        case (_, "/throw.js"):
            result = response(
                url,
                200,
                ["Content-Type": "text/javascript", "Access-Control-Allow-Origin": "*"],
                Data(
                    """
                    setTimeout(() => { throw new Error('sample'); }, 0);
                    setTimeout(() => null.value, 0);
                    """.utf8
                )
            )
        case (_, "/cors.js"):
            let origin = request.value(forHTTPHeaderField: "Origin") ?? "-"
            let cookie = request.value(forHTTPHeaderField: "Cookie") ?? "-"
            var headers = [
                "Access-Control-Allow-Origin": url.query == "wildcard" ? "*" : "https://origin.example.test",
                "Set-Cookie": "received=1; Domain=example.test; Path=/",
                "Content-Type": "text/javascript",
            ]
            if url.query != "missing" { headers["Access-Control-Allow-Credentials"] = "true" }
            if url.query == "nosniff" {
                headers["Content-Type"] = "text/plain"
                headers["X-Content-Type-Options"] = "nosniff"
            }
            let status = url.query == "denied" ? 403 : 200
            result = response(url, status, headers, Data("document.title='\(origin)|\(cookie)'".utf8))
        case ("assets.example.test", "/restricted-hop"):
            result = response(
                url,
                302,
                ["Location": "/allowed.js", "Cross-Origin-Resource-Policy": "same-origin"],
                Data()
            )
        case (_, "/site.js"), ("assets.example.test", "/allowed.js"), ("origin.example.test", "/raw.js"):
            var headers = ["Content-Type": "text/javascript"]
            if url.path == "/site.js" { headers["Cross-Origin-Resource-Policy"] = "same-site" }
            if url.query == "cors" { headers["Access-Control-Allow-Origin"] = "*" }
            if url.path == "/raw.js" {
                headers = ["Content-Type": "text/plain", "X-Content-Type-Options": "NoSniff"]
            }
            result = response(url, 200, headers, Data("document.title='authorized'".utf8))
        case ("assets.other.test", "/unmarked.svg"):
            result = response(
                url,
                200,
                ["Content-Type": "image/svg+xml"],
                Data("<svg xmlns='http://www.w3.org/2000/svg' width='1' height='1'/>".utf8)
            )
        case ("origin.example.test", "/entry.js"):
            result = response(url, 302, ["Location": "https://assets.example.test/js/main.js"])
        case ("assets.example.test", "/js/main.js"):
            result = response(
                url,
                200,
                [
                    "Content-Type": "application/javascript; charset=UTF-8",
                    "Access-Control-Allow-Origin": "*",
                ],
                Data("document.title += '/' + import.meta.resolve('./sibling.js')".utf8)
            )
        case ("origin.example.test", "/plain.js"):
            result = response(url, 200, ["Content-Type": "text/plain"], Data("document.title='plain'".utf8))
        case ("origin.example.test", "/multiple-types.js"):
            result = response(
                url,
                200,
                ["Content-Type": "text/javascript, text/plain; charset=utf-8"],
                Data("document.title='executed'".utf8)
            )
        case ("origin.example.test", "/allowed.js"):
            result = response(
                url,
                200,
                ["Content-Type": "text/javascript"],
                Data("document.title='external'".utf8)
            )
        case ("origin.example.test", "/moved.js"):
            result = response(url, 302, ["Location": "https://destination.example.test/other.js"])
        case ("destination.example.test", "/other.js"):
            result = response(url, 200, ["Set-Cookie": "visited=yes; Path=/"])
        case ("origin.example.test", "/blocked"):
            result = page("<title>Stayed</title><script>window.location.href = 'file:///missing';</script>")
        case ("origin.example.test", "/chain"):
            let steps = Int(url.query ?? "") ?? 0
            result = page(
                steps == 0
                    ? "<title>Arrived</title>" : "<script>location.replace('/chain?\(steps - 1)');</script>"
            )
        case ("origin.example.test", "/start"):
            result = response(url, 302, ["Location": "https://destination.example.test/next"])
        case ("origin.unrelated.test", "/cross-reload"):
            result = response(url, 302, ["Location": "https://destination.example.test/again"])
        case ("origin.example.test", "/rewrite"):
            result = response(url, 302, ["Location": "https://destination.example.test/next#new"])
        case ("destination.example.test", "/next"):
            result = response(
                url,
                200,
                ["Set-Cookie": "visit=accepted; Path=/; HttpOnly; SameSite=Lax"],
                Data("<title>Reached</title>".utf8)
            )
        case ("destination.example.test", "/again"), ("target.other.test", "/strict"):
            let title = request.value(forHTTPHeaderField: "Cookie") ?? ""
            result = response(url, 200, [:], Data("<title>\(title)</title>".utf8))
        default:
            result = response(url, 404, [:])
        }
        client?.urlProtocol(self, didReceive: result.0, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: result.1)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

extension NavigationSessionTests {
    @Test func navigationAPIPrototypesInterceptCancelAndState() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  window.events = [];
                  const err = fn => {
                    try { fn(); return "ok"; }
                    catch (e) { return e.name; }
                  };
                  const protosOk = [
                    window.navigation instanceof Navigation,
                    window.navigation instanceof EventTarget,
                    navigation.currentEntry instanceof NavigationHistoryEntry,
                    navigation.currentEntry instanceof EventTarget,
                    Object.getPrototypeOf(NavigateEvent.prototype) === Event.prototype,
                    Object.getPrototypeOf(NavigationCurrentEntryChangeEvent.prototype) === Event.prototype,
                    err(() => Object.getOwnPropertyDescriptor(Navigation.prototype, "currentEntry").get.call({})) === "TypeError",
                    err(() => Object.getOwnPropertyDescriptor(NavigationHistoryEntry.prototype, "key").get.call({})) === "TypeError",
                    err(() => Object.getOwnPropertyDescriptor(NavigationDestination.prototype, "url").get.call({})) === "TypeError",
                    err(() => NavigateEvent.prototype.intercept.call({})) === "TypeError",
                    err(() => Object.getOwnPropertyDescriptor(NavigationCurrentEntryChangeEvent.prototype, "from").get.call({})) === "TypeError",
                  ].every(Boolean);

                  const startURL = location.href;
                  let initialEntry = navigation.currentEntry;
                  history.replaceState({ h: 1 }, "");
                  navigation.updateCurrentEntry({ state: { n: 10 } });
                  const stateIndependent = history.state.h === 1 && navigation.currentEntry.getState().n === 10
                    && navigation.currentEntry.key === initialEntry.key
                    && navigation.currentEntry.url === startURL;

                  navigation.addEventListener("currententrychange", e => {
                    window.events.push("change:" + e.navigationType + ":" + e.from.url + "->" + navigation.currentEntry.url);
                  });
                  navigation.addEventListener("navigatesuccess", () => window.events.push("success"));
                  navigation.addEventListener("navigateerror", () => window.events.push("error"));

                  (async () => {
                    // 1. Intercepted same-origin navigation updates URL without loading a document.
                    let interceptedEvent = null;
                    const onNav1 = e => {
                      interceptedEvent = e;
                      window.events.push("nav:" + e.navigationType + ":" + e.canIntercept + ":" + (e.signal instanceof AbortSignal) + ":" + e.destination.url);
                      e.intercept({
                        handler: async () => {
                          await Promise.resolve();
                          window.events.push("handled");
                        }
                      });
                    };
                    navigation.addEventListener("navigate", onNav1);
                    const r1 = navigation.navigate("/spa/page", { state: { page: 2 }, info: "go" });
                    const committed1 = await r1.committed;
                    const finished1 = await r1.finished;
                    navigation.removeEventListener("navigate", onNav1);
                    const afterIntercept = {
                      href: location.href,
                      entries: navigation.entries().length,
                      canGoBack: navigation.canGoBack,
                      canGoForward: navigation.canGoForward,
                      state: committed1.getState().page,
                      sameEntry: committed1.id === finished1.id && committed1.id === navigation.currentEntry.id,
                      info: interceptedEvent.info,
                      destOk: interceptedEvent.destination instanceof NavigationDestination,
                    };

                    // 2. preventDefault() without intercept() cancels and leaves URL unchanged.
                    const onNavCancel = e => e.preventDefault();
                    navigation.addEventListener("navigate", onNavCancel);
                    const r2 = navigation.navigate("/blocked");
                    r2.finished.catch(() => {});
                    const cancelErr = await r2.committed.then(() => "ok", e => e.name);
                    navigation.removeEventListener("navigate", onNavCancel);
                    const urlAfterCancel = location.pathname;

                    // 3. Rejected handler fires navigateerror, aborts signal, and rejects finished.
                    let rejectedSignalAborted = false;
                    const onNavReject = e => {
                      e.signal.addEventListener("abort", () => { rejectedSignalAborted = true; });
                      e.intercept({
                        handler: () => Promise.reject(new Error("boom"))
                      });
                    };
                    navigation.addEventListener("navigate", onNavReject);
                    const r3 = navigation.navigate("/fail");
                    await r3.committed;
                    const rejectMsg = await r3.finished.then(() => "ok", e => e.message);
                    navigation.removeEventListener("navigate", onNavReject);

                    // 4. Cross-origin navigation has canIntercept === false and throws SecurityError on intercept().
                    let crossOriginError = "";
                    const onNavCross = e => {
                      crossOriginError = e.canIntercept + ":" + err(() => e.intercept());
                      e.preventDefault();
                    };
                    navigation.addEventListener("navigate", onNavCross);
                    const r4 = navigation.navigate("https://other.example.test/x");
                    r4.finished.catch(() => {});
                    await r4.committed.catch(() => {});
                    navigation.removeEventListener("navigate", onNavCross);

                    document.title = JSON.stringify({
                      protosOk,
                      stateIndependent,
                      afterIntercept,
                      cancelErr,
                      urlAfterCancel,
                      rejectMsg,
                      rejectedSignalAborted,
                      crossOriginError,
                      events: window.events,
                    });
                  })();
                </script>
                """,
            url: URL(string: "https://origin.example.test/start")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        let deadline = ContinuousClock.now + .seconds(2)
        while page.title.isEmpty && ContinuousClock.now < deadline {
            if try await page.runDueTask(session: session) == nil {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        let json = try #require(
            try JSONSerialization.jsonObject(with: Data(page.title.utf8)) as? [String: Any]
        )
        #expect(json["protosOk"] as? Bool == true)
        #expect(json["stateIndependent"] as? Bool == true)
        let after = try #require(json["afterIntercept"] as? [String: Any])
        #expect(after["href"] as? String == "https://origin.example.test/spa/page")
        #expect(after["entries"] as? Int == 2)
        #expect(after["canGoBack"] as? Bool == true)
        #expect(after["canGoForward"] as? Bool == false)
        #expect(after["state"] as? Int == 2)
        #expect(after["sameEntry"] as? Bool == true)
        #expect(after["info"] as? String == "go")
        #expect(after["destOk"] as? Bool == true)
        #expect(json["cancelErr"] as? String == "AbortError")
        #expect(json["urlAfterCancel"] as? String == "/spa/page")
        #expect(json["rejectMsg"] as? String == "boom")
        #expect(json["rejectedSignalAborted"] as? Bool == true)
        #expect(json["crossOriginError"] as? String == "false:SecurityError")
        let events = try #require(json["events"] as? [String])
        #expect(events.contains("handled"))
        #expect(events.contains("success"))
        #expect(events.contains("error"))
        #expect(
            events.contains(
                "change:push:https://origin.example.test/start->https://origin.example.test/spa/page"
            )
        )
        #expect(page.url.path == "/fail")
        #expect(page.diagnostics.isEmpty)
    }
}

private func response(
    _ url: URL,
    _ status: Int,
    _ headers: [String: String],
    _ data: Data = Data()
) -> (HTTPURLResponse, Data) {
    (HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!, data)
}
