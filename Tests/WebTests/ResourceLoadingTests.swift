import ConformanceSupport
import CoreText
import DOM
import Foundation
import Graphics
import Layout
import Networking
import Synchronization
import Testing

@testable import Web

@Suite("Subresource loading", .serialized)
struct ResourceLoadingTests {
    private static func menloFontBytes() throws -> Data {
        let font = CTFontCreateWithName("Menlo" as CFString, 16, nil)
        let url = try #require(CTFontCopyAttribute(font, kCTFontURLAttribute) as? URL)
        return try Data(contentsOf: url)
    }

    @Test(
        "rebaseStyleSheet resolves bare string and url() entries inside image-set() without touching type()"
    )
    func rebaseStyleSheetImageSet() throws {
        let base = try #require(URL(string: "https://example.test/assets/styles/main.css"))
        let css =
            #".a { background-image: image-set("../img/low.png" 1x type("image/png"), url(../img/high.png) 2x); }"#
        let rebased = Page.rebaseStyleSheet(css, at: base)
        #expect(rebased.contains(#""https://example.test/assets/img/low.png""#))
        #expect(rebased.contains(#"url("https://example.test/assets/img/high.png")"#))
        #expect(rebased.contains(#"type("image/png")"#))
    }

    @Test("Only icon relations load, and an unusable icon leaves the page usable")
    func iconRequests() async throws {
        ResourceSelectionProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResourceSelectionProtocol.self]
        let page = Page(
            html: """
                <link rel="shortcut ICON" href="mark.png">
                <link rel="iconic" href="other.png">
                <link rel="icon" href=" ">
                """,
            url: URL(string: "https://resources.example.test/")!
        )
        try await page.prepare(session: BrowserSession(configuration: configuration))
        #expect(ResourceSelectionProtocol.requested.withLock { $0 } == ["mark.png"])
    }

    @Test(arguments: [true, false])
    func insertedExternalScriptLoads(setBeforeConnecting: Bool) async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <base href="/"><title>start</title><script>
                const script = document.createElement('script');
                script.referrerPolicy = 'origin';
                if (\(setBeforeConnecting)) script.src = 'active.js';
                script.onload = function(event) {
                  if (this === script && event.target === script && !event.bubbles)
                    Promise.resolve().then(() => document.title += 'loaded');
                };
                const fragment = document.createDocumentFragment();
                const group = document.createElement('div');
                group.append(script);
                fragment.append(group);
                document.head.appendChild(fragment);
                if (!\(setBeforeConnecting)) script.setAttribute('SRC', 'active.js');
                script.src = '/ignored.js';
                script.integrity = 'sha256-bad';
                document.body.append(script, script);
                script.remove();
                document.addEventListener('DOMContentLoaded', () => document.title += 'D');
                window.onload = () => document.title += document.readyState;
                </script><body>
                """,
            url: URL(string: "https://example.test/dir/page")!
        )
        try await page.prepare(session: session)
        #expect(page.title == "startD")
        try await drainImports(on: page, session: session)
        #expect(ModuleLoadingProtocol.paths == ["/active.js"])
        #expect(ModuleLoadingProtocol.referrer(of: "/active.js") == "https://example.test/")
        #expect(page.title == "startD!loadedcomplete")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func scriptPreparationRespectsParserAndOwnerDocument() async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <title>start</title><script id=ran src=/active.js></script><script id=empty></script>
                <script>
                const other = document.implementation.createHTMLDocument();
                const parsed = new DOMParser().parseFromString('<script src=/parsed.js><'+'/script>', 'text/html');
                document.head.append(parsed.querySelector('script'));
                const container = document.createElement('div');
                container.innerHTML = '<script src=/fragment.js><'+'/script>';
                document.head.append(container.cloneNode(true));
                document.head.appendChild(container.firstChild);
                document.head.lastChild.outerHTML = '<script src=/replacement.js><'+'/script>';
                for (const type of ['text/plain', ' ']) {
                  const block = document.createElement('script');
                  block.type = type;
                  block.src = '/ignored.js';
                  document.head.append(block);
                }
                const inert = other.createElement('script');
                inert.src = '/inert.js';
                other.head.append(inert);
                document.head.append(inert);
                const ran = document.getElementById('ran');
                ran.src = '/again.js';
                document.head.append(ran, ran.cloneNode(true));
                const moved = document.createElement('script');
                moved.src = '/active.js';
                moved.onload = moved.onerror = () => document.title += 'wrong';
                document.head.append(moved);
                document.head.append(moved.cloneNode());
                other.head.append(moved);
                const empty = document.getElementById('empty');
                const copy = empty.cloneNode();
                copy.src = '/active.js';
                document.head.append(copy);
                empty.src = '/active.js';
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(ModuleLoadingProtocol.paths == Array(repeating: "/active.js", count: 4))
        #expect(page.title == "start!!!")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func rejectedInsertedScriptsFireErrorsAndUnblockTheQueue() async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <title>start</title><script>
                function add(id, src) {
                  const script = document.createElement('script');
                  script.async = false;
                  script.src = src;
                  if (id === 'integrity') script.integrity = 'sha256-bad';
                  if (id === 'cors') script.crossOrigin = 'anonymous';
                  script.onerror = event => {
                    if (event.target === script) document.title += '/' + id;
                  };
                  script.addEventListener('load', () => document.title += '/' + id + '-load');
                  document.head.append(script);
                }
                add('csp','https://blocked.test/active.js');
                add('cors','https://other.test/active.js');
                add('integrity','/active.js');
                add('empty','');
                add('missing','/missing.js');
                add('ok','/active.js');
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(
            session: session,
            policyHeaders: ["script-src 'self' 'unsafe-inline' https://other.test"]
        )
        try await drainImports(on: page, session: session)
        #expect(
            ModuleLoadingProtocol.paths.sorted() == ["/active.js", "/active.js", "/active.js", "/missing.js"]
        )
        #expect(page.title == "start/csp/cors/integrity/empty/missing!/ok-load")
        #expect(page.diagnostics == [.scriptPolicyRejected, .resourceLoadFailure])
    }

    /// Logs events at script elements, in order, to the title.
    private static let scriptEventLog = """
        <title></title><script>
        const log = text => document.title += '/' + text;
        const seen = event => log(
          event.target.id + ':' + event.type + (event.bubbles || document.currentScript ? '?' : '')
        );
        document.addEventListener('DOMContentLoaded', () => log('ready'));
        window.onload = () => log('complete');
        </script>
        """

    @Test(
        "A parser-inserted script fires its event after it runs and before the next script",
        arguments: [
            "", "defer", "async", "type=module", "type=module async",
        ]
    )
    func parserScriptEvents(attributes: String) async throws {
        let session = moduleSession()
        let scripts = [("a", "logs"), ("b", "missing"), ("c", "throw"), ("d", "invalid")].map { id, name in
            "<script id=\(id) \(attributes) src=/\(name).js onload=seen(event) onerror=seen(event)></script>"
        }
        let page = Page(
            html: Self.scriptEventLog + scripts.joined(),
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(session: session)
        let events = "/run/settled/a:load/b:error/c:load/d:load"
        // An async script may run before or after the document is ready.
        if attributes.contains("async") {
            #expect(page.title.replacing("/ready", with: "") == events + "/complete")
        } else {
            #expect(page.title == events + "/ready/complete")
        }
        #expect(
            Set(page.diagnostics) == [.resourceLoadFailure, .scriptRuntimeFailure, .scriptSyntaxFailure]
        )
    }

    @Test("A parser-inserted script resolves its source against the base URL in effect when it is parsed")
    func parserScriptBaseURL() async throws {
        let session = moduleSession()
        let url = "https://example.test/dir/page"
        let page = Page(
            html: #"""
                <script src=a.js></script><script defer src=b.js></script><script type=module src=c.js></script>
                <base href=/one/>
                <script src=d.js></script><script defer src=e.js></script><script async src=f.js></script>
                <script type=module src=g.js></script>
                <script>document.write('<script src=h.js><\/script>')</script>
                <base href=/three/>
                <script>document.querySelector('base').href = '/two/'</script><script src=i.js></script>
                <script>document.querySelector('base').remove()</script><script src=j.js></script>
                """#,
            url: URL(string: url)!
        )
        try await page.prepare(session: session)
        let expected = [
            "/dir/a.js", "/dir/b.js", "/dir/c.js", "/one/d.js", "/one/e.js", "/one/f.js", "/one/g.js",
            "/one/h.js", "/two/i.js", "/three/j.js",
        ]
        let paths = Set(ModuleLoadingProtocol.paths)
        #expect(Set(expected).isSubset(of: paths))
        #expect(expected.allSatisfy { ModuleLoadingProtocol.referrer(of: $0) == url })
        // Speculative preload scanning resolves static markup before later scripts mutate <base>.
        #expect(paths.subtracting(expected).isSubset(of: ["/one/i.js", "/one/j.js"]))
    }

    @Test("Only a script that could not be fetched fires an error, and only an external one fires load")
    func moduleGraphAndInlineScriptEvents() async throws {
        let session = moduleSession()
        let page = Page(
            html: Self.scriptEventLog + """
                <script nonce=n id=classic onload=seen(event) onerror=seen(event)>1</script>
                <script nonce=n id=module type=module onload=seen(event) onerror=seen(event)>1</script>
                <script nonce=n id=bare type=module onload=seen(event) onerror=seen(event)>import 'x'</script>
                <script nonce=n id=missing type=module onload=seen(event) onerror=seen(event)>
                import './missing.js'</script>
                <script id=nested type=module src=/fails.js onload=seen(event) onerror=seen(event)></script>
                <script id=specifier type=module src=/bare.js onload=seen(event) onerror=seen(event)></script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(session: session)
        #expect(page.title == "/missing:error/nested:error/specifier:load/ready/complete")
    }

    /// HTML §4.12.1.1 "prepare the script element". The scripts marked in order run in order.
    @Test func insertedModulesRunWithTheirDependencies() async throws {
        let session = moduleSession()
        let page = Page(
            html: Self.scriptEventLog + """
                <script>
                const insert = (id, properties, inOrder) => {
                  const script = document.createElement('script');
                  Object.assign(script, { id, type: 'module', onload: seen, onerror: seen }, properties);
                  if (inOrder) script.async = false;
                  document.head.append(script);
                };
                insert('entry', { src: '/entry.js' }, true);
                insert('classic', { type: '', src: '/logs.js' }, true);
                insert('inline', { text: "import { shared } from '/shared.js'; log('inline ' + shared)" }, true);
                insert('nested', { src: '/fails.js' }, true);
                insert('missing', { text: "import '/missing.js'; log('unreachable')" }, true);
                insert('invalid', { src: '/invalid.js' }, true);
                insert('empty', { src: '' }, true);
                insert('any', { src: '/logs.js' });
                log('inserted');
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        let title = page.title
        #expect(title.hasPrefix("/inserted"))
        #expect(title.hasSuffix("/complete"))
        #expect(!title.contains("unreachable"))
        let inOrder = [
            "child/shared", "/entry:load", "/classic:load", "/inline shared", "/nested:error",
            "/missing:error",
            "/invalid:load", "/empty:error",
        ]
        let positions = inOrder.map { title.range(of: $0)?.lowerBound }
        #expect(!positions.contains(nil), "\(title)")
        #expect(positions.compactMap { $0 } == positions.compactMap { $0 }.sorted(), "\(title)")
        #expect(title.contains("/any:load"))
        #expect(ModuleLoadingProtocol.paths.count { $0 == "/shared.js" } == 1)
    }

    @Test func aSlowModuleHoldsUpOnlyItsOwnGraph() async throws {
        ResourceWindowProtocol.reset()
        let session = BrowserSession(configuration: .mocked(by: ResourceWindowProtocol.self))
        let page = Page(
            html: """
                <title></title><script>
                import('/slow.js').then(() => document.title += 'slow');
                for (const id of ['a', 'b']) {
                  const script = document.createElement('script');
                  script.type = 'module';
                  script.src = '/' + id + '.js';
                  document.head.append(script);
                }
                window.onload = () => document.title += '/loaded/';
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        func finish(_ name: String, source: String, then done: () -> Bool) async throws {
            let requests = ResourceWindowProtocol.pending.withLock { $0 }
            try #require(requests.first { $0.path == name }).finish(source: source)
            let limit = ContinuousClock.now + eventWaitLimit
            while !done(), .now < limit {
                if page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
                try await Task.sleep(for: .milliseconds(1))
            }
            #expect(done(), "\(page.title)")
        }
        func isPending(_ paths: [String]) -> Bool {
            Set(ResourceWindowProtocol.pending.withLock { $0.map(\.path) }) == Set(paths)
        }
        try await ResourceWindowProtocol.waitForRequests(3)
        // Both graphs need one module, which is requested once.
        try await finish("/b.js", source: "import '/both.js'; document.title += 'b'") {
            isPending(["/slow.js", "/a.js", "/both.js"])
        }
        try await finish("/a.js", source: "import '/both.js'; document.title += 'a'") {
            isPending(["/slow.js", "/both.js"])
        }
        try await finish("/both.js", source: "document.title += '1'") { page.title.hasSuffix("/loaded/") }
        #expect(["1ab/loaded/", "1ba/loaded/"].contains(page.title))
        #expect(isPending(["/slow.js"]))
        try await finish("/slow.js", source: "") { page.title.hasSuffix("slow") }
    }

    /// CSP §4.1.2. The violation of a request has no element.
    @Test(arguments: [
        "<script src=/active.js></script>", "<script defer src=/active.js></script>",
        "<script type=module src=/active.js></script>",
        "<script nonce=n>const s = document.createElement('script'); s.src = '/active.js'; document.head.append(s)</script>",
        """
        <script nonce=n>
        const s = document.createElement('script'); s.type = 'module'; s.src = '/active.js'; document.head.append(s)
        </script>
        """,
    ])
    func blockedExternalScriptsReportTheirPolicy(markup: String) async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <title></title><script nonce=n>
                document.addEventListener('securitypolicyviolation', event => document.title +=
                  [event.target.nodeName, event.effectiveDirective, event.blockedURI, event.originalPolicy].join('|'));
                </script>
                """ + markup,
            url: URL(string: "https://example.test/")!
        )
        let policy = "script-src 'nonce-n'"
        try await page.prepare(session: session, policyHeaders: [policy, "script-src * 'unsafe-inline'"])
        try await drainImports(on: page, session: session)
        #expect(page.title == "#document|script-src-elem|https://example.test/active.js|\(policy)")
        #expect(ModuleLoadingProtocol.paths.isEmpty)
    }

    @Test(arguments: [
        "<img src=/image><link rel=stylesheet href=/style>",
        """
        <script nonce=n>
            const img = new Image();
            img.src = '/image';
            const sheet = document.createElement('link');
            sheet.rel = 'stylesheet';
            sheet.href = '/style';
            document.head.append(sheet);
            document.body.append(img);
        </script>
        """,
    ])
    func blockedImagesAndSheetsReportTheirPolicy(markup: String) async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <body><script nonce=n>
                    const reports = [];
                    document.onsecuritypolicyviolation = event => {
                        reports.push([event.target.nodeName, event.effectiveDirective, event.blockedURI,
                                      event.originalPolicy].join('|'));
                        document.title = reports.sort().join(';');
                    };
                </script>
                """ + markup,
            url: URL(string: "https://example.test/")!
        )
        let policy = "default-src 'none'; script-src 'nonce-n'"
        try await page.prepare(
            session: session,
            policyHeaders: [policy, "img-src 'self'; style-src 'self'", "img-src 'none'"]
        )
        try await drainImports(on: page, session: session)
        #expect(ModuleLoadingProtocol.paths.isEmpty)
        #expect(
            page.title == "#document|img-src|https://example.test/image|\(policy);"
                + "#document|img-src|https://example.test/image|img-src 'none';"
                + "#document|style-src-elem|https://example.test/style|\(policy)"
        )
    }

    @Test func allowedResourceFailuresProduceNoPolicyReports() async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <title>clean</title><script>
                    document.onsecuritypolicyviolation = () => document.title = 'reported';
                </script>
                <link rel=stylesheet nonce=s href=/style><img src=/missing><link rel=stylesheet href=/missing.css nonce=s>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(session: session, policyHeaders: ["img-src 'self'; style-src-elem 'nonce-s'"])
        try await drainImports(on: page, session: session)
        #expect(page.title == "clean")
        #expect(ModuleLoadingProtocol.paths.sorted() == ["/missing", "/missing.css", "/style"])
    }

    /// CSP §5.5. The report hides where a redirect led.
    @Test(arguments: ["", "type=module"])
    func violationsNameTheRequestedAddressAndOnlyBlockingPolicies(attributes: String) async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <title></title><script nonce=n>
                document.addEventListener('securitypolicyviolation', event => document.title +=
                  [event.blockedURI, event.originalPolicy].join('|') + ' ');
                </script>
                <script \(attributes) src=/move-away></script>
                <script type=module src=https://other.test/not-script.js integrity="sha256-AAAA"></script>
                """,
            url: URL(string: "https://example.test/")!
        )
        let policies = ["script-src 'self' 'nonce-n' 'sha256-AAAA'", "script-src 'self' 'nonce-n' https:"]
        try await page.prepare(session: session, policyHeaders: policies)
        try await drainImports(on: page, session: session)
        #expect(
            page.title.trimmingCharacters(in: .whitespaces) == "https://example.test/move-away|\(policies[0])"
        )
    }

    @Test func modulesFollowTheirReferrerPolicyAttribute() async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <script type=module referrerpolicy=no-referrer src=/active.js></script>
                <script type=module src=/logs.js></script>
                <script>
                const script = document.createElement('script');
                Object.assign(script, { type: 'module', referrerPolicy: 'no-referrer', text: "import '/shared.js'" });
                document.head.append(script);
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(Set(ModuleLoadingProtocol.paths) == ["/active.js", "/logs.js", "/shared.js"])
        #expect(ModuleLoadingProtocol.referrer(of: "/active.js") == nil)
        #expect(ModuleLoadingProtocol.referrer(of: "/shared.js") == nil)
        #expect(ModuleLoadingProtocol.referrer(of: "/logs.js") == "https://example.test/")
    }

    @Test func rejectedInlineScriptsFireNoEvents() async throws {
        let page = Page(
            html: Self.scriptEventLog.replacing("<script>", with: "<script nonce=n>") + """
                <script id=classic>1</script><script id=module type=module>1</script>
                <script nonce=n>
                for (const id of ['classic', 'module']) document.getElementById(id).onerror = seen;
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(session: BrowserSession(), policyHeaders: ["script-src 'nonce-n'"])
        #expect(page.title == "/ready/complete")
        #expect(page.diagnostics == [.scriptPolicyRejected])
    }

    @Test("A source that is never fetched fires its error from a later task")
    func unusableParserScriptSources() async throws {
        let session = moduleSession()
        let page = Page(
            html: Self.scriptEventLog + """
                <script id=empty src></script><script id=url src="https://["></script>
                <script id=module type=module src></script><script id=map type=importmap src=/active.js></script>
                <script>for (const script of document.querySelectorAll('[src]')) script.onerror = seen;</script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(
            Set(page.title.split(separator: "/"))
                == ["empty:error", "url:error", "module:error", "map:error", "ready", "complete"]
        )
        #expect(page.title.hasSuffix("complete"))
        #expect(ModuleLoadingProtocol.paths.isEmpty)
    }

    @Test func emptyScriptSourcesDoNotPreventLaterScriptsFromLoading() async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <script>
                let errors = 0;
                for (let i = 0; i < 129; ++i) {
                  const script = document.createElement('script');
                  script.src = i === 128 ? '/active.js' : '';
                  script.onerror = () => ++errors;
                  document.head.append(script);
                }
                window.onload = () => document.title = 'loaded ' + errors;
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(ModuleLoadingProtocol.paths == ["/active.js"])
        #expect(page.title == "loaded 128")
        #expect(!page.diagnostics.contains(.scriptResourceLimit))
    }

    @Test func scriptsInsertedAfterLoadCanFollowLargeModuleGraphs() async throws {
        let session = moduleSession()
        let inserted = 100
        let imports = (0..<160).map { "import './shared.js?part=\($0)';" }
        let page = Page(
            html: """
                <title></title><script src="/active.js"></script>
                <script type=module>\(imports.joined())</script><script>
                window.onload = () => import('./shared.js').then(() => {
                  for (let i = 0; i < \(inserted); ++i) {
                    const script = document.createElement('script');
                    script.src = '/active.js';
                    script.onerror = () => document.title += 'E';
                    document.head.append(script);
                  }
                });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.title.filter { $0 == "!" }.count == inserted + 1)
        #expect(!page.title.contains("E"))
        #expect(page.diagnostics.isEmpty)
    }

    @Test(arguments: [false, true])
    func frameLoadWaitsForChildScriptsWithoutBlockingTimers(cancel: Bool) async throws {
        ResourceWindowProtocol.reset()
        let configuration = URLSessionConfiguration.mocked(by: ResourceWindowProtocol.self)
        let session = BrowserSession(configuration: configuration)
        let url = URL(string: "https://example.test/")!
        let task = Task {
            let page = Page(
                html: """
                    <iframe src=/child></iframe><script>
                    document.querySelector('iframe').addEventListener('load', () => document.title = document.cookie);
                    window.onload = () => document.title += '/parent';
                    </script>
                    """,
                url: url
            )
            defer { page.close() }
            try await page.prepare(session: session)
            try await drainImports(on: page, session: session)
            return page.title
        }
        defer { task.cancel() }
        try await ResourceWindowProtocol.waitForRequests(1)
        let deadline = ContinuousClock.now + eventWaitLimit
        while await session.documentCookie(for: url) != "phase=timer", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(await session.documentCookie(for: url) == "phase=timer")
        if cancel {
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            try await ResourceWindowProtocol.waitForRequests(0)
        } else {
            try #require(ResourceWindowProtocol.pending.withLock { $0.first }).finish()
            let title = try await task.value
            #expect(title == "phase=loaded/parent")
        }
    }

    @Test func orderedScriptsWaitForPredecessorsWhileAsyncScriptsRun() async throws {
        ResourceWindowProtocol.reset()
        let configuration = URLSessionConfiguration.mocked(by: ResourceWindowProtocol.self)
        let session = BrowserSession(configuration: configuration)
        let page = Page(
            html: """
                <title>start</title><script type=text/plain id=c>data</script><script>
                for (const id of ['a','b','c']) {
                  const s = id === 'c' ? document.getElementById(id) : document.createElement('script');
                  s.type = 'text/javascript';
                  s.id = id;
                  if (id !== 'c') s.async = false;
                  s.src = '/' + id + '.js';
                  if (id !== 'c') document.head.append(s);
                  s.onload = () => { if (document.currentScript === null) document.title += '.'; };
                }
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await ResourceWindowProtocol.waitForRequests(3)
        let requests = ResourceWindowProtocol.pending.withLock { $0 }
        for path in ["/b.js", "/c.js"] {
            let request = try #require(requests.first { $0.path == path })
            request.finish()
            try await waitUntil { page.nextTaskDeadline != nil }
            _ = try #require(try await page.runDueTask(session: session))
        }
        #expect(page.title == "startc.")
        try #require(requests.first { $0.path == "/a.js" }).finish()
        try await drainImports(on: page, session: session)
        #expect(page.title == "startc.a.b.")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func templateResourcesStayInertAndFollowingSiblingsRun() async throws {
        let session = moduleSession()
        let page = Page(
            html: #"""
                <head><title>start</title><template><link rel="stylesheet" href="/style">
                <script src="/hidden.js"></script><script>document.title += "bad"</script></template></head>
                <body><template><img src="/image"><iframe src="/frame"></iframe></template>
                <script>
                  document.write('<template><script>document.title += "bad"<\/script></template>');
                </script>
                <script src="/active.js"></script>
                """#,
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(session: session)
        #expect(ModuleLoadingProtocol.paths == ["/active.js"])
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "start!")
        #expect(!page.document.descendants.contains { ["img", "iframe", "link"].contains($0.tag) })
        let contents = page.document.descendants.compactMap(\.templateContents)
        let inertNodes = contents.flatMap(\.descendants)
        #expect(inertNodes.contains { $0["src"] == "/hidden.js" })
        let image = try #require(inertNodes.first { $0.tag == "img" })
        let layout = page.layout(viewport: CGSize(width: 200, height: 100))
        #expect(layout.frames[ObjectIdentifier(image)] == nil)
    }

    @Test func detachedHTMLDocumentsNeverLoadResourcesOrRunScripts() async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <title>start</title><script>
                  customElements.define("x-item", class extends HTMLElement {
                    constructor() { super(); document.title += "constructed"; }
                  });
                  const other = document.implementation.createHTMLDocument("other");
                  const inline = other.createElement("script");
                  inline.text = 'document.title += "ran"';
                  other.body.append(inline, other.createElement("x-item"));
                  for (const name of ["script", "img", "iframe", "link"]) {
                    const node = other.createElement(name);
                    node.setAttribute("rel", "stylesheet");
                    node.setAttribute(name === "link" ? "href" : "src", "https://example.test/" + name);
                    other.body.append(node);
                  }
                  const parsed = new DOMParser().parseFromString(
                    '<link rel=stylesheet href=/style><img src=/image><iframe src=/frame></iframe>' +
                    '<x-item></x-item><script>document.title += "ran"<'+ '/script><script src=/active.js><' + '/script>',
                    "text/html");
                  if (other.body.querySelectorAll("script").length === 2 && parsed.querySelector("x-item") &&
                      parsed.body.querySelectorAll("script").length === 2) document.title += "!";
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(ModuleLoadingProtocol.paths.isEmpty)
        #expect(page.title == "start!")
    }

    @Test func networkErrorsReachConsoleWithoutRecording() async throws {
        let session = moduleSession()
        let url = URL(string: "https://example.test/document")!
        let page = try await Page.load(url, session: session)
        try await drainImports(on: page, session: session)
        let entries = page.console.snapshot.filter { $0.category == .network }
        let missing = try #require(entries.first { $0.network?.status == 404 })
        #expect(missing.network?.method == "POST")
        #expect(missing.network?.address == "https://example.test/missing")
        #expect(
            entries.contains {
                $0.network?.address == "https://other.test/blocked" && $0.network?.status == nil
            }
        )
    }

    @Test func networkRecordingFollowsDocumentRequests() async throws {
        let session = moduleSession()
        let log = NetworkLog()
        let url = URL(string: "https://example.test/document")!
        log.isRecording = true
        let page = try await Page.load(url, session: session, networkLog: log)
        try await drainImports(on: page, session: session)
        let records = log.snapshot
        #expect(records.count == 7)
        #expect(records.map(\.id) == records.map(\.id).sorted())
        #expect(records.map(\.start) == records.map(\.start).sorted())
        #expect(records.allSatisfy { ($0.duration ?? .seconds(-1)) >= .zero })
        let interactive = try #require(log.milestones.domContentLoaded)
        #expect(try #require(log.milestones.load) >= interactive)
        for kind in [NetworkLog.Kind.document, .styleSheet, .script, .image] {
            let row = try #require(records.first { $0.kind == kind })
            #expect(row.state == .finished)
            #expect(row.decodedSize > 0)
        }
        let requests = records.filter { $0.kind == .fetch }
        let ok = try #require(requests.first { $0.status == 200 })
        #expect(ok.state == .finished)
        #expect(ok.decodedSize == 5)
        #expect(ok.transferredSize == 5)
        #expect(log.body(for: ok.id)?.data == Data("hello".utf8))
        let missing = try #require(requests.first { $0.status == 404 })
        #expect(missing.method == "POST")
        #expect(missing.state == .failed("HTTP error"))
        #expect(missing.initiator == "https://example.test/script")
        #expect(missing.line == 2)
        let message = try #require(page.console.snapshot.first { $0.network?.status == 404 })
        #expect(message.network?.address == missing.address)
        #expect(message.position?.line == missing.line)
        #expect(message.offset >= missing.start)
        let refused = try #require(requests.first { $0.status == nil })
        #expect(refused.state == .blocked("Content Security Policy"))
        #expect(!ModuleLoadingProtocol.paths.contains("/blocked"))
        log.preserveLog = true
        _ = try await Page.load(url.appendingPathComponent("next"), session: session, networkLog: log)
        #expect(log.snapshot.count == records.count + 1)
        log.preserveLog = false
        _ = try await Page.load(url.appendingPathComponent("last"), session: session, networkLog: log)
        #expect(log.snapshot.count == 1)
        #expect(log.body(for: ok.id) == nil)
        log.clear()
        #expect(log.snapshot.isEmpty)
    }

    @Test(arguments: [false, true])
    func abortedLoadsKeepTheOriginalDocumentsNetworkPolicy(preserve: Bool) async throws {
        let session = moduleSession()
        let log = NetworkLog()
        log.preserveLog = preserve
        log.disableCache = true
        let origin = URL(string: "https://example.test/")!
        let page = Page(html: "<script></script>", url: origin)
        try await page.prepare(session: session, policyHeaders: ["connect-src 'self'"], networkLog: log)
        func fetch() async throws {
            _ = try await page.evaluateConsole("fetch('/probe')", in: page.console, session: session)
            try await drainImports(on: page, session: session)
        }
        try await fetch()
        #expect(log.snapshot.isEmpty)
        #expect(ModuleLoadingProtocol.cachePolicy != .reloadIgnoringLocalCacheData)
        log.isRecording = true
        try await fetch()
        let original = try #require(log.snapshot.first)
        await #expect(throws: URLError.self) {
            _ = try await Page.load(origin.appending(path: "timeout"), session: session, networkLog: log)
        }
        let failed = try #require(log.snapshot.last)
        #expect(failed.state == .failed("Timeout"))
        #expect(failed.navigationID != original.navigationID)
        #expect(log.snapshot.contains(original) == preserve)
        try await fetch()
        #expect(ModuleLoadingProtocol.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(log.snapshot.last?.navigationID == original.navigationID)
        _ = try await page.evaluateConsole(
            "fetch('https://other.test/blocked')",
            in: page.console,
            session: session
        )
        try await drainImports(on: page, session: session)
        #expect(log.snapshot.last?.state == .blocked("Content Security Policy"))
        #expect(!ModuleLoadingProtocol.paths.contains("/blocked"))

        _ = try await Page.load(origin.appending(path: "text"), session: session, networkLog: log)
        let replaced = log.snapshot
        #expect(replaced.last?.navigationID != failed.navigationID)
        try await fetch()
        #expect(log.snapshot == replaced)
        #expect(ModuleLoadingProtocol.cachePolicy != .reloadIgnoringLocalCacheData)
    }

    @Test(arguments: [false, true])
    func aPendingLoadCannotCommitAfterCancellationOrReplacement(replaced: Bool) async throws {
        let session = moduleSession()
        let log = NetworkLog()
        log.isRecording = true
        log.preserveLog = true
        let url = URL(string: "https://example.test/text")!
        var active = try await Page.load(url, session: session, networkLog: log)
        var activeLoad = try #require(log.milestones.load)
        let (ready, arrived) = AsyncStream<Void>.makeStream()
        let (release, resume) = AsyncStream<Void>.makeStream()
        let pending = Task {
            defer { arrived.finish() }
            _ = try await Page.load(url, session: session, networkLog: log) { stage in
                guard stage == .complete else { return }
                arrived.yield()
                for await _ in release {}
            }
        }
        defer { resume.finish() }
        var iterator = ready.makeAsyncIterator()
        _ = try #require(await iterator.next())
        if replaced {
            active = try await Page.load(url, session: session, networkLog: log)
            activeLoad = try #require(log.milestones.load)
        } else {
            pending.cancel()
        }
        resume.finish()
        await #expect(throws: CancellationError.self) { try await pending.value }
        #expect(log.milestones.load == activeLoad)
        let records = log.snapshot.filter { $0.kind == .document }
        #expect(Set(records.map(\.navigationID)).count == records.count)
        let current = try #require(replaced ? records.last : records.first)
        _ = try await active.evaluateConsole("fetch('/probe')", in: active.console, session: session)
        try await drainImports(on: active, session: session)
        #expect(log.snapshot.last?.kind == .fetch)
        #expect(log.snapshot.last?.navigationID == current.navigationID)
    }

    @Test func domContentLoadedDoesNotWaitForAScriptFreeStyleSheet() async throws {
        ResourceWindowProtocol.reset()
        let session = BrowserSession(configuration: .mocked(by: ResourceWindowProtocol.self))
        let log = NetworkLog()
        log.isRecording = true
        let stages = Mutex<[Page.LoadProgress]>([])
        let preparation = Task {
            let page = Page(
                html: "<link rel=stylesheet href=/held.css><p id=target>sample</p>",
                url: URL(string: "https://example.test/")!
            )
            defer { page.close() }
            var lifecycle: [String] = []
            page.document.addEventListener("readystatechange") { _ in lifecycle.append("readystatechange") }
            page.document.addEventListener("DOMContentLoaded") { _ in lifecycle.append("DOMContentLoaded") }
            try await page.prepare(
                session: session,
                progress: { stage in stages.withLock { $0.append(stage) } },
                networkLog: log
            )
            let target = try #require(page.document.descendants.first { $0["id"] == "target" })
            let height = page.layout(viewport: CGSize(width: 200, height: 100)).frames[
                ObjectIdentifier(target)
            ]?.height
            return (lifecycle, height)
        }
        defer { preparation.cancel() }

        try await ResourceWindowProtocol.waitForRequests(1)
        #expect(log.milestones.domContentLoaded != nil)
        #expect(log.milestones.load == nil)

        try #require(ResourceWindowProtocol.pending.withLock { $0.first }).finish(
            source: "#target { height: 37px }"
        )
        let (lifecycle, height) = try await preparation.value
        #expect(height == 37)
        #expect(lifecycle == ["readystatechange", "DOMContentLoaded", "readystatechange"])
        #expect(stages.withLock { $0 } == [.stylesLoaded, .domReady])
    }

    @Test func scriptAfterStyleSheetKeepsDomContentLoadedBlocked() async throws {
        ResourceWindowProtocol.reset()
        let session = BrowserSession(configuration: .mocked(by: ResourceWindowProtocol.self))
        let log = NetworkLog()
        log.isRecording = true
        let preparation = Task {
            let page = Page(
                html: """
                    <link rel=stylesheet href=/held.css>
                    <script>document.addEventListener('DOMContentLoaded', () => document.title = 'ready')</script>
                    """,
                url: URL(string: "https://example.test/")!
            )
            defer { page.close() }
            try await page.prepare(session: session, networkLog: log)
            return page.title
        }
        defer { preparation.cancel() }

        try await ResourceWindowProtocol.waitForRequests(1)
        #expect(log.milestones.domContentLoaded == nil)

        try #require(ResourceWindowProtocol.pending.withLock { $0.first }).finish()
        #expect(try await preparation.value == "ready")
        #expect(log.milestones.domContentLoaded != nil)
    }

    @Test("Independent external sheets prepare concurrently without changing cascade or diagnostics")
    func independentExternalSheetsKeepCascadeAndDiagnosticOrder() async throws {
        ResourceWindowProtocol.reset()
        let session = BrowserSession(configuration: .mocked(by: ResourceWindowProtocol.self))
        let preparation = Task {
            let page = Page(
                html: """
                    <link rel=stylesheet href=/first.css><link rel=stylesheet href=/second.css>
                    <p id=target>sample</p>
                    """,
                url: URL(string: "https://example.test/")!
            )
            defer { page.close() }
            try await page.prepare(session: session)
            let target = try #require(page.document.descendants.first { $0["id"] == "target" })
            let height = page.layout(viewport: CGSize(width: 200, height: 100)).frames[
                ObjectIdentifier(target)
            ]?.height
            let diagnostics = page.console.snapshot.filter { $0.category == .css }
            return (height, diagnostics)
        }
        defer { preparation.cancel() }

        try await ResourceWindowProtocol.waitForRequests(2)
        let requests = ResourceWindowProtocol.pending.withLock { $0 }
        try #require(requests.first { $0.path == "/first.css" }).finish(
            source: "#target { height: 17px; first-unknown: 1 }"
        )
        try #require(requests.first { $0.path == "/second.css" }).finish(
            source: "#target { height: 29px; second-unknown: 1 }"
        )

        let (height, diagnostics) = try await preparation.value
        #expect(height == 29)
        #expect(
            diagnostics.map(\.text) == [
                "Unsupported CSS property: first-unknown", "Unsupported CSS property: second-unknown",
            ]
        )
        #expect(
            diagnostics.map(\.position?.address) == [
                "https://example.test/first.css", "https://example.test/second.css",
            ]
        )
    }

    @Test func cancelingAScriptFreeStyleSheetLoadDoesNotCompleteTheDocument() async throws {
        ResourceWindowProtocol.reset()
        let session = BrowserSession(configuration: .mocked(by: ResourceWindowProtocol.self))
        let log = NetworkLog()
        log.isRecording = true
        let preparation = Task {
            let page = Page(
                html: "<link rel=stylesheet href=/held.css>",
                url: URL(string: "https://example.test/")!
            )
            defer { page.close() }
            try await page.prepare(session: session, networkLog: log)
        }
        defer { preparation.cancel() }

        try await ResourceWindowProtocol.waitForRequests(1)
        preparation.cancel()
        await #expect(throws: CancellationError.self) { try await preparation.value }
        try await ResourceWindowProtocol.waitForRequests(0)
        #expect(log.milestones.domContentLoaded != nil)
        #expect(log.milestones.load == nil)
    }

    @Test(arguments: ["same-origin", "cors"], ["default", "no-store", "no-cache", "reload"])
    func crossOriginPostRedirectRespectsRequestMode(mode: String, cache: String) async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <script>
                  fetch('/move-away', {method: 'POST', mode: '\(mode)', cache: '\(cache)', body: 'private'})
                    .catch(error => document.title = error.name);
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.title == "TypeError")
        // A CORS request can follow the redirect, but its response lacks permission.
        let expected = mode == "cors" ? ["/move-away", "/blocked"] : ["/move-away"]
        #expect(ModuleLoadingProtocol.paths == expected)
        // The browser's cache directives must not trigger a CORS preflight.
        #expect(ModuleLoadingProtocol.requests.withLock { $0.allSatisfy { $0.httpMethod == "POST" } })
    }

    @Test(arguments: ["no-store", "reload", "no-cache"])
    func fetchCacheModeControlsRevalidationAndStorageAcrossRedirects(cache: String) async throws {
        let visits = Mutex(0)
        let directives = cache == "no-cache" ? "max-age=0/-" : "no-cache/no-cache"
        try await withLoopbackServer { line, headers, _ in
            let control = headers["cache-control"] ?? "-"
            let pragma = headers["pragma"] ?? "-"
            if line.hasPrefix("GET /start ") {
                guard "\(control)/\(pragma)" == directives else { return ("400 Bad Request", "") }
                return ("307 Temporary Redirect\r\nLocation: /item", "")
            }
            let visit = visits.withLock {
                $0 += 1
                return $0
            }
            return ("200 OK\r\nCache-Control: max-age=600", "\(visit):\(control)/\(pragma)")
        } run: { url in
            let session = BrowserSession()
            let page = Page(
                html: """
                    <script>
                    (async () => {
                      const read = async (...args) => (await fetch(...args)).text();
                      const cache = '\(cache)';
                      const request = new Request('/start', {cache});
                      const headers = {'Cache-Control': 'max-age=99', Pragma: 'custom'};
                      document.title = [
                        await read('/item'),
                        await read(request.clone()),
                        await read('/item', {cache, headers}),
                        await read('/item')
                      ].join('|');
                    })().catch(e => document.title = e.name);
                    </script>
                    """,
                url: url
            )
            defer { page.close() }
            try await page.prepare(session: session)
            try await drainImports(on: page, session: session)
            let cached = cache == "no-store" ? "1:-/-" : "3:max-age=99/custom"
            #expect(page.title == "1:-/-|2:\(directives)|3:max-age=99/custom|\(cached)")
        }
    }

    @Test func fetchCacheOnlyNeverUsesNetworkAndForceCacheReusesStaleEntry() async throws {
        let visits = Mutex(0)
        try await withLoopbackServer { _, _, _ in
            let visit = visits.withLock {
                $0 += 1
                return $0
            }
            return ("200 OK\r\nCache-Control: max-age=0", "response\(visit)")
        } run: { url in
            let session = BrowserSession()
            let page = Page(
                html: """
                    <script>
                    (async () => {
                      const read = async cache => (await fetch('/item', {mode: 'same-origin', cache})).text();
                      document.title = [
                        await read('only-if-cached').catch(error => error.name),
                        await read('force-cache'),
                        await read('only-if-cached'),
                        await read('force-cache')
                      ].join('|');
                    })().catch(e => document.title = e.name);
                    </script>
                    """,
                url: url
            )
            defer { page.close() }
            let log = NetworkLog()
            try await page.prepare(session: session, networkLog: log)
            try await drainImports(on: page, session: session)
            #expect(page.title == "TypeError|response1|response1|response1")
            log.isRecording = true
            log.disableCache = true
            _ = try await page.evaluateConsole(
                """
                fetch('/item', {mode:'same-origin', cache:'only-if-cached'})
                  .then(() => document.title = 'loaded', error => document.title = error.name)
                """,
                in: page.console,
                session: session
            )
            try await drainImports(on: page, session: session)
            #expect(page.title == "TypeError")
            #expect(visits.withLock { $0 } == 1)
        }
    }

    @Test(arguments: [false, true])
    func bufferedUploadsPreserveTheRequestBytesAndMediaType(useXHR: Bool) async throws {
        try await withLoopbackServer { line, headers, body in
            let untypedPut = line.hasPrefix("PUT /echo ") && headers["content-type"] == nil
            guard line.hasPrefix("POST /echo ") || untypedPut else { return ("400 Bad Request", "") }
            let type = headers["content-type"] ?? ""
            return ("200 OK\r\nContent-Type: \(type)", body)
        } run: { url in
            let session = BrowserSession()
            let page = Page(
                html: #"""
                    <script>
                    (async () => {
                      function send({method = "POST", headers = {}, body}) {
                        if (!\#(useXHR)) {
                          const request = new Request("/echo", {method, headers, body});
                          return fetch(request.clone());
                        }
                        return new Promise((resolve, reject) => {
                          const x = new XMLHttpRequest();
                          x.open(method, "/echo");
                          x.responseType = "arraybuffer";
                          for (const [name, value] of Object.entries(headers)) x.setRequestHeader(name, value);
                          x.onerror = reject;
                          x.onload = () => resolve(new Response(x.response, {
                            headers: {"Content-Type": x.getResponseHeader("Content-Type") || ""}
                          }));
                          x.send(body);
                        });
                      }

                      const fields = new FormData();
                      fields.append("label", "original");
                      fields.append("file", new Blob(["café"]), "note");
                      const pending = send({body: fields});
                      fields.set("label", "changed");
                      const parsed = await (await pending).formData();
                      const values = [parsed.get("label"), await parsed.get("file").text()];
                      for (const init of [
                        {body: new URLSearchParams({x:"a b"})},
                        {body: new Blob(["y"], {type:"text/csv"})},
                        {body: "{}", headers: {"Content-Type":"application/json"}},
                        {body: new Uint8Array([65, 0, 66]).subarray(1)},
                        {body: new DataView(new Uint8Array([7, 8, 9]).buffer, 1, 1)},
                        {body: new Blob(["z"], {type:"text/csv"}), headers: {"Content-Type":"text/txt;charset=ascii"}},
                        {method: "PUT", body: new Uint8Array([67]).buffer}
                      ]) {
                        const reply = await send(init);
                        const type = reply.headers.get("content-type") || "";
                        values.push(type, type ? await reply.text() : [...await reply.bytes()].join());
                      }
                      document.title = values.join("|");
                    })().catch(e => document.title = String(e));
                    </script>
                    """#,
                url: url
            )
            defer { page.close() }
            try await page.prepare(session: session)
            try await drainImports(on: page, session: session)
            #expect(
                page.title
                    == "original|café|application/x-www-form-urlencoded;charset=UTF-8|x=a+b|text/csv|y|application/json|{}||0,66||8|text/txt;charset=ascii|z||67"
            )
        }
    }

    @Test(arguments: [false, true])
    func uploadEventsFollowTheBytesOnTheWire(inWorker: Bool) async throws {
        let script = #"""
            const report = value => typeof document === "undefined" ? postMessage(value) : document.title = value;
            const types = ["loadstart", "progress", "abort", "error", "timeout", "load", "loadend"];
            function send(body, {method = "POST", url = "/small", late = false, stop} = {}) {
              return new Promise(resolve => {
                const x = new XMLHttpRequest(), seen = [];
                x.open(method, url);
                x.onreadystatechange = () => { if (x.readyState === 4) seen.push("done"); };
                for (const type of types) if (type !== "progress") x.addEventListener(type, () => seen.push(type));
                x.addEventListener("loadend", () => resolve(seen.join()));
                const listen = () => {
                  for (const type of types) x.upload.addEventListener(type, e => {
                    if (e.target !== x.upload || !(e instanceof ProgressEvent) || !e.isTrusted ||
                        e.lengthComputable !== e.total > 0) seen.push("event");
                    if (type === "progress" && typeof body === "object") {
                      if (!(0 < e.loaded && e.loaded < e.total && e.total === body.length)) seen.push("count");
                      if (stop) stop(x);
                      stop = null;
                    } else seen.push(`^${type} ${e.loaded}/${e.total}`);
                  });
                };
                if (!late) listen();
                x.send(body);
                if (late) listen();
              });
            }
            (async () => {
              const large = new Uint8Array(16 << 20);
              report([
                await send("café"),
                await send("moved", {url: "/moved"}),
                await send(""),
                await send(null),
                await send("ignored", {method: "GET"}),
                await send("late", {late: true}),
                await send(large, {url: "/stall", stop: x => x.abort()}),
                await send(large, {url: "/stall", stop: x => x.timeout = 1}),
                await send(large, {url: "/drop"}),
              ].join("|"));
            })().catch(e => report(String(e)));
            """#
        let entry = inWorker ? "new Worker('/worker.js').onmessage = e => document.title = e.data" : script
        try await withLoopbackServer(stalledPath: "/stall") { line, _, _ in
            if line.hasPrefix("GET / ") {
                let html = "<title>pending</title><script>\(entry)</script>"
                return ("200 OK\r\nContent-Type: text/html", html)
            }
            if line.hasPrefix("GET /worker.js ") {
                return ("200 OK\r\nContent-Type: text/javascript; charset=utf-8", script)
            }
            if line.contains(" /moved ") { return ("303 See Other\r\nLocation: /small", "") }
            return ("200 OK", "")
        } run: { url in
            let session = BrowserSession()
            let page = try await Page.load(url, session: session)
            defer { page.close() }
            try await waitForResult(on: page, session: session)
            #expect(
                page.title.components(separatedBy: "|") == [
                    "loadstart,^loadstart 0/5,^progress 5/5,^load 5/5,^loadend 5/5,done,load,loadend",
                    "loadstart,^loadstart 0/5,^progress 5/5,^load 5/5,^loadend 5/5,done,load,loadend",
                    "loadstart,^loadstart 0/0,^progress 0/0,^load 0/0,^loadend 0/0,done,load,loadend",
                    "loadstart,done,load,loadend",
                    "loadstart,done,load,loadend",
                    "loadstart,done,load,loadend",
                    "loadstart,^loadstart 0/16777216,done,^abort 0/0,^loadend 0/0,abort,loadend",
                    "loadstart,^loadstart 0/16777216,done,^timeout 0/0,^loadend 0/0,timeout,loadend",
                    "loadstart,^loadstart 0/16777216,done,^error 0/0,^loadend 0/0,error,loadend",
                ]
            )
        }
    }

    @Test func uploadProgressWaitsBetweenEventsButAlwaysReportsTheEnd() async throws {
        let size = 24 << 20
        // URLSession counts about every 100 ms. The pauses make the body take several counts to send.
        try await withLoopbackServer(limit: size + 8192, pause: .milliseconds(20)) { _, _, _ in
            ("200 OK", "")
        } run: { url in
            let session = BrowserSession()
            let page = Page(
                html: """
                    <title>pending</title><script>
                    const x = new XMLHttpRequest(), counts = [];
                    x.upload.onprogress = e => counts.push(e.loaded);
                    x.onloadend = () => document.title = `${counts.length <= 2 || counts.length}/${counts.at(-1)}`;
                    x.open("POST", "/");
                    x.send(new Uint8Array(\(size)));
                    </script>
                    """,
                url: url
            )
            defer { page.close() }
            // No time passes for the page, so only the first count and the last can be due.
            let start = ContinuousClock.now
            try await page.prepare(session: session, now: { start })
            try await waitForResult(on: page, session: session)
            #expect(page.title == "true/\(size)")
        }
    }

    enum RequestAPI: CaseIterable { case fetch, xhr, workerXHR }

    @Test(arguments: [301, 302, 303], RequestAPI.allCases)
    func fetchMethodFollowsTheRequestAcrossRedirects(rewrite: Int, api: RequestAPI) async throws {
        let xhr = api != .fetch
        let script =
            xhr
            ? """
            const x = new XMLHttpRequest();
            x.open('pOsT', '/a', true);
            x.setRequestHeader('Content-Type', 'text/csv;charset=us-ascii');
            x.setRequestHeader('Content-Language', 'en');
            x.onload = () => { \(api == .workerXHR ? "postMessage(x.status)" : "document.title = x.status") };
            x.send({ toString() { return 'café'; } });
            """
            : "fetch('/a',{method:'POST',body:'hello'}).then(r=>document.title=r.status)"
        let entry =
            api == .workerXHR
            ? "const w = new Worker('/worker.js'); w.onmessage = e => { document.title = e.data; w.terminate(); }"
            : script
        try await withLoopbackServer { line, headers, body in
            if line.hasPrefix("GET / ") {
                return ("200 OK\r\nContent-Type: text/html", "<script>\(entry)</script>")
            }
            if line.hasPrefix("GET /worker.js ") {
                return ("200 OK\r\nContent-Type: text/javascript; charset=utf-8", script)
            }
            if line.hasPrefix("GET /result "), body.isEmpty, headers["content-type"] == nil,
                headers["content-language"] == nil
            {
                return ("200 OK\r\nContent-Type: text/plain; charset=iso-8859-1", "ok")
            }
            // Accept each redirect only if the preceding request carried its original body and headers.
            if body == (xhr ? "café" : "hello"),
                headers["content-type"]?.lowercased()
                    == (xhr ? "text/csv;charset=utf-8" : "text/plain;charset=utf-8"),
                !xhr || headers["content-language"] == "en",
                headers["origin"]?.hasPrefix("http://127.0.0.1:") == true
            {
                if line.hasPrefix("POST /a ") { return ("307 Temporary Redirect\r\nLocation: /b", "") }
                if line.hasPrefix("POST /b ") { return ("308 Permanent Redirect\r\nLocation: /c", "") }
                if line.hasPrefix("POST /c ") { return ("\(rewrite) Redirect\r\nLocation: /result", "") }
            }
            return ("400 Bad Request", "")
        } run: { url in
            let session = BrowserSession()
            let log = NetworkLog()
            log.isRecording = true
            let page = try await Page.load(url, session: session, networkLog: log)
            try await drainImports(on: page, session: session, networkLog: log)
            let hops = log.snapshot.filter { $0.kind == .fetch }
            #expect(hops.map(\.method) == ["POST", "POST", "POST", "GET"])
            #expect(hops.map(\.status) == [307, 308, rewrite, 200])
            #expect(page.title == "200")
            let last = try #require(hops.last)
            #expect(log.body(for: last.id)?.charset == "iso-8859-1")
        }
    }

    private func moduleSession() -> BrowserSession {
        ModuleLoadingProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ModuleLoadingProtocol.self]
        return BrowserSession(configuration: configuration)
    }

    @Test func navigatorMatchesRequestsAcrossRedirectsAndRealms() async throws {
        let session = moduleSession()
        let url = URL(string: "https://example.test/entry.js")!
        _ = try await session.navigate(to: url)
        let page = Page(
            html: """
                <script>navigator.userAgent = "changed"; document.title = navigator.userAgent</script>
                <script type=module src="/shared.js"></script>
                """,
            url: url
        )
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title.contains(" Browser/"))
        #expect(ModuleLoadingProtocol.paths == ["/entry.js", "/rewritten/main.js", "/shared.js"])
        #expect(ModuleLoadingProtocol.userAgents.allSatisfy { $0 == page.title })
        #expect(await DedicatedWorkerRuntime().run("navigator.userAgent") == .value(page.title))
    }

    @Test("Module entries share a document map across aliases, redirects, and cycles")
    func moduleGraphLoadsEachRequestOnce() async throws {
        let session = moduleSession()
        let page = Page(
            html:
                "<script type=module src='/entry.js'></script><script type=module src='/entry.js'></script>",
            url: URL(string: "https://modules.example.test/document")!
        )

        try await page.prepare(session: session)

        #expect(page.title == "child/shared")
        for path in ["/rewritten/child.js", "/shared.js"] {
            #expect(
                ModuleLoadingProtocol.referrer(of: path) == "https://modules.example.test/rewritten/main.js"
            )
        }
        #expect(page.diagnostics.isEmpty)
        let paths = ModuleLoadingProtocol.paths
        #expect(paths.prefix(2) == ["/entry.js", "/rewritten/main.js"])
        #expect(paths.dropFirst(2).sorted() == ["/rewritten/child.js", "/shared.js"])
    }

    @Test("JSON imports share their default export and isolate failed loads by module type")
    func jsonModuleImports() async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <link rel=modulepreload as=json href="/data">
                <script>JSON.parse = () => { throw 1; };</script>
                <script type=module>
                    import data from './data' with { type: 'json' };
                    import * as ns from './data' with { type: 'json' };
                    data.count++;
                    const json = { with: { type: 'json' } };
                    const reason = e => e.name;
                    Promise.all([
                        import('./data', json).then(m => m === ns && m.default === data && Object.keys(m).join()),
                        import('./data').catch(reason),
                        import('./active.js', json).catch(reason),
                        import('./invalid', json).catch(reason),
                        import('./empty').catch(reason).then(name =>
                            import('./empty', json).then(m => name === 'TypeError' && m.default === null))
                    ]).then(values => document.title += data.count + '/' + values.join('/'));
                </script>
                """,
            url: URL(string: "https://modules.example.test/document")!
        )
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.title == "3/default/TypeError/TypeError/SyntaxError/true")
        #expect(page.diagnostics.isEmpty)
        #expect(
            ModuleLoadingProtocol.paths.sorted() == [
                "/active.js", "/data", "/data", "/empty", "/empty", "/invalid",
            ]
        )
    }

    @Test("Local modules distinguish JavaScript and JSON by file type")
    func localModuleTypes() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "export default 2".write(
            to: directory.appending(path: "number.js"),
            atomically: true,
            encoding: .utf8
        )
        try "[3]".write(to: directory.appending(path: "list.json"), atomically: true, encoding: .utf8)
        let page = Page(
            html: """
                <script type=module>
                    import n from './number.js';
                    import list from './list.json' with { type: 'json' };
                    document.title = String(n + list[0]);
                </script>
                """,
            url: directory.appending(path: "index.html")
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "5")
        #expect(page.diagnostics.isEmpty)
    }

    @Test("Unsupported static attributes fail before fetching a dependency")
    func unsupportedModuleAttributes() async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <script type=module>import './active.js' with { type: 'javascript' };</script>
                <script type=module>export * from './shared.js' with { extra: 'value' };</script>
                """,
            url: URL(string: "https://modules.example.test/document")!
        )
        try await page.prepare(session: session)
        #expect(ModuleLoadingProtocol.paths.isEmpty)
        #expect(!page.diagnostics.isEmpty)
    }

    @Test("A suspended document module reports a rejected await at the checkpoint")
    func moduleAwaitDocumentError() async throws {
        let page = Page(
            html: """
                <script type=module>
                    document.title = await Promise.resolve('started');
                    await Promise.reject(new Error('failed'));
                    document.title = 'unreachable';
                </script>
                <script type=module>document.title += '/next';</script>
                """,
            url: URL(string: "https://modules.example.test/document")!
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "started/next")
        #expect(page.diagnostics == [.scriptRuntimeFailure])
    }

    @Test("Inline module entries do not share an identity")
    func inlineModuleEntriesRemainDistinct() async throws {
        let page = Page(
            html:
                "<script type=module>document.title += 'first'</script><script type=module>document.title += '/second'</script>",
            url: URL(string: "https://modules.example.test/document")!
        )

        try await page.prepare(session: BrowserSession())

        #expect(page.title == "first/second")
        #expect(page.diagnostics.isEmpty)
    }

    @Test("Import maps use the document base, longest prefixes and the referrer's most specific scope")
    func scopedModuleSpecifiers() async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <base href="/views/pane/">
                <script type=importmap>
                {
                  "imports":{"lib/":"/missing/", "lib/theme/":"/", "value":"/missing.js"},
                  "scopes":{
                    "../":{"value":null, "alias":"../../shared.js"},
                    "./":{"value":"/shared.js", "./old.js":"/shared.js"}
                  }
                }
                </script>
                <script>window.loadValue = () => import('value');</script>
                <script type=module>
                import * as shared from 'value';
                if (import.meta.resolve('alias') === import.meta.resolve('./dir/../old.js'))
                    Promise.all([loadValue(), import('lib/theme/shared.js')]).then(([a,b]) => {
                        if (a === shared && b === shared) document.title = shared.shared;
                    });
                </script>
                """,
            url: URL(string: "https://modules.example.test/document")!
        )
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.title == "shared")
        #expect(page.diagnostics.isEmpty)
        #expect(ModuleLoadingProtocol.paths == ["/shared.js"])
    }

    @Test("Later maps add names without replacing previous mappings or prepared static imports")
    func multipleImportMaps() async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <script type=importmap>{"imports":{"original":"./shared.js"}}</script>
                <script type=module>
                    import {shared} from './shared.js';
                    document.title = shared;
                </script>
                <script>
                    const map = document.createElement('script');
                    map.type = 'importmap';
                    map.text = JSON.stringify({imports:{
                        original:null, './shared.js':'./active.js', next:'./shared.js'
                    }});
                    document.head.append(map);
                </script>
                <script type=module>
                    if (import.meta.resolve('original') === import.meta.resolve('./shared.js'))
                        import('next').then(ns => document.title += '/' + ns.shared);
                </script>
                """,
            url: URL(string: "https://modules.example.test/document")!
        )
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.title == "shared/shared")
        #expect(page.diagnostics.isEmpty)
        #expect(ModuleLoadingProtocol.paths == ["/shared.js"])
    }

    @Test("Invalid maps are atomic and a later map cannot rescue a previous unresolved import")
    func importMapOrder() async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <script type=importmap src="/active.js"></script>
                <script type=importmap>{"imports":{"later":"/active.js"},}</script>
                <script type=importmap>{"imports":{"later":"/active.js"},"scopes":{"/":[]}}</script>
                <script type=module>import 'later'; document.title = 'early';</script>
                <script type=importmap>{"imports":{"later":"/shared.js"}}</script>
                <script type=module>import {shared} from 'later'; document.title += shared;</script>
                """,
            url: URL(string: "https://modules.example.test/document")!
        )
        try await page.prepare(session: session)
        #expect(page.title == "shared")
        #expect(ModuleLoadingProtocol.paths == ["/shared.js"])
        #expect(page.diagnostics.contains(.scriptSyntaxFailure))
        #expect(page.diagnostics.contains(.resourceLoadFailure))
    }

    @Test("A deferred import uses the final script URL and document cookies", arguments: ["", "type=module"])
    func dynamicImportsUseDocumentModuleMap(_ attributes: String) async throws {
        let session = moduleSession()
        let page = Page(
            html:
                "<script \(attributes) src='/redirect.js'></script><script>document.cookie = 'key=value'</script>",
            url: URL(string: "https://modules.example.test/document")!
        )

        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)

        #expect(page.title == "key=value")
        #expect(
            ModuleLoadingProtocol.referrer(of: "/dir/cookie.js")
                == "https://modules.example.test/dir/script.js"
        )
        #expect(page.diagnostics.isEmpty)
        #expect(
            ModuleLoadingProtocol.paths
                == ["/redirect.js", "/dir/script.js", "/dir/cookie.js"]
        )
    }

    @Test("Module links fetch before import without running the script and share matching requests")
    func moduleLinkPreload() async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <link id=first rel="alternate MODULEPRELOAD" crossorigin href="/active.js">
                <script>
                  const first = document.getElementById("first");
                  document.title = String(first.relList.supports("modulepreload"));
                  first.onload = () => {
                    document.title += "/ready";
                    Promise.all([import("/active.js"), import("/active.js")]).then(([a,b]) => {
                      document.title += "/" + (a === b);
                      const link = document.createElement("link");
                      link.rel = "modulepreload";
                      link.onload = () => {
                        document.title += "/added";
                        import("/active.js?other").then(() => document.title += "/done");
                      };
                      document.head.append(link);
                      link.href = "/active.js?other";
                    });
                  };
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.title == "true/ready!/true/added!/done")
        #expect(ModuleLoadingProtocol.paths == ["/active.js", "/active.js"])
        #expect(page.diagnostics.isEmpty)
    }

    @Test(
        "Static imports share pending module links only with compatible fetch options",
        arguments: ["", "crossorigin=use-credentials", "referrerpolicy=no-referrer", "integrity=sha256-AAAA"]
    )
    func moduleLinkFetchOptions(_ attributes: String) async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <meta http-equiv="Content-Security-Policy" content="script-src 'self' 'unsafe-inline'">
                <link rel=modulepreload href=/active.js \(attributes)>
                <script type=module>import "./active.js"; document.title += "imported"</script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.title == "!imported")
        #expect(
            ModuleLoadingProtocol.paths == Array(repeating: "/active.js", count: attributes.isEmpty ? 1 : 2)
        )
    }

    @Test("Module links reject invalid destinations and MIME types and respond to href changes")
    func moduleLinkEvents() async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <script>
                const link = document.createElement("link");
                link.rel = "modulepreload";
                link.href = "/active.js";
                link.as = "image";
                link.onerror = () => {
                  if (link.as === "image") {
                    document.title += "destination/";
                    link.as = "script";
                    link.href = "/probe";
                  } else {
                    document.title += "mime/";
                    link.href = "/shared.js";
                  }
                };
                link.onload = () => document.title += "loaded";
                document.head.append(link);
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.title == "destination/mime/loaded")
        #expect(ModuleLoadingProtocol.paths == ["/probe", "/shared.js"])
    }

    @Test("A module link cannot authorize a parser script under strict-dynamic")
    func moduleLinkParserPolicy() async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <title>start</title>
                <link rel=modulepreload href="/active.js">
                <script type=module src="/active.js"></script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session, policyHeaders: ["script-src 'strict-dynamic'"])
        try await drainImports(on: page, session: session)
        #expect(page.title == "start")
        #expect(ModuleLoadingProtocol.paths == ["/active.js"])
        #expect(page.diagnostics.contains(.scriptPolicyRejected))
    }

    @Test("A module link neither delays the load event nor evaluates its module")
    func moduleLinkWindowLoad() async throws {
        ResourceWindowProtocol.reset()
        let session = BrowserSession(configuration: .mocked(by: ResourceWindowProtocol.self))
        let page = Page(
            html: """
                <link rel=modulepreload href=/held.js onload="document.title += '/link'">
                <script>window.onload = () => document.title = "window"</script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await ResourceWindowProtocol.waitForRequests(1)
        #expect(page.title == "window")
        try #require(ResourceWindowProtocol.pending.withLock { $0.first }).finish(
            source: "document.title += '/evaluated'"
        )
        try await drainImports(on: page, session: session)
        #expect(page.title == "window/link")
    }

    @Test("Concurrent imports and a timer reuse a static namespace and its graph")
    func dynamicImportsReuseStaticEntriesAndDependencies() async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <script type=module>
                import * as shared from './shared.js';
                Promise.all([import('./middle.js'), import('./middle.js')]).then(([a, b]) => {
                    if (a === b && a.leaf === shared) {
                        setTimeout(() => import('./shared.js').then(c => {
                            if (c === shared) document.title = c.shared;
                        }), 0);
                    }
                });
                </script>
                """,
            url: URL(string: "https://modules.example.test/document")!
        )

        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)

        #expect(page.title == "shared")
        #expect(page.diagnostics.isEmpty)
        #expect(ModuleLoadingProtocol.paths == ["/shared.js", "/middle.js", "/leaf.js"])
        #expect(ModuleLoadingProtocol.referrer(of: "/middle.js") == "https://modules.example.test/document")
        #expect(ModuleLoadingProtocol.referrer(of: "/leaf.js") == nil)
    }

    @Test("A cached import retains its turn when a later timer becomes overdue")
    func cachedModulePrecedesLaterTimer() async throws {
        let session = moduleSession()
        let clock = Mutex(ContinuousClock.now)
        let page = Page(
            html: """
                <script type=module>
                import * as shared from './shared.js';
                setTimeout(() => {
                    import('./shared.js').then(ns => { if (ns === shared) document.title += 'import'; });
                    setTimeout(() => { document.title += 'timer'; }, 2);
                    document.title = 'sync';
                }, 0);
                </script>
                """,
            url: URL(string: "https://modules.example.test/document")!
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        _ = try await page.runDueTask(session: session)
        #expect(page.title == "sync")
        clock.withLock { $0 += .milliseconds(10) }
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.title == "syncimporttimer")
        #expect(ModuleLoadingProtocol.paths == ["/shared.js"])
        #expect(page.diagnostics.isEmpty)
    }

    @Test("Deferred imports inherit credentials from the referring module even with identical base URLs")
    func dynamicImportCredentials() async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <script type=module crossorigin=use-credentials>
                setTimeout(() => import('https://other.example.test/wildcard.js').catch(e => document.title = e.name), 0);
                </script>
                <script type=module>export const unused = 1;</script>
                """,
            url: URL(string: "https://modules.example.test/document")!
        )

        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)

        #expect(page.title == "TypeError")
        #expect(page.diagnostics.isEmpty)
        #expect(ModuleLoadingProtocol.paths == ["/wildcard.js"])
    }

    @Test(arguments: [
        ("bare", "TypeError", []),
        ("./blocked.js", "TypeError", []),
        ("bad/target", "TypeError", []),
        ("pkg/%2e%2e/active.js", "TypeError", []),
        ("remote", "TypeError", []),
        ("untrusted", "TypeError", ["/active.js"]),
        ("https://blocked.example.test/value.js", "TypeError", []),
        ("./not-script.js", "TypeError", ["/not-script.js"]),
        ("./throw.js", "custom", ["/throw.js"]),
    ])
    func dynamicImportFailuresRejectInOrderAndReuseTheModuleMap(
        _ specifier: String,
        _ name: String,
        _ expectedRequests: [String]
    ) async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <script type=importmap>
                {"imports":{
                    "./blocked.js":"./active.js", "bad/":"/file", "pkg/":"/dir/",
                    "remote":"https://blocked.example.test/value.js", "untrusted":"./active.js"
                }, "scopes":{"/":{"./blocked.js":null}}, "integrity":{"/active.js":"sha256-AAAA"}}
                </script>
                <script>
                import('\(specifier)').catch(e => {
                    document.title += e.name;
                    import('\(specifier)').catch(() => document.title += 'again');
                });
                document.title = 'sync';
                </script>
                """,
            url: URL(string: "https://modules.example.test/document")!
        )

        try await page.prepare(session: session, policyHeaders: ["script-src 'self' 'unsafe-inline'"])
        try await drainImports(on: page, session: session)

        #expect(page.title == "sync\(name)again")
        #expect(page.diagnostics.isEmpty)
        #expect(ModuleLoadingProtocol.paths == expectedRequests)
    }

    @Test(arguments: ["/child", "/with-frame"])
    func loadDeadlineCancelsHeldScript(path: String) async throws {
        ResourceWindowProtocol.reset()
        let configuration = URLSessionConfiguration.mocked(by: ResourceWindowProtocol.self)
        let session = BrowserSession(configuration: configuration)
        let url = try #require(URL(string: "https://resources.example.test" + path))
        do {
            _ = try await Page.load(
                url,
                session: session,
                waitingFor: .windowLoad(timeout: .milliseconds(50))
            )
            Issue.record("Returned a page with a script still holding its load event")
        } catch let error as URLError {
            #expect(error.code == .timedOut)
        }
        try await ResourceWindowProtocol.waitForRequests(0)
    }

    @Test("Closing the document cancels dynamic scripts and detached images without blocking a timer")
    func closingCancelsDynamicResources() async throws {
        ResourceWindowProtocol.reset()
        let configuration = URLSessionConfiguration.mocked(by: ResourceWindowProtocol.self)
        let session = BrowserSession(configuration: configuration)
        let page = Page(
            html: """
                <link rel=modulepreload href="/pending.js">
                <script>
                import('./pending.js').then(() => document.title = 'late');
                const script = document.createElement('script');
                script.src = '/pending-classic.js';
                script.onload = script.onerror = () => document.title = 'late';
                document.head.append(script);
                const image = new Image();
                image.onload = image.onerror = () => document.title = 'late';
                image.src = '/pending.png';
                setTimeout(() => location.href = '/next', 0);
                </script>
                """,
            url: URL(string: "https://resources.example.test/")!
        )

        try await page.prepare(session: session)
        try await ResourceWindowProtocol.waitForRequests(3)
        let update = try await page.runDueTask(session: session)
        #expect(update?.navigation == .navigate(URL(string: "https://resources.example.test/next")!))
        page.close()
        try await ResourceWindowProtocol.waitForRequests(0)
        #expect(page.nextTaskDeadline == nil)
        #expect(page.title != "late")
    }

    @Test("A module dependency failure prevents its importer from running")
    func missingModuleDependencyStopsImporter() async throws {
        let session = moduleSession()
        let page = Page(
            html:
                "<script type=module src='/fails.js'></script><script type=module src='/fails.js'></script><script>document.title = 'later'</script>",
            url: URL(string: "https://modules.example.test/document")!
        )

        try await page.prepare(session: session)

        #expect(page.title == "later")
        #expect(page.diagnostics == [.resourceLoadFailure])
        #expect(ModuleLoadingProtocol.paths == ["/fails.js", "/missing.js"])
    }

    enum ModuleOutcome: CaseIterable { case success, failure, cancel }

    @Test(
        "Sibling imports fetch concurrently and evaluate in source order",
        arguments: ModuleOutcome.allCases
    )
    func concurrentSiblingImports(_ outcome: ModuleOutcome) async throws {
        ResourceWindowProtocol.reset()
        let configuration = URLSessionConfiguration.mocked(by: ResourceWindowProtocol.self)
        configuration.httpMaximumConnectionsPerHost = 2
        let log = NetworkLog()
        log.isRecording = true
        let task = Task {
            let page = Page(
                html: """
                    <title>start/</title><script type=module>
                      import './first.js'; import './second.js';
                      document.title += 'entry';
                    </script>
                    """,
                url: URL(string: "https://resources.example.test/")!
            )
            try await page.prepare(session: BrowserSession(configuration: configuration), networkLog: log)
            return (page.title, page.diagnostics)
        }
        defer { task.cancel() }

        try await ResourceWindowProtocol.waitForRequests(2)
        let requests = ResourceWindowProtocol.pending.withLock { $0 }
        let first = try #require(requests.first { $0.path == "/first.js" })
        let second = try #require(requests.first { $0.path == "/second.js" })
        switch outcome {
        case .cancel:
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            try await ResourceWindowProtocol.waitForRequests(0)
        case .failure:
            second.finish(source: "export const = ;")
            try await ResourceWindowProtocol.waitForRequests(0)
            let (title, diagnostics) = try await task.value
            #expect(title == "start/")
            #expect(diagnostics == [.scriptSyntaxFailure])
        case .success:
            second.finish(source: "import './shared.js'; document.title += 'second/'")
            try await ResourceWindowProtocol.waitForRequests(2)
            first.finish(
                source: "import './sub/../shared.js'; import './tail.js'; document.title += 'first/'"
            )
            try await ResourceWindowProtocol.waitForRequests(2)
            let dependencies = ResourceWindowProtocol.pending.withLock { $0 }
            try #require(dependencies.first { $0.path == "/tail.js" }).finish(source: "")
            try #require(dependencies.first { $0.path == "/shared.js" }).finish(
                source: "document.title += 'shared/'"
            )
            let (title, diagnostics) = try await task.value
            #expect(title == "start/shared/first/second/entry")
            #expect(diagnostics.isEmpty)
            #expect(log.snapshot.filter { $0.address.hasSuffix("/shared.js") }.count == 1)
        }
    }

    @Test("A selected CSS image still records a failed request")
    func missingSelectedCSSImageRecordsFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let page = Page(
            html: "<style>div { background-image: url(missing.png) }</style><div></div>",
            url: directory.appending(path: "index.html")
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics == [.resourceLoadFailure])
    }

    @Test("Only CSS images with a potential consumer are fetched")
    func unusedCSSImagesAreNotFetched() async throws {
        ResourceSelectionProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResourceSelectionProtocol.self]
        let page = Page(
            html: """
                <style>
                :root { --selected-image: var(--asset); --asset: url(custom.png); --unused: url(unused.png) }
                .visible { background-image: url(visible.png) }
                .variable { background-image: var(--selected-image) }
                .absent { background-image: url(absent.png) }
                button:hover { background-image: url(hover.png) }
                aside::before { background-image: url(generated.png) }
                ul { list-style: url(marker.png) }
                @media (min-width: 1000px) { .responsive { background-image: url(responsive.png) } }
                .scripted { background-image: url(scripted.png) }
                </style>
                <div class="visible variable"></div><button></button><aside></aside><div class="responsive"></div><i></i>
                <ul><li></ul>
                <script>document.querySelector('i').className = 'scripted'</script>
                """,
            url: URL(string: "https://resources.example.test/")!
        )
        try await page.prepare(session: BrowserSession(configuration: configuration))
        #expect(page.diagnostics.isEmpty)
        let requested = Set(ResourceSelectionProtocol.requested.withLock { $0 })
        #expect(
            requested == [
                "custom.png", "visible.png", "hover.png", "generated.png", "marker.png", "responsive.png",
                "scripted.png",
            ]
        )
    }

    @Test("Ready tasks share CSS image discovery until the last style change")
    func cssImagesUseFinalStyleOfReadyTasks() async throws {
        DynamicCSSImageProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DynamicCSSImageProtocol.self]
        let session = BrowserSession(configuration: configuration)
        let page = Page(
            html: """
                <style>.pending { background: url(/pending.svg) }</style>
                <div id="box"></div>
                <script>
                  const box = document.getElementById('box');
                  setTimeout(() => { box.className = 'pending'; }, 0);
                  setTimeout(() => {
                    box.className = '';
                    box.style.backgroundImage = 'url(/ready.svg)';
                  }, 0);
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let instant = ContinuousClock.now
        try await page.prepare(session: session, now: { instant })
        try await drainImports(on: page, session: session)
        #expect(DynamicCSSImageProtocol.paths == ["/ready.svg"])
        #expect(page.images["/ready.svg"] != nil)
    }

    @Test("Dynamically matched CSS background and mask images fetch and paint")
    func dynamicCSSImagesFetchAndPaint() async throws {
        DynamicCSSImageProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DynamicCSSImageProtocol.self]
        let session = BrowserSession(configuration: configuration)
        let page = Page(
            html: """
                <style>
                .badge::before { content: ''; display: inline-block; width: 12px; height: 12px; }
                .badge.ready::before { background-image: url(/icon.svg); background-repeat: no-repeat; }
                .chip { width: 12px; height: 12px; background: #000; }
                .chip.masked { mask-image: url(/mask.svg); }
                .added { display: block; width: 10px; height: 10px; background-image: url(/inserted.svg); }
                </style>
                <div class="badge"></div><div class="chip"></div><div id="host"></div>
                <script>
                setTimeout(() => {
                  document.querySelector('.badge').classList.add('ready');
                  document.querySelector('.chip').classList.add('masked');
                  const item = document.createElement('span');
                  item.className = 'added';
                  document.body.append(item);
                  document.getElementById('host').style.backgroundImage = 'url(/inline.svg)';
                }, 0);
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let viewport = LayoutViewport(size: CGSize(width: 120, height: 120))
        try await page.prepare(session: session, viewport: viewport)
        #expect(DynamicCSSImageProtocol.paths.isEmpty)
        #expect(page.images.isEmpty)

        // Present an initial layout to verify live layout invalidation/refresh when CSS images arrive.
        var layout: LayoutEngine? = page.makeLayout(viewport: viewport.size)
        _ = layout?.paint(scroll: 0)

        var painted = false
        try await drainImports(on: page, session: session) { update in
            if update.applyLayout(to: &layout) { painted = true }
        }
        #expect(painted)
        #expect(page.diagnostics.isEmpty)
        #expect(
            DynamicCSSImageProtocol.paths.sorted() == [
                "/icon.svg", "/inline.svg", "/inserted.svg", "/mask.svg",
            ]
        )
        #expect(page.images["/icon.svg"] != nil)
        #expect(page.images["/mask.svg"] != nil)
        #expect(page.images["/inserted.svg"] != nil)
        #expect(page.images["/inline.svg"] != nil)

        let finalLayout = layout ?? page.makeLayout(viewport: viewport.size)
        let list = finalLayout.paint(scroll: 0).displayList
        let drewImage = list.commands.contains { command in
            switch command {
            case .image, .tile: true
            default: false
            }
        }
        let drewMask = list.commands.contains { command in
            if case .group(_, let effects, _) = command { return effects.mask != nil }
            return false
        }
        #expect(drewImage)
        #expect(drewMask)

        // Console mutations settled via Page.settle also fetch and paint newly matched CSS images.
        // One call must pick up a reply that arrives while it sleeps. A busy Mac gets a new image
        // and more time.
        for (attempt, duration) in [Duration.milliseconds(200), .seconds(2), .seconds(20)].enumerated() {
            let path = "/delayed-\(attempt).svg"
            try await page.settle(
                evaluating: ["document.body.style.backgroundImage = 'url(\(path))'"],
                for: duration,
                session: session
            )
            let isDelivered = page.images[path] != nil
            // The next call must not wake for this reply.
            if !isDelivered { try await drainImports(on: page, session: session) }
            #expect(DynamicCSSImageProtocol.paths.filter { $0 == path }.count == 1)
            if isDelivered { return }
        }
        Issue.record("Page.settle did not pick up the reply")
    }

    @Test("Dynamic stylesheets, CSP img-src, and failed CSS images are handled without retrying")
    func dynamicCSSImageStylesheetsPolicyAndFailures() async throws {
        DynamicCSSImageProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DynamicCSSImageProtocol.self]
        let session = BrowserSession(configuration: configuration)
        let page = Page(
            html: """
                <style>
                .broken { background-image: url(/missing.svg); }
                .denied { background-image: url(https://blocked.test/denied.svg); }
                .neutral { color: black; }
                </style>
                <div id="target" class="themed"></div>
                <img src="https://blocked.test/initial.svg">
                <script>
                window.onload = () => {
                  const link = document.createElement('link');
                  link.rel = 'stylesheet';
                  link.href = '/styles/theme.css';
                  document.head.append(link);
                  document.getElementById('target').classList.add('broken', 'denied');
                };
                </script>
                """,
            url: URL(string: "https://example.test/page")!
        )
        defer { page.close() }
        try await page.prepare(
            session: session,
            policyHeaders: [
                "img-src 'self'", "style-src 'self' 'unsafe-inline'", "script-src 'unsafe-inline'",
            ]
        )
        try await drainImports(on: page, session: session)

        // Relative URL in the dynamically loaded stylesheet resolves against the stylesheet URL.
        #expect(page.images["https://example.test/assets/sheet-bg.svg"] != nil)
        #expect(page.images["/missing.svg"] == nil)
        #expect(page.images["https://blocked.test/denied.svg"] == nil)
        #expect(page.diagnostics == [.resourceLoadFailure])
        #expect(
            DynamicCSSImageProtocol.paths.sorted() == [
                "/assets/sheet-bg.svg", "/missing.svg", "/styles/theme.css",
            ]
        )

        // Subsequent DOM mutations must not retry previously failed or blocked CSS images.
        _ = try await page.evaluateConsole(
            "document.getElementById('target').classList.add('neutral')",
            in: page.console,
            session: session
        )
        try await drainImports(on: page, session: session)
        #expect(DynamicCSSImageProtocol.paths.filter { $0 == "/missing.svg" }.count == 1)
        #expect(!DynamicCSSImageProtocol.paths.contains("/denied.svg"))
    }

    @Test("A font face uses its first available source in the active media", arguments: [false, true])
    func fontSourceOrder(active: Bool) async throws {
        ResourceSelectionProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResourceSelectionProtocol.self]
        let page = Page(
            html: """
                <style>
                @media (min-width: 300px) {
                    @font-face { font-family: Next; src: local("No Such Face"), url(old.eot) format("embedded-opentype"),
                        url(broken.woff2) format("woff2"), url(symbols.ttf), url(never.ttf) }
                }
                @font-face { font-family: Own; src: local("Arial Bold"), url(never.ttf); size-adjust: 200% }
                </style>
                <p style="font: 10px Next, Own">\(active ? "\u{2701}" : "a")</p><p style="font: 10px Own">b</p>
                """,
            url: URL(string: "https://resources.example.test/read/")!
        )
        defer { page.close() }
        let size = CGSize(width: active ? 300 : 280, height: 100)
        try await page.prepare(
            session: BrowserSession(configuration: configuration),
            viewport: .init(size: size)
        )
        #expect(
            ResourceSelectionProtocol.requested.withLock { $0 }
                == (active ? ["broken.woff2", "symbols.ttf"] : [])
        )
        let fonts = page.makeLayout(viewport: size).paint(scroll: 0).displayList.commands.compactMap {
            command -> String? in
            guard case .text(_, let font, _, _, _) = command else { return nil }
            return "\(CTFontCopyPostScriptName(font)) \(CTFontGetSize(font))"
        }
        #expect(fonts == [active ? "ZapfDingbatsITC 10.0" : "Arial-BoldMT 20.0", "Arial-BoldMT 20.0"])
    }

    @Test("SVG content requests its fonts and images, and paints an image that arrives later")
    func svgContentResources() async throws {
        DynamicCSSImageProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DynamicCSSImageProtocol.self]
        let session = BrowserSession(configuration: configuration)
        let page = Page(
            html: """
                <style>@font-face { font-family: Face; src:url(/face.ttf) } svg { font-family: Face }</style>
                <svg width="20" height="20"><text y="20">A</text><image href="/first.svg"/></svg>
                <script>setTimeout(() => document.querySelector('image').setAttribute('href', '/later.svg'), 0)</script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let viewport = LayoutViewport(size: CGSize(width: 120, height: 120))
        try await page.prepare(session: session, viewport: viewport)
        #expect(DynamicCSSImageProtocol.paths.sorted() == ["/face.ttf", "/first.svg"])

        var layout: LayoutEngine? = page.makeLayout(viewport: viewport.size)
        _ = layout?.paint(scroll: 0)
        try await drainImports(on: page, session: session) { _ = $0.applyLayout(to: &layout) }
        #expect(DynamicCSSImageProtocol.paths.contains("/later.svg"))
        let list = (layout ?? page.makeLayout(viewport: viewport.size)).paint(scroll: 0).displayList
        let bitmap = try #require(
            list.commands.compactMap { command -> CGImage? in
                guard case .image(let bitmap, _, _) = command else { return nil }
                return bitmap
            }.first
        )
        let bytes = try #require(bitmap.dataProvider?.data) as Data
        let start = 5 * bitmap.bytesPerRow + 5 * 4
        #expect(Array(bytes[start..<start + 4]) == [0, 170, 0, 255])
    }

    @Test("Font preloads fetch independently of layout and feed late matching rules")
    func fontPreload() async throws {
        ResourceSelectionProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResourceSelectionProtocol.self]
        let session = BrowserSession(configuration: configuration)
        let page = Page(
            html: """
                <title>events</title><base href="/assets/">
                <link rel="other PRELOAD" as="FONT" href="extra.ttf" crossorigin type="font/ttf"
                      onload="document.title += 'x'">
                <link rel="preload" as="font" href="selected.ttf" crossorigin>
                <link rel=preload as=font href="./selected.ttf" crossorigin onload="document.title+='x'">
                <link rel=preload as=font href="wide.ttf" media="(min-width:400px)">
                <link rel="preload" as="font" href="print.ttf" media="print">
                <link rel="preload" as="font" href="unsupported.ttf" type="image/png">
                <style>@font-face { font-family: Idle; src:url(idle.ttf) }</style>
                <p>A</p>
                """,
            url: URL(string: "https://resources.example.test/read/")!
        )
        defer { page.close() }
        let size = CGSize(width: 300, height: 100)
        try await page.prepare(session: session, viewport: .init(size: size))
        try await drainImports(on: page, session: session)
        #expect(page.title == "eventsxx")
        #expect(page.fonts.isEmpty)
        #expect(
            ResourceSelectionProtocol.requested.withLock { $0.sorted() } == ["extra.ttf", "selected.ttf"]
        )
        _ = try await page.evaluateConsole(
            """
            const style = document.createElement('style');
            style.textContent = '@font-face { font-family: Late; src:url(./selected.ttf) } p { font-family: Late }';
            document.head.appendChild(style);
            """,
            in: page.console,
            session: session
        )
        _ = page.makeLayout(viewport: size)
        try await drainImports(on: page, session: session)
        #expect(page.fonts["Late"]?.count == 1)
        #expect(
            ResourceSelectionProtocol.requested.withLock { $0.sorted() } == ["extra.ttf", "selected.ttf"]
        )
        _ = page.makeLayout(viewport: CGSize(width: 450, height: 100))
        try await drainImports(on: page, session: session)
        #expect(
            ResourceSelectionProtocol.requested.withLock { $0.sorted() } == [
                "extra.ttf", "selected.ttf", "wide.ttf",
            ]
        )
    }

    @Test("Preloads created by script stay in their own document")
    func fontPreloadIsolation() async throws {
        let session = moduleSession()
        let url = URL(string: "https://example.test/page")!
        let first = Page(
            html: """
                <script>
                const link = document.createElement('link');
                link.rel = 'preload';
                link.as = 'font';
                link.crossOrigin = 'anonymous';
                link.href = '/text';
                link.onload = () => document.title = 'loaded';
                document.head.append(link);
                </script>
                """,
            url: url
        )
        defer { first.close() }
        try await first.prepare(session: session)
        try await drainImports(on: first, session: session)
        #expect(first.title == "loaded")
        #expect(ModuleLoadingProtocol.referrer(of: "/text") == url.absoluteString)
        let second = Page(
            html: "<style>@font-face{font-family:A;src:url(/text)}p{font-family:A}</style><p>B</p>",
            url: url
        )
        defer { second.close() }
        try await second.prepare(session: session)
        #expect(ModuleLoadingProtocol.paths == ["/text", "/text"])
    }

    @Test(
        "CSS never consumes a credentialed or opaque preload",
        arguments: ["", "crossorigin=use-credentials"]
    )
    func fontPreloadModes(attribute: String) async throws {
        let session = moduleSession()
        let target = URL(string: "https://cdn.example.test/private")!
        await session.setDocumentCookie("key=secret; Path=/", for: target)
        let page = Page(
            html: """
                <title>pending</title>
                <link rel=preload as=font href="\(target)" \(attribute) referrerpolicy=no-referrer
                      onload="document.title='loaded'" onerror="document.title='failed'">
                <style>@font-face { font-family: Face; src:url(\(target)) } p { font-family: Face }</style>
                <p>A</p>
                """,
            url: URL(string: "https://example.test/doc")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.title == "loaded")
        #expect(page.fonts["Face"] == [Data("public".utf8)])
        let requests = ModuleLoadingProtocol.requests.withLock { $0 }
        #expect(requests.count == 2)
        let privateRead = try #require(
            requests.first { $0.value(forHTTPHeaderField: "Cookie") == "key=secret" }
        )
        #expect(privateRead.value(forHTTPHeaderField: "Referer") == nil)
        #expect(
            privateRead.value(forHTTPHeaderField: "Origin")
                == (attribute.isEmpty ? nil : "https://example.test")
        )
        let css = try #require(requests.first { $0.value(forHTTPHeaderField: "Cookie") == nil })
        #expect(css.value(forHTTPHeaderField: "Origin") == "https://example.test")
        #expect(css.value(forHTTPHeaderField: "Referer") == "https://example.test/")
    }

    @Test("Font preload failures are consumed once and reported to the link")
    func fontPreloadFailure() async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <title>initial</title>
                <link rel=preload as=font href="/text" crossorigin integrity="sha256-bad" onerror="document.title+='x'">
                <link rel=preload as=font href="https://cdn.example.test/text" crossorigin onerror="document.title+='x'">
                <meta http-equiv="content-security-policy" content="font-src 'self'">
                <link rel=preload as=font href="/move-away" crossorigin onerror="document.title+='x'">
                <link rel=preload as=font href="https://other.test/blocked" crossorigin onerror="document.title+='x'">
                <style>@font-face { font-family: Bad; src:url(/text) } p { font-family: Bad }</style>
                <p>A</p>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.title == "initialxxxx")
        #expect(page.fonts.isEmpty)
        #expect(ModuleLoadingProtocol.paths.sorted() == ["/move-away", "/text", "/text"])
    }

    @Test(
        "An external sheet supplies its final referrer and policy while the document supplies the origin",
        arguments: [
            "<link rel=stylesheet href='/start.css'><link rel=stylesheet href='/plain.css'>",
            "<style>@import '/start.css'; @import '/plain.css';</style>",
        ]
    )
    func fontSheetReferrer(sheets: String) async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                \(sheets)
                <base href="/assets/">
                <style>@font-face { font-family: Inline; src:url(local) } i { font-family: Inline }</style>
                <p>A</p><i>B</i><b>C</b>
                """,
            url: URL(string: "https://example.test/doc")!
        )
        defer { page.close() }
        try await page.prepare(session: session, referrerHeaders: ["no-referrer"])
        #expect(
            ModuleLoadingProtocol.paths.sorted() == [
                "/assets/local", "/dir/face.css", "/plain.css", "/private", "/start.css", "/text",
            ]
        )
        #expect(ModuleLoadingProtocol.referrer(of: "/private") == "https://cdn.example.test/dir/face.css")
        #expect(ModuleLoadingProtocol.referrer(of: "/assets/local") == nil)
        #expect(ModuleLoadingProtocol.referrer(of: "/text") == "https://example.test/plain.css")
        #expect(page.fonts["External"] == [Data("public".utf8)])
    }

    @Test("Preloads start before a blocking sheet, do not delay load, and cancel on close")
    func fontPreloadLifetime() async throws {
        ResourceWindowProtocol.reset()
        let configuration = URLSessionConfiguration.mocked(by: ResourceWindowProtocol.self)
        let session = BrowserSession(configuration: configuration)
        let task = Task {
            let page = Page(
                html: """
                    <link rel=preload as=font href=/held crossorigin>
                    <link rel=stylesheet href=/sheet.css>
                    <script>window.onload = () => document.title = 'loaded';</script>
                    """,
                url: URL(string: "https://example.test/doc")!
            )
            defer { page.close() }
            try await page.prepare(session: session)
            return page.title
        }
        defer { task.cancel() }
        try await ResourceWindowProtocol.waitForRequests(2)
        try #require(ResourceWindowProtocol.pending.withLock { $0.first { $0.path == "/sheet.css" } })
            .finish()
        try await ResourceWindowProtocol.waitForRequests(0)
        #expect(try await task.value == "loaded")
    }

    @Test("Layout waits for a matching in-flight preload and cancels it with preparation")
    func fontPreloadCancellation() async throws {
        ResourceWindowProtocol.reset()
        let configuration = URLSessionConfiguration.mocked(by: ResourceWindowProtocol.self)
        let session = BrowserSession(configuration: configuration)
        let task = Task {
            let page = Page(
                html: """
                    <link rel=preload as=font href=/held crossorigin>
                    <style>@font-face{font-family:Face;src:url(/held)}p{font-family:Face}</style><p>A</p>
                    """,
                url: URL(string: "https://example.test/doc")!
            )
            try await page.prepare(session: session)
        }
        defer { task.cancel() }
        try await ResourceWindowProtocol.waitForRequests(1)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        try await ResourceWindowProtocol.waitForRequests(0)
    }

    @Test("A newly discovered external stylesheet font does not delay window load")
    func externalStylesheetFontDoesNotDelayLoad() async throws {
        ResourceWindowProtocol.reset()
        let configuration = URLSessionConfiguration.mocked(by: ResourceWindowProtocol.self)
        let session = BrowserSession(configuration: configuration)
        let fontBytes = try Self.menloFontBytes()
        let loaded = Mutex(false)
        let (release, resume) = AsyncStream<Void>.makeStream()
        let task = Task {
            let page = Page(
                html: """
                    <link rel=stylesheet href=/sheet.css>
                    <script>window.onload = () => document.title = 'loaded';</script><p>A</p>
                    """,
                url: URL(string: "https://example.test/doc")!
            )
            defer { page.close() }
            try await page.prepare(session: session, viewport: .init(size: CGSize(width: 320, height: 120)))
            loaded.withLock { $0 = true }
            let titleAtLoad = page.title
            for await _ in release { break }
            var relaidOut = false
            try await drainImports(on: page, session: session) { relaidOut = relaidOut || $0.needsLayout }
            return (titleAtLoad, page.fonts["Face"], relaidOut)
        }
        defer {
            resume.finish()
            task.cancel()
        }

        try await ResourceWindowProtocol.waitForRequests(1)
        try #require(ResourceWindowProtocol.pending.withLock { $0.first { $0.path == "/sheet.css" } })
            .finish(source: "@font-face { font-family: Face; src: url(/held.ttf) } p { font-family: Face }")
        try await ResourceWindowProtocol.waitForRequests(1)
        #expect(ResourceWindowProtocol.pending.withLock { $0.first?.path } == "/held.ttf")
        try await waitUntil { loaded.withLock { $0 } }
        #expect(loaded.withLock { $0 })

        try #require(ResourceWindowProtocol.pending.withLock { $0.first { $0.path == "/held.ttf" } })
            .finish(data: fontBytes)
        resume.yield()
        let (titleAtLoad, installed, relaidOut) = try await task.value
        #expect(titleAtLoad == "loaded")
        #expect(installed?.isEmpty == false)
        #expect(relaidOut)
        try await ResourceWindowProtocol.waitForRequests(0)
    }

    @Test("An inline font first requested during asset preparation still delays window load")
    func inlineFontDelaysLoad() async throws {
        ResourceWindowProtocol.reset()
        let configuration = URLSessionConfiguration.mocked(by: ResourceWindowProtocol.self)
        let session = BrowserSession(configuration: configuration)
        let loaded = Mutex(false)
        let task = Task {
            let page = Page(
                html: """
                    <style>@font-face { font-family: Face; src: url(/held.ttf) } p { font-family: Face }</style>
                    <p>A</p>
                    """,
                url: URL(string: "https://example.test/doc")!
            )
            defer { page.close() }
            try await page.prepare(session: session, viewport: .init(size: CGSize(width: 320, height: 120)))
            loaded.withLock { $0 = true }
        }
        defer { task.cancel() }

        try await ResourceWindowProtocol.waitForRequests(1)
        try await Task.sleep(for: .milliseconds(25))
        #expect(!loaded.withLock { $0 })
        try #require(ResourceWindowProtocol.pending.withLock { $0.first { $0.path == "/held.ttf" } }).finish()
        try await task.value
        #expect(loaded.withLock { $0 })
        try await ResourceWindowProtocol.waitForRequests(0)
    }

    @Test("A prior synchronous layout keeps an external stylesheet font load-blocking")
    func synchronousLayoutKeepsExternalFontLoadBlocking() async throws {
        ResourceWindowProtocol.reset()
        let configuration = URLSessionConfiguration.mocked(by: ResourceWindowProtocol.self)
        let session = BrowserSession(configuration: configuration)
        let loaded = Mutex(false)
        let task = Task {
            let page = Page(
                html: """
                    <link rel=stylesheet href=/sheet.css>
                    <script>document.addEventListener('DOMContentLoaded', () => document.querySelector('p').offsetWidth);</script><p>A</p>
                    """,
                url: URL(string: "https://example.test/doc")!
            )
            defer { page.close() }
            try await page.prepare(session: session, viewport: .init(size: CGSize(width: 320, height: 120)))
            loaded.withLock { $0 = true }
        }
        defer { task.cancel() }

        try await ResourceWindowProtocol.waitForRequests(1)
        try #require(ResourceWindowProtocol.pending.withLock { $0.first { $0.path == "/sheet.css" } })
            .finish(source: "@font-face { font-family: Face; src: url(/held.ttf) } p { font-family: Face }")
        try await ResourceWindowProtocol.waitForRequests(1)
        try await Task.sleep(for: .milliseconds(25))
        #expect(!loaded.withLock { $0 })
        try #require(ResourceWindowProtocol.pending.withLock { $0.first { $0.path == "/held.ttf" } }).finish()
        try await task.value
        #expect(loaded.withLock { $0 })
        try await ResourceWindowProtocol.waitForRequests(0)
    }

    @Test("Only matching faces used by visible text and generated content are fetched")
    func unusedFontFacesAreNotFetched() async throws {
        ResourceSelectionProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResourceSelectionProtocol.self]
        let page = Page(
            html: """
                <style>
                @font-face { font-family: Retained; src: url(retained.ttf) }
                @font-face { font-family: Retained; src: url(wide.ttf); font-stretch: expanded }
                @font-face { font-family: Retained; src: url(narrow.ttf); font-stretch: 70% 80% }
                @font-face { font-family: Unused; src: url(unused.ttf) }
                @font-face { font-family: Shorthand; src: url(shorthand.ttf) }
                .card { font-f\\61mily: Retained }
                .card::before { content: "a"; font-width: condensed }
                .card:hover, .missing { font-family: Unused }
                .caption { font: italic 12px Shorthand }
                </style>
                <p class="card">text</p><span class="caption">title</span>
                <div style="display:none;font-family:Unused">hidden</div>
                """,
            url: URL(string: "https://resources.example.test/")!
        )
        try await page.prepare(session: BrowserSession(configuration: configuration))
        #expect(page.diagnostics.isEmpty)
        let requested = Set(ResourceSelectionProtocol.requested.withLock { $0 })
        #expect(requested == ["retained.ttf", "narrow.ttf", "shorthand.ttf"])
    }

    @Test("An undecodable object image leaves visible fallback text and loads its font")
    func objectFallbackFont() async throws {
        ResourceSelectionProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResourceSelectionProtocol.self]
        let page = Page(
            html: """
                <style>@font-face { font-family: Sample; src: url(fallback.ttf) }
                a { font-family: Sample }</style>
                <object data="data:image/png,broken"><a href="/text">Text</a></object>
                """,
            url: URL(string: "https://resources.example.test/")!
        )
        defer { page.close() }
        let viewport = CGSize(width: 200, height: 100)
        try await page.prepare(
            session: BrowserSession(configuration: configuration),
            viewport: .init(size: viewport)
        )
        #expect(ResourceSelectionProtocol.requested.withLock { $0 } == ["fallback.ttf"])
        #expect(!page.layout(viewport: viewport).links.isEmpty)
    }

    @Test("Text, style and viewport changes request missing faces once and reflow with their glyphs")
    func fontDemandFollowsRenderedText() async throws {
        ResourceSelectionProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResourceSelectionProtocol.self]
        let session = BrowserSession(configuration: configuration)
        let page = Page(
            html: """
                <style>
                @font-face { font-family: Sample; src:url(latin.ttf); unicode-range:U+41-5A }
                @font-face { font-family: Sample; src:url(greek.ttf); unicode-range:U+370-3FF }
                @font-face { font-family: Sample; src:url(slanted.ttf); font-style:italic; unicode-range:U+41-5A }
                @font-face { font-family: Sample; src:url(bold.ttf); font-weight:700; unicode-range:U+41-5A }
                p { font: 18px Sample, Times; text-transform:uppercase }
                @media (min-width:400px) { p::after { content:"D"; font: bold 18px Sample } }
                </style>
                <p id="sample">cab</p>
                """,
            url: URL(string: "https://resources.example.test/")!
        )
        defer { page.close() }
        let size = CGSize(width: 300, height: 100)
        try await page.prepare(session: session, viewport: .init(size: size))
        var layout = page.makeLayout(viewport: size)
        func requests() -> [String] { ResourceSelectionProtocol.requested.withLock { $0 } }
        #expect(requests() == ["latin.ttf"])
        for (source, expected) in [
            ("document.getElementById('sample').textContent += 'Ω'", ["latin.ttf", "greek.ttf"]),
            (
                "document.getElementById('sample').style.fontStyle = 'italic'",
                ["latin.ttf", "greek.ttf", "slanted.ttf"]
            ),
        ] {
            _ = try await page.evaluateConsole(source, in: page.console, session: session)
            _ = page.makeLayout(viewport: size)
            let invalidated = try await drainImports(on: page, session: session)
            #expect(invalidated)
            #expect(requests() == expected)
            layout = page.makeLayout(viewport: size)
            let families = layout.paint(scroll: 0).displayList.commands.compactMap { command -> String? in
                guard case .text(_, let font, _, _, _) = command else { return nil }
                return CTFontCopyFamilyName(font) as String
            }
            #expect(families == ["Arial", "Arial"])
        }
        layout.resize(to: CGSize(width: 450, height: 100))
        try await drainImports(on: page, session: session)
        #expect(requests() == ["latin.ttf", "greek.ttf", "slanted.ttf", "bold.ttf"])
        #expect(page.diagnostics.isEmpty)
    }

    @Test("Missing glyphs fall through to another file and aliases reuse the decoded font")
    func fontCoverageAndReuse() async throws {
        ResourceSelectionProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResourceSelectionProtocol.self]
        let session = BrowserSession(configuration: configuration)
        let page = Page(
            html: """
                <style>
                @font-face { font-family: First; src: url(symbols.ttf); unicode-range: U+41 }
                @font-face { font-family: Second; src: url(fallback.ttf) }
                @font-face { font-family: Alternate; src: url(./fallback.ttf) }
                p { font-family: First, Second, Times }
                @media (min-width:400px) { p { font-family: Alternate, Times } }
                </style><p>A</p>
                """,
            url: URL(string: "https://resources.example.test/")!
        )
        defer { page.close() }
        let size = CGSize(width: 300, height: 100)
        try await page.prepare(session: session, scripting: false, viewport: .init(size: size))
        let layout = page.makeLayout(viewport: size)
        for width in [300, 500] {
            layout.resize(to: CGSize(width: width, height: 100))
            #expect(
                layout.paint(scroll: 0).displayList.commands.contains { command in
                    guard case .text("A", let font, _, _, _) = command else { return false }
                    return CTFontCopyFamilyName(font) as String == "Arial"
                }
            )
        }
        try await drainImports(on: page, session: session)
        #expect(ResourceSelectionProtocol.requested.withLock { $0 } == ["symbols.ttf", "fallback.ttf"])
    }

    @Test("Late font requests respect CSP and are cancelled on close", arguments: [false, true])
    func lateFontLifetime(blocked: Bool) async throws {
        ResourceWindowProtocol.reset()
        let configuration = URLSessionConfiguration.mocked(by: ResourceWindowProtocol.self)
        let session = BrowserSession(configuration: configuration)
        let page = Page(
            html: """
                <style>
                @media (min-width: 400px) {
                    @font-face { font-family: Sample; src: url(font.ttf) }
                }
                p { font-family: Sample, Times }
                </style><p>text</p>
                """,
            url: URL(string: "https://resources.example.test/")!
        )
        let size = CGSize(width: 300, height: 100)
        try await page.prepare(
            session: session,
            scripting: false,
            viewport: .init(size: size),
            policyHeaders: [blocked ? "font-src 'none'" : "font-src 'self'"]
        )
        let layout = page.makeLayout(viewport: size)
        layout.resize(to: CGSize(width: 500, height: 100))
        if blocked {
            try await drainImports(on: page, session: session)
            #expect(page.diagnostics.contains(.resourceLoadFailure))
        } else {
            try await ResourceWindowProtocol.waitForRequests(1)
        }
        page.close()
        try await ResourceWindowProtocol.waitForRequests(0)
        #expect(page.nextTaskDeadline == nil)
    }

    @Test("Each free slot admits a request even while earlier ones are pending", arguments: [false, true])
    func rollingRequests(cancel: Bool) async throws {
        let configuration = URLSessionConfiguration.mocked(by: ResourceWindowProtocol.self)
        let slots = 2
        configuration.httpMaximumConnectionsPerHost = slots
        let session = BrowserSession(configuration: configuration)
        let task = Task {
            let links = (0...slots).map { "<link rel=stylesheet href='/style-\($0).css'>" }.joined()
            let page = Page(html: links, url: URL(string: "https://resources.example.test/")!)
            try await page.prepare(session: session)
            return page.diagnostics
        }
        defer { task.cancel() }

        // Hold the configured window open. Releasing one request must immediately admit the last.
        try await ResourceWindowProtocol.waitForRequests(slots)
        try #require(ResourceWindowProtocol.pending.withLock { $0.popLast() }).finish()
        try await ResourceWindowProtocol.waitForRequests(slots)
        if cancel {
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
        } else {
            for request in ResourceWindowProtocol.pending.withLock({ $0 }) { request.finish() }
            let diagnostics = try await task.value
            #expect(diagnostics.isEmpty)
        }
    }

    @Test("Deferred scripts prefetch concurrently within the connection budget and run in document order")
    func deferredScriptsPrefetchConcurrentlyInDocumentOrder() async throws {
        ResourceWindowProtocol.reset()
        let configuration = URLSessionConfiguration.mocked(by: ResourceWindowProtocol.self)
        let slots = 2
        configuration.httpMaximumConnectionsPerHost = slots
        let session = BrowserSession(configuration: configuration)
        let task = Task {
            let page = Page(
                html: """
                    <title></title>
                    <script defer id=a src="/a.js"></script>
                    <script defer id=b src="/b.js"></script>
                    <script defer id=c src="/c.js"></script>
                    """,
                url: URL(string: "https://resources.example.test/")!
            )
            defer { page.close() }
            try await page.prepare(session: session)
            return (page.title, page.diagnostics)
        }
        defer { task.cancel() }

        // Both a.js and b.js must be in flight concurrently, bounded by slots == 2.
        try await ResourceWindowProtocol.waitForRequests(slots)
        let firstBatch = ResourceWindowProtocol.pending.withLock { $0 }
        #expect(Set(firstBatch.map(\.path)) == ["/a.js", "/b.js"])
        // Finish b.js before a.js to prove execution order still follows document order.
        try #require(firstBatch.first { $0.path == "/b.js" }).finish()
        try await ResourceWindowProtocol.waitForRequests(slots)
        let secondBatch = ResourceWindowProtocol.pending.withLock { $0 }
        #expect(Set(secondBatch.map(\.path)) == ["/a.js", "/c.js"])
        for request in secondBatch.reversed() { request.finish() }

        let (title, diagnostics) = try await task.value
        #expect(title == "abc")
        #expect(diagnostics.isEmpty)
    }

    @Test("Initial asset loading fetches fonts concurrently with images")
    func fontsLoadConcurrentlyWithImages() async throws {
        ResourceWindowProtocol.reset()
        let configuration = URLSessionConfiguration.mocked(by: ResourceWindowProtocol.self)
        configuration.httpMaximumConnectionsPerHost = 4
        let session = BrowserSession(configuration: configuration)
        let task = Task {
            let page = Page(
                html: """
                    <style>
                    @font-face { font-family: Custom; src: url(/custom.ttf); }
                    p { font-family: Custom; }
                    </style>
                    <img src="/photo.svg">
                    <p>Hello</p>
                    """,
                url: URL(string: "https://resources.example.test/")!
            )
            defer { page.close() }
            try await page.prepare(session: session)
            return page.diagnostics
        }
        defer { task.cancel() }

        // Both the image and the font must be requested simultaneously without waiting for image decode.
        try await ResourceWindowProtocol.waitForRequests(2)
        let inFlight = ResourceWindowProtocol.pending.withLock { $0 }
        #expect(Set(inFlight.map(\.path)) == ["/photo.svg", "/custom.ttf"])
        for request in inFlight { request.finish() }

        _ = try await task.value
    }

    @Test func blobURLsLoadImagesStylesheetsAndScriptsWithCSPAndRevocation() async throws {
        let session = BrowserSession()
        let allowed = Page(
            html: """
                <div id=box></div><script>
                  const svg = '<svg xmlns="http://www.w3.org/2000/svg" width="6" height="4"><rect width="6" height="4" fill="#00ff00"/></svg>';
                  const imgURL = URL.createObjectURL(new Blob([svg], { type: 'image/svg+xml' }));
                  const img = new Image();
                  img.onload = () => {
                    document.title += `img:${img.naturalWidth}x${img.naturalHeight}|`;
                    URL.revokeObjectURL(imgURL);
                    const revoked = new Image();
                    revoked.onload = () => { document.title += 'revoked:ok|'; };
                    revoked.onerror = () => { document.title += 'revoked:err|'; };
                    revoked.src = imgURL;
                  };
                  img.onerror = () => { document.title += 'img:err|'; };
                  img.src = imgURL;

                  const cssURL = URL.createObjectURL(new Blob(['#box { width: 42px; }'], { type: 'text/css' }));
                  const link = document.createElement('link');
                  link.rel = 'stylesheet';
                  link.href = cssURL;
                  link.onload = () => {
                    document.title += 'css:' + getComputedStyle(document.getElementById('box')).width + '|';
                  };
                  document.head.append(link);

                  const jsURL = URL.createObjectURL(new Blob(['document.title += "js:ok|";'], { type: 'text/javascript' }));
                  const script = document.createElement('script');
                  script.src = jsURL;
                  document.head.append(script);
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await allowed.prepare(
            session: session,
            policyHeaders: ["img-src blob:; style-src blob:; script-src 'unsafe-inline' blob:"]
        )
        try await drainImports(on: allowed, session: session)
        #expect(allowed.title.contains("img:6x4|"))
        #expect(allowed.title.contains("revoked:err|"))
        #expect(allowed.title.contains("css:42px|"))
        #expect(allowed.title.contains("js:ok|"))

        let blocked = Page(
            html: """
                <script>
                  const svg = '<svg xmlns="http://www.w3.org/2000/svg" width="2" height="2"></svg>';
                  const img = new Image();
                  img.onload = () => { document.title = 'loaded'; };
                  img.onerror = () => { document.title = 'blocked'; };
                  img.src = URL.createObjectURL(new Blob([svg], { type: 'image/svg+xml' }));
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await blocked.prepare(session: session, policyHeaders: ["img-src 'none'"])
        try await drainImports(on: blocked, session: session)
        #expect(blocked.title == "blocked")
    }

    @Test func imageDecodeHandlesDataBlobAndFailureCases() async throws {
        let session = BrowserSession()
        // Minimal valid 1x1 transparent PNG.
        let png =
            "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="
        let page = Page(
            html: """
                <title></title><script>
                  const out = [];
                  out.push('len:' + HTMLImageElement.prototype.decode.length);

                  const jobs = [];
                  const checkReject = (label, promise, expectedName, isDOMException = true) => {
                    jobs.push(
                      promise.then(
                        () => out.push(label + ':unexpected-resolve'),
                        (err) => {
                          const ok = err && err.name === expectedName &&
                            (!isDOMException || err instanceof DOMException);
                          out.push(label + ':' + (ok ? expectedName : 'wrong:' + (err && err.name)));
                        }
                      )
                    );
                  };

                  // Invalid receivers reject asynchronously with TypeError without throwing synchronously.
                  checkReject('bad-obj', HTMLImageElement.prototype.decode.call({}), 'TypeError', false);
                  checkReject('bad-el', HTMLImageElement.prototype.decode.call(document.createElement('div')), 'TypeError', false);

                  // Missing and empty src reject with EncodingError.
                  checkReject('no-src', new Image().decode(), 'EncodingError');
                  const emptyImg = new Image();
                  emptyImg.src = '';
                  checkReject('empty-src', emptyImg.decode(), 'EncodingError');

                  // Inert document image rejects with EncodingError.
                  const inertImg = document.implementation.createHTMLDocument('inert').createElement('img');
                  inertImg.src = '\(png)';
                  checkReject('inert', inertImg.decode(), 'EncodingError');

                  // Corrupt bytes reject with EncodingError, including repeated decode() after failure.
                  const badPng = new Image();
                  badPng.src = 'data:image/png;base64,AAAA';
                  jobs.push(
                    badPng.decode().then(
                      () => out.push('bad-png:unexpected'),
                      (e1) => badPng.decode().then(
                        () => out.push('bad-png2:unexpected'),
                        (e2) => out.push('bad-png:' + (e1 instanceof DOMException && e1.name === 'EncodingError' && e2.name === 'EncodingError'))
                      )
                    )
                  );

                  const badSvg = new Image();
                  badSvg.src = 'data:image/svg+xml,not-valid-svg';
                  checkReject('bad-svg', badSvg.decode(), 'EncodingError');
                  const root = 'data:image/svg+xml,<svg xmlns="http://www.w3.org/2000/svg" width="8" height="9"';
                  const openSvg = new Image();
                  openSvg.src = root + '><rect/>';
                  checkReject('open-svg', openSvg.decode(), 'EncodingError');
                  const emptySvg = new Image();
                  emptySvg.src = root + '/>';
                  jobs.push(emptySvg.decode().then(() => out.push('empty-svg:' + emptySvg.naturalWidth)));

                  // data:image/svg+xml (raw markup and percent-encoded with spaces) and data:image/png;base64.
                  const svgRaw = new Image();
                  svgRaw.src = 'data:image/svg+xml,<svg xmlns="http://www.w3.org/2000/svg" width="5" height="3"><rect width="5" height="3" fill="red"/></svg>';
                  jobs.push(
                    svgRaw.decode().then((v) => {
                      out.push('svg-raw:' + (v === undefined) + ':' + svgRaw.naturalWidth + 'x' + svgRaw.naturalHeight);
                      return svgRaw.decode().then((v2) => out.push('svg-raw-again:' + (v2 === undefined)));
                    })
                  );

                  const svgEsc = new Image();
                  svgEsc.src = "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='7' height='2'%3E%3C/svg%3E";
                  jobs.push(
                    svgEsc.decode().then((v) => {
                      out.push('svg-esc:' + (v === undefined) + ':' + svgEsc.naturalWidth + 'x' + svgEsc.naturalHeight);
                    })
                  );

                  const pngImg = new Image();
                  pngImg.src = '\(png)';
                  jobs.push(
                    pngImg.decode().then((v) => {
                      out.push('png:' + (v === undefined) + ':' + pngImg.naturalWidth + 'x' + pngImg.naturalHeight);
                    })
                  );

                  // blob: URL resolves while valid and rejects after revocation.
                  const blobURL = URL.createObjectURL(
                    new Blob(['<svg xmlns="http://www.w3.org/2000/svg" width="6" height="4"></svg>'], { type: 'image/svg+xml' })
                  );
                  const blobImg = new Image();
                  blobImg.src = blobURL;
                  jobs.push(
                    blobImg.decode().then((v) => {
                      out.push('blob:' + (v === undefined) + ':' + blobImg.naturalWidth + 'x' + blobImg.naturalHeight);
                      URL.revokeObjectURL(blobURL);
                      const revoked = new Image();
                      revoked.src = blobURL;
                      return revoked.decode().then(
                        () => out.push('blob-revoked:unexpected'),
                        (e) => out.push('blob-revoked:' + (e instanceof DOMException && e.name === 'EncodingError'))
                      );
                    })
                  );

                  Promise.all(jobs).then(() => { document.title = out.sort().join('|'); });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        let parts = Set(page.title.split(separator: "|").map(String.init))
        #expect(parts.contains("len:0"))
        #expect(parts.contains("bad-obj:TypeError"))
        #expect(parts.contains("bad-el:TypeError"))
        #expect(parts.contains("no-src:EncodingError"))
        #expect(parts.contains("empty-src:EncodingError"))
        #expect(parts.contains("inert:EncodingError"))
        #expect(parts.contains("bad-png:true"))
        #expect(parts.contains("bad-svg:EncodingError"))
        #expect(parts.contains("open-svg:EncodingError"))
        #expect(parts.contains("empty-svg:8"))
        #expect(parts.contains("svg-raw:true:5x3"))
        #expect(parts.contains("svg-raw-again:true"))
        #expect(parts.contains("svg-esc:true:7x2"))
        #expect(parts.contains("png:true:1x1"))
        #expect(parts.contains("blob:true:6x4"))
        #expect(parts.contains("blob-revoked:true"))
        #expect(page.diagnostics == [.resourceLoadFailure])
        page.close()
    }

    @Test func imageDecodeHandlesInFlightNetworkConcurrencyAndSourceMutation() async throws {
        ResourceWindowProtocol.reset()
        defer { ResourceWindowProtocol.reset() }
        let configuration = URLSessionConfiguration.mocked(by: ResourceWindowProtocol.self)
        let session = BrowserSession(configuration: configuration)

        let page = Page(
            html: """
                <title></title>
                <img id="markup" src="/markup.svg">
                <script>
                  const out = [];
                  const jobs = [];
                  const markup = document.getElementById('markup');
                  // Decode called on a markup <img> before load completes, then again after load completes.
                  jobs.push(
                    markup.decode().then((v1) => {
                      out.push('markup-before:' + (v1 === undefined) + ':' + markup.complete + ':' + markup.naturalWidth);
                      return markup.decode().then((v2) => out.push('markup-after:' + (v2 === undefined)));
                    })
                  );

                  // Multiple concurrent decode() calls on one in-flight detached image.
                  const multi = new Image();
                  multi.src = '/multi.svg';
                  jobs.push(
                    Promise.all([multi.decode(), multi.decode()]).then(([a, b]) => {
                      out.push('multi:' + (a === undefined && b === undefined) + ':' + multi.naturalWidth);
                    })
                  );

                  // Same-turn src mutation before fetch starts rejects the earlier decode() and resolves the later one.
                  const swap = new Image();
                  swap.src = '/swap-a.svg';
                  const swapOld = swap.decode();
                  swap.src = '/swap-b.svg';
                  const swapNew = swap.decode();
                  jobs.push(
                    swapOld.then(
                      () => out.push('swap-old:unexpected'),
                      (e) => out.push('swap-old:' + (e instanceof DOMException && e.name === 'EncodingError'))
                    )
                  );
                  jobs.push(
                    swapNew.then((v) => out.push('swap-new:' + (v === undefined) + ':' + swap.naturalWidth))
                  );

                  // Corrupt network image rejects decode() with EncodingError.
                  const broken = new Image();
                  broken.src = '/broken.svg';
                  jobs.push(
                    broken.decode().then(
                      () => out.push('broken:unexpected'),
                      (e) => out.push('broken:' + (e instanceof DOMException && e.name === 'EncodingError'))
                    )
                  );

                  // Unreferenced detached image with pending decode survives cycle collection.
                  (() => {
                    const ephemeral = new Image();
                    ephemeral.src = '/ephemeral.svg';
                    jobs.push(
                      ephemeral.decode().then((v) => {
                        out.push('ephemeral:' + (v === undefined) + ':' + ephemeral.naturalWidth);
                      })
                    );
                  })();

                  // In-flight network image mutated mid-decode (triggered once /multi.svg finishes).
                  const mid = new Image();
                  mid.src = '/mid-a.svg';
                  const midOld1 = mid.decode();
                  const midOld2 = mid.decode();
                  jobs.push(
                    midOld1.then(
                      () => out.push('mid-old1:unexpected'),
                      (e) => out.push('mid-old1:' + (e instanceof DOMException && e.name === 'EncodingError'))
                    ),
                    midOld2.then(
                      () => out.push('mid-old2:unexpected'),
                      (e) => out.push('mid-old2:' + (e instanceof DOMException && e.name === 'EncodingError'))
                    )
                  );
                  let resolveMidDone;
                  jobs.push(new Promise((r) => { resolveMidDone = r; }));
                  multi.addEventListener('load', () => {
                    mid.src = '/mid-b.svg';
                    mid.decode().then((v) => {
                      out.push('mid-new:' + (v === undefined) + ':' + mid.naturalWidth);
                      resolveMidDone();
                    });
                  });

                  Promise.all(jobs).then(() => { document.title = out.sort().join('|'); });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )

        let markupResponder = Task {
            try await ResourceWindowProtocol.waitForRequests(1)
            let markupReq = try #require(
                ResourceWindowProtocol.pending.withLock { $0.first { $0.path == "/markup.svg" } }
            )
            markupReq.finish(source: "<svg xmlns='http://www.w3.org/2000/svg' width='9' height='3'></svg>")
        }
        defer { markupResponder.cancel() }
        try await page.prepare(session: session)
        try await markupResponder.value

        // Wait for the five detached images to be in flight, then run cycle collection while pending.
        try await ResourceWindowProtocol.waitForRequests(5)
        _ = page.scripts?.context.collectCycles()
        let pendingFirst = ResourceWindowProtocol.pending.withLock { $0 }
        #expect(
            Set(pendingFirst.map(\.path))
                == ["/multi.svg", "/swap-b.svg", "/broken.svg", "/ephemeral.svg", "/mid-a.svg"]
        )

        let responder = Task {
            for req in pendingFirst {
                switch req.path {
                case "/multi.svg":
                    req.finish(source: "<svg xmlns='http://www.w3.org/2000/svg' width='8' height='4'></svg>")
                case "/swap-b.svg":
                    req.finish(source: "<svg xmlns='http://www.w3.org/2000/svg' width='11' height='2'></svg>")
                case "/broken.svg":
                    req.finish(source: "corrupt bytes")
                case "/ephemeral.svg":
                    req.finish(source: "<svg xmlns='http://www.w3.org/2000/svg' width='13' height='6'></svg>")
                default:
                    // Leave /mid-a.svg open until /multi.svg's load handler mutates mid.src to /mid-b.svg.
                    break
                }
            }

            // Wait until /mid-b.svg is requested (confirming /mid-a.svg was mutated mid-flight).
            var midB: ResourceWindowProtocol.Request?
            try await waitUntil {
                midB = ResourceWindowProtocol.pending.withLock { $0.first { $0.path == "/mid-b.svg" } }
                return midB != nil
            }
            try #require(midB != nil, "Expected /mid-b.svg request after mutating src mid-decode")
            midB?.finish(source: "<svg xmlns='http://www.w3.org/2000/svg' width='12' height='5'></svg>")
        }
        defer { responder.cancel() }

        try await drainImports(on: page, session: session)
        try await responder.value

        let parts = Set(page.title.split(separator: "|").map(String.init))
        #expect(parts.contains("markup-before:true:true:9"))
        #expect(parts.contains("markup-after:true"))
        #expect(parts.contains("multi:true:8"))
        #expect(parts.contains("swap-old:true"))
        #expect(parts.contains("swap-new:true:11"))
        #expect(parts.contains("broken:true"))
        #expect(parts.contains("ephemeral:true:13"))
        #expect(parts.contains("mid-old1:true"))
        #expect(parts.contains("mid-old2:true"))
        #expect(parts.contains("mid-new:true:12"))
        _ = page.scripts?.context.collectCycles()
        page.close()

        // Closing a page with an in-flight decode cancels cleanly without hanging.
        let closing = Page(
            html: """
                <script>
                  const img = new Image();
                  img.src = '/never-arrives.svg';
                  img.decode().then(() => { document.title = 'done'; }, () => { document.title = 'err'; });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await closing.prepare(session: session)
        try await ResourceWindowProtocol.waitForRequests(1)
        closing.close()
    }

    @Test(
        "Ready async scripts can run before deferred scripts while load waits for the rest",
        arguments: ["", "type=module"]
    )
    func parserAsyncScriptsDoNotBlockDOMContentLoaded(attributes: String) async throws {
        ResourceWindowProtocol.reset()
        let configuration = URLSessionConfiguration.mocked(by: ResourceWindowProtocol.self)
        configuration.httpMaximumConnectionsPerHost = 3
        let session = BrowserSession(configuration: configuration)
        let url = URL(string: "https://example.test/")!
        let domReady = Mutex(false)
        let task = Task {
            let page = Page(
                html: """
                    <title></title>
                    <script>
                      document.addEventListener('DOMContentLoaded', () => document.title += 'D');
                      window.addEventListener('load', () => document.title += 'L');
                    </script>
                    <script async src="/slow.js" onload="document.title += 's'"></script>
                    <script async \(attributes) src="/fast.js" onload="document.title += 'f'"></script>
                    <script defer src="/deferred.js" onload="document.title += 'a'"></script>
                    """,
                url: url
            )
            defer { page.close() }
            try await page.prepare(
                session: session,
                progress: { progress in
                    if progress == .domReady { domReady.withLock { $0 = true } }
                }
            )
            return page.title
        }
        defer { task.cancel() }
        try await ResourceWindowProtocol.waitForRequests(3)
        let requests = ResourceWindowProtocol.pending.withLock { $0 }
        try #require(requests.first { $0.path == "/fast.js" })
            .finish(source: "document.title += 'F'; document.cookie = 'phase=ready'")
        let deadline = ContinuousClock.now + eventWaitLimit
        while await session.documentCookie(for: url) != "phase=ready", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(await session.documentCookie(for: url) == "phase=ready")
        try #require(requests.first { $0.path == "/deferred.js" }).finish(source: "document.title += 'A'")
        try await waitUntil { domReady.withLock { $0 } }
        try #require(domReady.withLock { $0 })
        try #require(requests.first { $0.path == "/slow.js" }).finish(source: "document.title += 'S'")
        #expect(try await task.value == "FfAaDSsL")
    }

    @Test("An async module with a pending import leaves deferred scripts free to run")
    func parserAsyncModuleWaitsForImports() async throws {
        ResourceWindowProtocol.reset()
        let session = BrowserSession(configuration: .mocked(by: ResourceWindowProtocol.self))
        let task = Task {
            let page = Page(
                html: """
                    <title></title>
                    <script>document.addEventListener('DOMContentLoaded', () => document.title += 'D')</script>
                    <script type=module async>import '/held.js'; document.title += 'M'</script>
                    <script defer src="/deferred.js"></script>
                    """,
                url: URL(string: "https://example.test/")!
            )
            defer { page.close() }
            try await page.prepare(session: session)
            return page.title
        }
        defer { task.cancel() }
        func finish(_ path: String, _ letter: String) async throws {
            try await waitUntil {
                ResourceWindowProtocol.pending.withLock { $0.contains { $0.path == path } }
            }
            try #require(ResourceWindowProtocol.pending.withLock { $0.first { $0.path == path } })
                .finish(source: "document.title += '\(letter)'")
        }
        try await finish("/deferred.js", "A")
        try await finish("/held.js", "I")
        #expect(try await task.value == "ADIM")
    }

    @Test("Cancelling a deferred wait releases both async and deferred downloads")
    func cancelParserScriptDownloads() async throws {
        ResourceWindowProtocol.reset()
        let configuration = URLSessionConfiguration.mocked(by: ResourceWindowProtocol.self)
        let session = BrowserSession(configuration: configuration)
        let task = Task {
            let page = Page(
                html: "<script async src='/async.js'></script><script defer src='/defer.js'></script>",
                url: URL(string: "https://example.test/")!
            )
            defer { page.close() }
            try await page.prepare(session: session)
        }
        defer { task.cancel() }
        try await ResourceWindowProtocol.waitForRequests(2)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        try await ResourceWindowProtocol.waitForRequests(0)
    }

    @Test("Speculatively preparsed modules honor document import maps and report syntax errors")
    func preparsedModulesHonorLateImportMapsAndSyntaxErrors() async throws {
        let session = moduleSession()
        let page = Page(
            html: """
                <link rel="stylesheet" href="/style.css">
                <script type="importmap">{"imports":{"mapped":"/shared.js"}}</script>
                <script type="module" src="/invalid.js"></script>
                <script type="module">
                  import { shared } from 'mapped';
                  document.title = 'ok:' + shared;
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.title == "ok:shared")
        #expect(page.diagnostics.contains(.scriptSyntaxFailure))
    }
}

private final class ResourceSelectionProtocol: URLProtocol, @unchecked Sendable {
    static let requested = Mutex<[String]>([])

    static func reset() { requested.withLock { $0.removeAll() } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.requested.withLock { $0.append(request.url?.lastPathComponent ?? "") }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "font/ttf"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let bytes: Data
        let face = request.url?.lastPathComponent == "symbols.ttf" ? "ZapfDingbatsITC" : "Arial"
        if request.url?.pathExtension == "ttf",
            let url = CTFontCopyAttribute(
                CTFontCreateWithName(face as CFString, 16, nil),
                kCTFontURLAttribute
            ) as? URL,
            let font = try? Data(contentsOf: url)
        {
            bytes = font
        } else {
            bytes = Data([0, 1, 2, 3])
        }
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class ModuleLoadingProtocol: URLProtocol, @unchecked Sendable {
    static let requests = Mutex<[URLRequest]>([])
    static var cachePolicy: URLRequest.CachePolicy? { requests.withLock { $0.last?.cachePolicy } }
    static var paths: [String] { requests.withLock { $0.compactMap { $0.url?.path } } }
    static var userAgents: [String?] {
        requests.withLock { $0.map { $0.value(forHTTPHeaderField: "User-Agent") } }
    }

    static func referrer(of path: String) -> String? {
        requests.withLock { $0.first { $0.url?.path == path }?.value(forHTTPHeaderField: "Referer") }
    }

    static func reset() { requests.withLock { $0.removeAll() } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.requests.withLock { $0.append(request) }
        if url.path == "/timeout" {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let result: (status: Int, headers: [String: String], source: String) =
            switch url.path {
            case "/probe": (200, ["Content-Type": "text/plain"], "")
            case "/document":
                (
                    200, ["Content-Type": "text/html", "Content-Security-Policy": "connect-src 'self'"],
                    """
                    <link rel=stylesheet href="/style"><img src="/image"><script src="/script"></script>
                    """
                )
            case "/style": (200, ["Content-Type": "text/css"], "body{color:blue}")
            case "/start.css": (302, ["Location": "https://cdn.example.test/dir/face.css"], "")
            case "/plain.css":
                (
                    200, ["Content-Type": "text/css"],
                    "@font-face { font-family: Plain; src:url(text) } b { font-family: Plain }"
                )
            case "/dir/face.css":
                (
                    200, ["Content-Type": "text/css", "Referrer-Policy": "unsafe-url"],
                    "@font-face { font-family: External; src:url(../private) } p { font-family: External }"
                )
            case "/private":
                (
                    200,
                    [
                        "Access-Control-Allow-Origin": "https://example.test",
                        "Access-Control-Allow-Credentials": "true",
                    ],
                    request.value(forHTTPHeaderField: "Cookie") == nil ? "public" : "private"
                )
            case "/assets/local": (200, [:], "local")
            case "/image": (200, ["Content-Type": "image/png"], "image")
            case "/active.js": (200, ["Content-Type": "text/javascript"], "document.title += '!'")
            case "/script":
                (
                    200, ["Content-Type": "text/javascript"],
                    """
                    fetch('/text');
                    fetch('/missing', {method: 'post'});
                    fetch('https://other.test/blocked').catch(()=>{});
                    """
                )
            case "/move-away": (307, ["Location": "https://other.test/blocked"], "")
            case "/text": (200, ["Content-Type": "text/plain"], "hello")
            case "/entry.js": (302, ["Location": "/rewritten/main.js"], "")
            case "/rewritten/main.js":
                (
                    200,
                    ["Content-Type": "text/javascript"],
                    "import './child.js'; import { child } from './child.js'; import { shared } from '../shared.js'; document.title += child + '/' + shared"
                )
            case "/rewritten/child.js":
                (
                    200,
                    ["Content-Type": "text/javascript"],
                    "import '../entry.js'; import '../shared.js'; export const child = 'child'"
                )
            case "/data": (200, ["Content-Type": "Application/Example+JSON; charset=utf-8"], #"{"count":2}"#)
            case "/empty": (200, ["Content-Type": "text/json"], "null")
            case "/invalid": (200, ["Content-Type": "application/json"], "document.title = 'executed'")
            case "/shared.js": (200, ["Content-Type": "text/javascript"], "export const shared = 'shared'")
            case "/redirect.js": (302, ["Location": "/dir/script.js"], "")
            case "/dir/script.js":
                (200, ["Content-Type": "text/javascript"], "setTimeout(() => import('./cookie.js'), 0)")
            case "/dir/cookie.js":
                (200, ["Content-Type": "text/javascript"], "document.title = document.cookie")
            case "/middle.js":
                (
                    200, ["Content-Type": "text/javascript", "Referrer-Policy": "no-referrer"],
                    "export { leaf } from './leaf.js'"
                )
            case "/leaf.js":
                (
                    200, ["Content-Type": "text/javascript"],
                    "import * as leaf from './shared.js'; export { leaf }"
                )
            case "/logs.js":
                (
                    200, ["Content-Type": "text/javascript"],
                    "log('run'); Promise.resolve().then(() => log('settled'))"
                )
            case "/invalid.js": (200, ["Content-Type": "text/javascript"], "let = ;")
            case "/bare.js": (200, ["Content-Type": "text/javascript"], "import 'x'")
            case "/throw.js": (200, ["Content-Type": "text/javascript"], "throw { name: 'custom' }")
            case "/wildcard.js":
                (200, ["Content-Type": "text/javascript", "Access-Control-Allow-Origin": "*"], "")
            case "/not-script.js": (200, ["Content-Type": "text/plain"], "export const value = 1")
            case "/fails.js":
                (
                    200,
                    ["Content-Type": "text/javascript"],
                    "import './missing.js'; document.title = 'unreachable'"
                )
            default: (404, [:], "")
            }
        let response = HTTPURLResponse(
            url: url,
            statusCode: result.status,
            httpVersion: nil,
            headerFields: result.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(result.source.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class ResourceWindowProtocol: URLProtocol, @unchecked Sendable {
    struct Request: Sendable {
        let id: ObjectIdentifier
        let path: String
        let complete: @Sendable (String?, Data?) -> Void

        func finish(source: String? = nil) { complete(source, nil) }
        func finish(data: Data) { complete(nil, data) }
    }
    static let pending = Mutex<[Request]>([])

    static func reset() { pending.withLock { $0.removeAll() } }

    static func waitForRequests(_ count: Int) async throws {
        try await waitUntil { pending.withLock { $0.count } == count }
        try #require(pending.withLock { $0.count } == count)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if request.url?.path == "/with-frame" {
            respond("text/html", source: "<iframe src='/child'></iframe>")
            return
        }
        if request.url?.path == "/child" {
            respond(
                "text/html",
                source: """
                    <script>
                    const script = document.createElement('script');
                    script.src = '/held.js';
                    script.onload = () => {
                      const frame = document.createElement('iframe');
                      frame.srcdoc = '<p>nested</p>';
                      frame.addEventListener('load', () => document.cookie = 'phase=nested');
                      document.body.append(frame);
                    };
                    document.head.append(script);
                    setTimeout(() => document.cookie = 'phase=timer', 0);
                    window.onload = () => {
                      if (document.cookie === 'phase=nested') document.cookie = 'phase=loaded';
                    };
                    </script>
                    """
            )
            return
        }
        let request = Request(id: ObjectIdentifier(self), path: request.url?.path ?? "") {
            [weak self] source, data in
            self?.finish(source: source, data: data)
        }
        Self.pending.withLock { $0.append(request) }
    }

    override func stopLoading() {
        let id = ObjectIdentifier(self)
        Self.pending.withLock { $0.removeAll { $0.id == id } }
    }

    func finish(source: String?, data: Data? = nil) {
        stopLoading()
        switch request.url?.pathExtension {
        case "js":
            respond(
                "text/javascript",
                source: source ?? "document.title += document.currentScript.id"
            )
        case "svg":
            respond(
                "image/svg+xml",
                source: source ?? "<svg xmlns='http://www.w3.org/2000/svg' width='4' height='4'></svg>"
            )
        case "ttf":
            respond("font/ttf", data: data ?? Data((source ?? "").utf8))
        default:
            respond("text/css", source: source ?? "body {}")
        }
    }

    private func respond(_ mime: String, source: String) {
        respond(mime, data: Data(source.utf8))
    }

    private func respond(_ mime: String, data: Data) {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": mime]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class DynamicCSSImageProtocol: URLProtocol, @unchecked Sendable {
    static let requested = Mutex<[String]>([])
    static var paths: [String] { requested.withLock { $0 } }

    static func reset() { requested.withLock { $0.removeAll() } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.requested.withLock { $0.append(url.path) }
        let (status, mime, body): (Int, String, String) =
            switch url.path {
            case "/styles/theme.css":
                (
                    200, "text/css",
                    ".themed::after { content: ''; background-image: url(../assets/sheet-bg.svg); }"
                )
            case "/missing.svg":
                (404, "text/plain", "not found")
            default:
                (
                    200,
                    "image/svg+xml",
                    "<svg xmlns='http://www.w3.org/2000/svg' width='12' height='12'><rect width='12' height='12' fill='#0a0'/></svg>"
                )
            }
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: nil,
            headerFields: ["Content-Type": mime]
        )!
        let reply: @Sendable () -> Void = { [self] in
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        if url.path.hasPrefix("/delayed-") {
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(50), execute: reply)
        } else {
            reply()
        }
    }
}

/// How long a test waits for an event before it counts as lost. Tests continue
/// as soon as the event arrives, so only a hang reaches the limit. It is this
/// long because a busy Mac can hold back a thread for several seconds.
let eventWaitLimit = Duration.seconds(60)

extension URLSessionConfiguration {
    /// Sends requests to a mock transport and lets them outlast `eventWaitLimit`.
    /// The default timeout is just as long and also stops the request, which a
    /// test that waits for a cancellation could mistake for one.
    static func mocked(by transport: URLProtocol.Type) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [transport]
        configuration.timeoutIntervalForRequest = 600
        return configuration
    }
}

/// Polls for state that has no wake-up to observe, such as a request reaching
/// a mock transport. The caller checks the state afterwards.
func waitUntil(_ condition: () throws -> Bool) async throws {
    let limit = ContinuousClock.now + eventWaitLimit
    while try !condition(), .now < limit { try await Task.sleep(for: .milliseconds(1)) }
}

/// Runs page tasks until `isDone`, by default until script replaces the title
/// "pending". It sleeps until the page wakes it, so a missed wake-up fails the
/// test. `drainImports` stops once no task is due and nothing is being fetched,
/// so it does not wait for a peer connection, whose events come from a
/// background task.
func waitForResult(
    on page: Page,
    session: BrowserSession,
    until isDone: (Page) throws -> Bool = { $0.title != "pending" }
) async throws {
    let limit = ContinuousClock.now + eventWaitLimit
    let (signals, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    defer { wake.finish() }
    var iterator = signals.makeAsyncIterator()

    while try !isDone(page), .now < limit {
        let (nextDeadline, _) = page.observeTasks(wake)
        if let nextDeadline, nextDeadline <= .now {
            // Nothing runs while a test holds the page's own clock back.
            if try await page.runDueTask(session: session) == nil {
                try await Task.sleep(for: .milliseconds(1))
            }
            continue
        }
        let target = min(nextDeadline ?? limit, limit)
        let alarm = Task {
            // A canceled alarm must not wake the next iteration.
            try await Task.sleep(until: target, clock: .continuous)
            wake.yield()
        }
        defer { alarm.cancel() }
        guard await iterator.next() != nil else { throw CancellationError() }
    }
}

/// Drain asynchronous document resources and report whether their arrival requested a new layout.
@discardableResult
func drainImports(
    on page: Page,
    session: BrowserSession,
    networkLog: NetworkLog? = nil,
    onUpdate: (Page.TaskUpdate) -> Void = { _ in }
) async throws -> Bool {
    var invalidated = false
    let (signals, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let timeout = Task {
        try await Task.sleep(for: eventWaitLimit)
        wake.finish()
    }
    defer {
        timeout.cancel()
        wake.finish()
    }
    var iterator = signals.makeAsyncIterator()
    while true {
        let (deadline, pending) = page.observeTasks(wake)
        if let deadline {
            try await Task.sleep(until: deadline, clock: .continuous)
            if let update = try await page.runDueTask(session: session) {
                onUpdate(update)
                if update.needsLayout { invalidated = true }
            }
        } else if pending {
            let signal: Void? = await iterator.next()
            try #require(
                signal != nil,
                "Resource loader did not wake the document (pending: \(page.pendingTaskSummary); requests: \(describeRecentRequests(in: networkLog)))"
            )
        } else {
            return invalidated
        }
    }
}

private func describeRecentRequests(in log: NetworkLog?) -> String {
    guard let records = log?.snapshot.suffix(8), !records.isEmpty else { return "none" }
    return records.map { record in
        let status = record.status.map(String.init) ?? String(describing: record.state)
        return "\(record.method) \(record.address) -> \(status)"
    }.joined(separator: ", ")
}
