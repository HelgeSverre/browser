import ContentBlocking
import Foundation
import Layout
import Networking
import Synchronization
import Testing

@testable import Web

@Suite("Content blocking in pages", .serialized)
struct ContentBlockingPageTests {
    private let page = "https://page.example/"

    /// Loads a document whose rules block by path on another host.
    private func load(
        _ html: String,
        rules: String...,
        excluding sites: Set<String> = [],
        log: NetworkLog? = nil,
        until isDone: (Page) -> Bool = { _ in true }
    ) async throws -> (page: Page, requests: [String]) {
        FilteredPages.reset(html)
        let session = FilteredPages.session()
        let blocker = ContentBlocker()
        blocker.install(
            FilterEngine([FilterList(id: "test", text: rules.joined(separator: "\n"), trust: .full)])
        )
        blocker.isEnabled = true
        blocker.excludedSites = sites
        session.contentBlocker.withLock { $0 = blocker }
        let page = try await Page.load(
            URL(string: page)!,
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 400, height: 300)),
            networkLog: log
        )
        try await drainImports(on: page, session: session)
        for _ in 0..<100 where !isDone(page) {
            try await Task.sleep(for: .milliseconds(5))
            try await drainImports(on: page, session: session)
        }
        return (page, FilteredPages.requests)
    }

    @Test func aRuleStopsEachKindOfRequest() async throws {
        let (page, requests) = try await load(
            """
            <style>@font-face { font-family: f; src: url(https://ads.example/font.woff) } p { font: 9px f }</style>
            <link rel=stylesheet href=https://ads.example/style.css>
            <script src=https://ads.example/script.js></script>
            <script src=https://ok.example/script.js></script>
            <img src=https://ads.example/image.gif>
            <iframe src=https://ads.example/frame></iframe>
            <p>text</p>
            <script>
            const seen = []
            const show = text => { seen.push(text); document.title = seen.sort().join(' ') }
            navigator.sendBeacon('https://ads.example/beacon', 'x')
            fetch('https://ads.example/data', {headers: {'x-custom': '1'}}).catch(e => show(e.name))
            new WebSocket('wss://ads.example/socket').onerror = () => show('socket')
            </script>
            """,
            rules: "||ads.example^",
            until: { $0.title == "TypeError socket" }
        )
        defer { page.close() }
        #expect(page.title == "TypeError socket")
        // Not even a CORS preflight leaves.
        #expect(requests == ["https://ok.example/script.js", "https://page.example/"])
        #expect(page.blockedRequests?.total == 8)
    }

    @Test(
        arguments: [
            ("||ads.example^$image", "/script.js"),
            ("||ads.example^$script", "/image.gif"),
            ("||ads.example^\n@@||ads.example/image.gif", "/image.gif"),
        ]
    )
    func typesAndExceptionsLetTheRestThrough(rules: String, allowed: String) async throws {
        let (page, requests) = try await load(
            "<script src=https://ads.example/script.js></script><img src=https://ads.example/image.gif>",
            rules: rules
        )
        defer { page.close() }
        #expect(requests == ["https://ads.example" + allowed, "https://page.example/"])
    }

    @Test func aStandInScriptRunsItsLoadEventAndNeverReachesTheServer() async throws {
        let (page, requests) = try await load(
            """
            <script>
            document.head.append(Object.assign(document.createElement('script'), {
              src: 'https://ads.example/script.js', crossOrigin: 'anonymous',
              onload() { document.title = 'loaded' }, onerror() { document.title = 'failed' }
            }))
            </script>
            """,
            rules: "||ads.example^$script,redirect=noopjs",
            until: { $0.title != $0.url.absoluteString }
        )
        defer { page.close() }
        #expect(page.title == "loaded")
        #expect(requests == ["https://page.example/"])
    }

    @Test func aRedirectToABlockedAddressStops() async throws {
        let (page, requests) = try await load(
            """
            <script>
            document.head.append(Object.assign(document.createElement('script'), {
              src: 'https://ok.example/to-ads', onerror() { document.title = 'failed' }
            }))
            </script>
            """,
            rules: "||ads.example^",
            until: { $0.title != $0.url.absoluteString }
        )
        defer { page.close() }
        #expect(page.title == "failed")
        #expect(requests == ["https://ok.example/to-ads", "https://page.example/"])
    }

    /// The frame and its image belong to other sites. The switch follows the tab.
    @Test(arguments: [true, false]) func anExcludedSiteIsNotFilteredEvenInItsFrames(isExcluded: Bool)
        async throws
    {
        let (page, requests) = try await load(
            "<iframe src=https://ok.example/frame></iframe>",
            rules: "||ads.example^",
            excluding: isExcluded ? ["page.example"] : ["ok.example"]
        )
        defer { page.close() }
        #expect(requests.contains("https://ads.example/image.gif") == isExcluded)
    }

    @Test func rulesForADomainFollowTheDocumentThatAsks() async throws {
        let (page, requests) = try await load(
            "<iframe src=https://ok.example/frame></iframe><img src=https://ads.example/image.gif?top>",
            rules: "||ads.example^$domain=ok.example"
        )
        defer { page.close() }
        #expect(requests.contains("https://ads.example/image.gif?top"))
        #expect(!requests.contains("https://ads.example/image.gif"))
    }

    @Test func aListCanRemoveParametersAndRestrictAPage() async throws {
        let (page, requests) = try await load(
            """
            <script>document.title = 'inline'</script>
            <script src='https://ok.example/script.js?id=1&track=2'></script>
            """,
            rules: "*$removeparam=track,script",
            "||page.example^$csp=script-src https://ok.example"
        )
        defer { page.close() }
        // The inline script did not run, so the page has no title of its own.
        #expect(page.title == page.url.absoluteString)
        #expect(requests == ["https://ok.example/script.js?id=1", "https://page.example/"])
    }

    @Test func rulesHideElementsThatThePageCannotShowAgain() async throws {
        let html = """
            <style>div { display: block !important }</style>
            <div id=everywhere class=promo></div><div id=here class=banner></div>
            <div id=spared class=kept></div><div id=styled></div><div id=late></div>
            <script>
            const display = id => getComputedStyle(document.getElementById(id)).display
            document.getElementById('here').style.setProperty('display', 'flex', 'important')
            document.getElementById('late').className = 'promo'
            document.title = ['everywhere', 'here', 'spared', 'styled', 'late'].map(display).join(' ')
                + ' ' + getComputedStyle(styled).height
            </script>
            """
        let rules = """
            ##.promo
            ##.kept
            page.example#@#.kept
            page.example##.banner
            other.example###spared
            page.example###styled:style(height: 7px !important)
            """
        let (page, _) = try await load(html, rules: rules)
        defer { page.close() }
        #expect(page.title == "none none block block none 7px")
        let (excluded, _) = try await load(html, rules: rules, excluding: ["page.example"])
        defer { excluded.close() }
        #expect(excluded.title == "block flex block block block auto")
    }

    @Test func blockedImagesAndFramesTakeNoSpace() async throws {
        let (page, _) = try await load(
            """
            <style>img, iframe { display: block !important; width: 90px; height: 50px; border: 0 }</style>
            <img id=blocked src=https://ads.example/image.gif><img id=missing src=https://ok.example/none.gif>
            <iframe id=frame src=https://ads.example/frame></iframe><iframe id=empty></iframe>
            <script>
            const height = id => document.getElementById(id).offsetHeight
            const show = () => {
                document.title = ['blocked', 'missing', 'frame', 'empty'].map(height).join(' ')
                    + ' ' + getComputedStyle(blocked).display
            }
            blocked.onerror = missing.onerror = frame.onload = show
            </script>
            """,
            rules: "||ads.example^",
            until: { $0.title == "0 50 0 50 none" }
        )
        defer { page.close() }
        #expect(page.title == "0 50 0 50 none")
    }

    @Test func aListCanTurnHidingOffForASite() async throws {
        let html = """
            <div id=a class=promo></div><div id=b class=banner></div>
            <script>document.title = [a, b].map(e => getComputedStyle(e).display).join(' ')</script>
            """
        let rules = "##.promo\npage.example##.banner\n"
        for (exception, expected) in [
            ("generichide", "block none"), ("specifichide", "none block"), ("elemhide", "block block"),
        ] {
            let (page, _) = try await load(html, rules: rules + "@@||page.example^$" + exception)
            defer { page.close() }
            #expect(page.title == expected, "\(exception)")
        }
    }

    /// The rules of a frame are those of its own address, or of its parent when it has none.
    @Test func framesHideByTheirOwnAddress() async throws {
        let (page, _) = try await load(
            """
            <script>addEventListener('message', event => { document.title = event.data })</script>
            <iframe srcdoc="<p class=banner></p><script>
            parent.postMessage(getComputedStyle(document.querySelector('p')).display, '*')</script>"></iframe>
            """,
            rules: "page.example##.banner",
            until: { $0.title == "none" }
        )
        defer { page.close() }
        #expect(page.title == "none")
    }

    @Test func theDeveloperPanelNamesTheRule() async throws {
        let log = NetworkLog()
        log.isRecording = true
        let (page, _) = try await load(
            "<img src=https://ads.example/image.gif>",
            rules: "||ads.example^$image",
            log: log
        )
        defer { page.close() }
        let record = log.snapshot.first { $0.address.contains("ads.example") }
        #expect(record?.state == .blocked("Content blocker: ||ads.example^$image (test)"))
    }

    @Test func aBlockedPageReportsItsRuleUntilTheUserContinues() async throws {
        FilteredPages.reset("<title>Page</title>")
        let session = FilteredPages.session()
        let blocker = ContentBlocker()
        blocker.install(FilterEngine([FilterList(id: "test", text: "||page.example^")]))
        blocker.isEnabled = true
        session.contentBlocker.withLock { $0 = blocker }
        let url = URL(string: page)!
        let rule = BlockingRule(list: "test", text: "||page.example^")
        await #expect(throws: ContentBlocked(url: url, rule: rule)) {
            try await Page.load(url, session: session).close()
        }
        blocker.continueTo(url)
        let page = try await Page.load(url, session: session)
        defer { page.close() }
        #expect(page.title == "Page")
    }

    @Test func requestsWaitForTheRulesOfAStartingBrowser() async throws {
        FilteredPages.reset("<img src=https://ads.example/image.gif>")
        let session = FilteredPages.session()
        let blocker = ContentBlocker()
        blocker.isEnabled = true
        blocker.expectRules(within: .seconds(60))
        session.contentBlocker.withLock { $0 = blocker }
        async let loading = Page.load(URL(string: page)!, session: session).close()
        try await Task.sleep(for: .milliseconds(20))
        #expect(FilteredPages.requests.isEmpty)
        blocker.install(FilterEngine([FilterList(id: "test", text: "||ads.example^")]))
        try await loading
        #expect(FilteredPages.requests == ["https://page.example/"])
    }

    @Test func stepsHideWhatCSSCannotSelect() async throws {
        let (page, _) = try await load(
            """
            <style>p, div { height: 10px; margin: 0; display: block !important }</style>
            <div id=a><p>One</p><p>Sponsored</p></div>
            <div id=b><span>Promoted</span></div>
            <div id=c class="x keep"><i>Other</i></div>
            <div id=d onclick="x()"></div><p id=e>gone</p>
            <script>
            const show = () => document.title = [
                ...[...'abcd'].map(id => document.getElementById(id).offsetHeight),
                document.querySelector('#a p:last-child').offsetHeight,
                document.getElementById('c').className, document.getElementById('d').attributes.length,
                document.getElementById('e')
            ].join()
            onload = () => {
                show()
                document.querySelector('#b span').firstChild.data = 'Text'
                document.querySelector('#c i').textContent = 'Promoted'
            }
            </script>
            """,
            rules: "page.example##p:has-text(/^spons/i)",
            "page.example##div:has(> *:has-text(Promoted))",
            "page.example##div:remove-attr(onclick)",
            "page.example##div:remove-class(x)",
            "page.example##p:has-text(gone):remove()",
            "page.example##p:has-text(One):upward(9)",
            "page.example##p:has-text(One):upward(body)"
        )
        #expect(page.title == "10,0,10,10,0,keep,1,")
        _ = page.makeLayout(viewport: CGSize(width: 400, height: 300))
        let bridge = try #require(page.scripts)
        _ = try bridge.evaluate("show()", sourceName: "test")
        #expect(page.title == "10,10,0,10,0,keep,1,")
    }

    @Test func anElementShowsAgainWhenItsStyleNoLongerMatches() async throws {
        let (page, _) = try await load(
            """
            <style>div { height: 10px }</style><div id=a style="position: fixed"></div>
            <div id=b style="width: 50px"></div>
            <script>
            const show = () => document.title = [a.offsetHeight, b.offsetHeight].join()
            const change = () => a.style.position = 'static'
            </script>
            """,
            rules: "page.example##div:matches-css(position: fixed)",
            "page.example##div:matches-css(width: 50px)"
        )
        let bridge = try #require(page.scripts)
        for (script, expected) in [("show()", "0,0"), ("change()", "0,0"), ("show()", "10,0")] {
            _ = page.makeLayout(viewport: CGSize(width: 400, height: 300))
            _ = try bridge.evaluate(script, sourceName: "test")
            #expect(page.title == expected)
        }
    }

    /// A rule must not keep what the page threw away.
    @Test func removedElementsAreReleased() async throws {
        let (page, _) = try await load(
            "<p style='width: 50px'>text</p><script>const remove = () => document.querySelector('p').remove()</script>",
            rules: "page.example##p:matches-css(width: 50px)"
        )
        weak var node = page.document.descendants.first { $0.tag == "p" }
        #expect(node?.hidingReasons.isEmpty == false)
        _ = try #require(page.scripts).evaluate("remove()", sourceName: "test")
        _ = page.makeLayout(viewport: CGSize(width: 400, height: 300))
        #expect(node?.hidingReasons.isEmpty != false)
    }

    /// Each page writes what its scripts see to the title.
    @Test(arguments: [
        ("aopr, ads.key", "ads = {key: 1}; show('ran'); ads.key; show('not stopped')", "ran"),
        ("aopw, ads", "show('ran'); ads = 1; show('not stopped')", "ran"),
        ("acs, atob, unwanted", "/* unwanted */ show('ran'); atob('YQ=='); show('not stopped')", "ran"),
        ("acs, atob, unwanted", "show(atob('YQ=='))", "a"),
        ("aost, document.title, inlineScript", "show('ran'); document.title; show('not stopped')", "ran"),
        (
            "set, ads.on, false", "show(typeof ads); ads = {on: true, x: 1}; show(ads.on, ads.x)",
            "undefined false 1"
        ),
        ("set, ads, noopFunc", "show(typeof ads, ads())", "function undefined"),
        ("set, ads, anything", "show(typeof ads)", "undefined"),
        ("trusted-set, ads, json:{\"a\": [1]}", "show(ads.a[0])", "1"),
        (
            "aeld, ping, unwanted",
            "addEventListener('ping', () => show('unwanted')); addEventListener('ping', () => show('b')); dispatchEvent(new Event('ping'))",
            "b"
        ),
        (
            "nostif, unwanted, 0-10",
            "setTimeout(() => show('unwanted'), 5); setTimeout(() => show('b'), 10)", "b"
        ),
        ("nano-stb, show, 60000, 0.001", "setTimeout(() => show('early'), 60000)", "early"),
        ("nowoif, !/keep/", "show(open('/ad'))", "null"),
        (
            "no-fetch-if, url:/ads/ method:POST, emptyObj",
            "fetch('/ads', {method: 'POST'}).then(r => r.text().then(t => show(t, r.ok, r.url)))",
            "{} true https://page.example/ads"
        ),
        (
            "no-xhr-if, /ads, emptyArr",
            "const x = new XMLHttpRequest; x.open('GET', '/ads'); x.responseType = 'json'; x.onload = () => show(x.status, x.response.length); x.send()",
            "200 0"
        ),
        (
            "no-xhr-if, /ads",
            "const x = new XMLHttpRequest; x.open('GET', '/ads'); x.responseType = 'json'; x.onload = () => show(JSON.stringify(x.response)); x.send()",
            "{}"
        ),
        (
            "no-xhr-if, /ads",
            "const x = new XMLHttpRequest; x.open('GET', '/ads'); x.onload = () => { show(x.responseText.length); x.onload = () => show(x.responseText); x.open('GET', '/data'); x.send() }; x.send()",
            "0 data"
        ),
        (
            "json-prune, a.[].ad list.[-].ad, a",
            "show(JSON.stringify(JSON.parse('{\"a\":[{\"ad\":1,\"b\":2}],\"list\":[{\"ad\":1},{\"c\":1},{\"ad\":2}]}')))",
            "{\"a\":[{\"b\":2}],\"list\":[{\"c\":1}]}"
        ),
        ("json-prune, a, missing", "show(JSON.stringify(JSON.parse('{\"a\":1}')))", "{\"a\":1}"),
        ("set-local-storage-item, seen, true", "show(localStorage.seen)", "true"),
        ("set-local-storage-item, seen, <b>", "show(localStorage.seen)", "undefined"),
        ("set-cookie, seen, 1", "show(document.cookie)", "seen=1"),
        ("rmnt, script, unwanted", "show('a')</script><script>show('unwanted')", "a"),
        ("rpnt, script, /show\\('(x)'\\)/, show('$1y')", "show('x')", "xy"),
        ("ra, onclick, a", "show(document.querySelector('a').attributes.length)", "1"),
        ("href-sanitizer, a, ?to", "show(document.querySelector('a').href)", "https://ok.example/a"),
        ("noeval-if, unwanted", "show(eval('\"unwanted\"'), eval('1 + 1'))", "undefined 2"),
        (
            "nofab", "new FuckAdBlock().on(true, () => show('blocked')).onNotDetected(() => show('clean'))",
            "clean"
        ),
        ("nowebrtc", "show(new RTCPeerConnection().close())", "undefined"),
        (
            "trusted-suppress-native-method, Element.prototype.append, /HTMLDiv/",
            "show('ran'); document.body.append('text'); document.body.append(document.createElement('div')); show('not stopped')",
            "ran"
        ),
        (
            "trusted-replace-argument, String.prototype.includes, 0, json:\"b\", condition, a",
            "show('b'.includes('a'), 'b'.includes('c'))", "true false"
        ),
        ("trusted-rpfr, *, none, /text", "fetch('/text').then(r => r.text()).then(show)", "none"),
    ])
    func scriptlets(rule: String, script: String, expected: String) async throws {
        let (page, _) = try await load(
            """
            <a onclick="x()" href="https://go.example/?to=https%3A%2F%2Fok.example%2Fa"></a>
            <script>
            const seen = []
            const show = (...values) => { seen.push(values.map(String).join(' ')); document.documentElement.lang = seen.join(' ') }
            </script><script>\(script)</script>
            """,
            rules: "page.example##+js(\(rule))",
            until: { $0.document.firstElementChild?["lang"] == expected }
        )
        #expect(page.document.firstElementChild?["lang"] == expected)
    }

    @Test func anExceptionStopsOneScriptletOrAll() async throws {
        for (exception, expected) in [("set, a, 1", "undefined 2"), ("", "undefined undefined")] {
            let (page, _) = try await load(
                "<script>document.title = `${window.a} ${window.b}`</script>",
                rules: "page.example##+js(set, a, 1)",
                "page.example##+js(set, b, 2)",
                "page.example#@#+js(\(exception))"
            )
            #expect(page.title == expected)
        }
    }
}

/// Serves any host, so that rules can tell sites apart.
private final class FilteredPages: URLProtocol, @unchecked Sendable {
    private static let state = Mutex<(html: String, requests: [String])>(("", []))

    static var requests: [String] { state.withLock { $0.requests.sorted() } }
    static func reset(_ html: String) { state.withLock { $0 = (html, []) } }

    static func session() -> BrowserSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FilteredPages.self]
        return BrowserSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let html = Self.state.withLock {
            $0.requests.append(url.absoluteString)
            return $0.html
        }
        var status = 200
        var headers = ["Content-Type": "text/html"]
        var body = Data(html.utf8)
        switch url.path {
        case "/script.js":
            headers["Content-Type"] = "text/javascript"
            body = Data()
        case "/image.gif":
            headers["Content-Type"] = "image/gif"
            body = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")!
        case "/data": body = Data("data".utf8)
        case "/frame": body = Data("<img src=https://ads.example/image.gif>".utf8)
        case "/to-ads":
            status = 302
            headers["Location"] = "https://ads.example/script.js"
        default: break
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
