import ContentBlocking
import Foundation
import Layout
import Networking
import Synchronization
import Testing

@testable import Web

@Suite("Speculative HTML preload scanner", .serialized)
struct PreloadScannerTests {
    private static let pngBytes = Data(
        base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
    )!

    private func makeSession(_ proto: AnyClass) -> BrowserSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [proto]
        config.httpMaximumConnectionsPerHost = 8
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return BrowserSession(configuration: config)
    }

    @Test(
        "starts fetching stylesheets, scripts, modules, preloads, and images before a blocking script finishes without duplicates"
    )
    func preloadsAheadOfBlockingScript() async throws {
        let html = """
            <!doctype html>
            <html>
            <head>
              <link rel="stylesheet" href="/first.css">
              <script src="/blocking.js"></script>
              <link rel="stylesheet" href="/second.css">
              <script src="/later.js"></script>
              <script type="module" src="/mod.js"></script>
              <link rel="preload" as="script" href="/preloaded.js">
              <script src="/preloaded.js"></script>
              <link rel="preload" as="image" href="/hero.png">
            </head>
            <body>
              <img src="/hero.png">
              <img srcset="/dense-1x.png 1x, /dense-2x.png 2x" src="/dense-1x.png">
            </body>
            </html>
            """
        PreloadTestProtocol.reset(
            responses: [
                "/": ("text/html; charset=utf-8", Data(html.utf8)),
                "/first.css": ("text/css", Data("body{margin:0}".utf8)),
                "/second.css": ("text/css", Data("img{display:block}".utf8)),
                "/blocking.js": ("text/javascript", Data("window.order = ['b'];".utf8)),
                "/later.js": (
                    "text/javascript",
                    Data("window.order.push('l');".utf8)
                ),
                "/mod.js": ("text/javascript", Data("window.modLoaded = true;".utf8)),
                "/preloaded.js": (
                    "text/javascript",
                    Data("window.order.push('p'); document.title = window.order.join(',');".utf8)
                ),
                "/hero.png": ("image/png", Self.pngBytes),
                "/dense-1x.png": ("image/png", Self.pngBytes),
                "/dense-2x.png": ("image/png", Self.pngBytes),
            ],
            gatePath: "/blocking.js",
            expectedBeforeRelease: [
                "/first.css",
                "/second.css",
                "/later.js",
                "/mod.js",
                "/preloaded.js",
                "/hero.png",
                "/dense-2x.png",
            ]
        )

        let page = try await Page.load(
            URL(string: "https://preload.example/")!,
            session: makeSession(PreloadTestProtocol.self),
            viewport: LayoutViewport(size: CGSize(width: 400, height: 300), scale: 2),
            waitingFor: .windowLoad()
        )
        defer { page.close() }

        #expect(page.title == "b,l,p")
        #expect(PreloadTestProtocol.sawAllBeforeGateRelease)

        let counts = PreloadTestProtocol.requestCounts
        #expect(counts["/"] == 1)
        #expect(counts["/first.css"] == 1)
        #expect(counts["/second.css"] == 1)
        #expect(counts["/blocking.js"] == 1)
        #expect(counts["/later.js"] == 1)
        #expect(counts["/mod.js"] == 1)
        #expect(counts["/preloaded.js"] == 1)
        #expect(counts["/hero.png"] == 1)
        #expect(counts["/dense-2x.png"] == 1)
        #expect(counts["/dense-1x.png"] == nil)
    }

    @Test(
        "respects base href, inert templates, noscript, textarea, raw script text, media, CSP, and content blocking"
    )
    func respectsPoliciesAndScoping() async throws {
        let html = """
            <!doctype html>
            <html>
            <head>
              <script src="before-base.js"></script>
              <base href="https://preload.example/sub/">
              <base href="https://ignored.example/other/">
              <meta http-equiv="Content-Security-Policy" content="script-src 'self' https://preload.example https://ads.example; img-src https://preload.example">
              <link rel="preload" as="image" href="skip-media.png" media="(min-width: 900px)">
              <link rel="preload" as="image" href="match-media.png" media="(min-width: 300px)">
              <script src="https://blocked-csp.example/nope.js"></script>
              <script src="https://ads.example/tracker.js"></script>
              <template><img src="from-template.png"><script src="from-template.js"></script></template>
              <noscript><img src="from-noscript.png"></noscript>
              <textarea><img src="from-textarea.png"></textarea>
              <script>const x = "<img src='from-script.png'>";</script>
            </head>
            <body>
              <img src="match-media.png">
              <img src="https://blocked-csp.example/nope.png">
              <img src='quoted.png?a=1&amp;b=2'>
              <img src="lazy.png" loading="lazy">
            </body>
            </html>
            """
        PreloadTestProtocol.reset(
            responses: [
                "/": ("text/html; charset=utf-8", Data(html.utf8)),
                "/before-base.js": ("text/javascript", Data("window.before = true;".utf8)),
                "/sub/match-media.png": ("image/png", Self.pngBytes),
                "/sub/quoted.png": ("image/png", Self.pngBytes),
                "/sub/lazy.png": ("image/png", Self.pngBytes),
            ],
            gatePath: nil,
            expectedBeforeRelease: []
        )

        let session = makeSession(PreloadTestProtocol.self)
        let blocker = ContentBlocker()
        blocker.install(
            FilterEngine([FilterList(id: "test", text: "||ads.example^", trust: .full)])
        )
        blocker.isEnabled = true
        session.contentBlocker.withLock { $0 = blocker }

        let page = try await Page.load(
            URL(string: "https://preload.example/")!,
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 400, height: 300)),
            waitingFor: .windowLoad()
        )
        defer { page.close() }

        let counts = PreloadTestProtocol.requestCounts
        #expect(counts["/before-base.js"] == 1)
        #expect(counts["/sub/match-media.png"] == 1)
        #expect(counts["/sub/quoted.png?a=1&b=2"] == 1)
        #expect(counts["/sub/skip-media.png"] == nil)
        #expect(counts["/sub/from-template.png"] == nil)
        #expect(counts["/sub/from-template.js"] == nil)
        #expect(counts["/sub/from-noscript.png"] == nil)
        #expect(counts["/sub/from-textarea.png"] == nil)
        #expect(counts["/sub/from-script.png"] == nil)
        #expect(counts["/sub/before-base.js"] == nil)
        #expect(PreloadTestProtocol.sawHost("blocked-csp.example") == false)
        #expect(PreloadTestProtocol.sawHost("ads.example") == false)
        #expect(PreloadTestProtocol.sawHost("ignored.example") == false)
        #expect(page.blockedRequests?.total == 1)
    }

    @Test("respects meta CSP added in head before later subresources")
    func respectsMetaCSPOrdering() async throws {
        let html = """
            <!doctype html>
            <html>
            <head>
              <script src="/allowed.js"></script>
              <meta http-equiv="Content-Security-Policy" content="script-src 'none'">
              <script src="/denied.js"></script>
            </head>
            <body><p>ok</p></body>
            </html>
            """
        PreloadTestProtocol.reset(
            responses: [
                "/": ("text/html; charset=utf-8", Data(html.utf8)),
                "/allowed.js": ("text/javascript", Data("document.title = 'ran';".utf8)),
                "/denied.js": ("text/javascript", Data("document.title = 'bad';".utf8)),
            ],
            gatePath: nil,
            expectedBeforeRelease: []
        )

        let page = try await Page.load(
            URL(string: "https://preload.example/")!,
            session: makeSession(PreloadTestProtocol.self),
            viewport: LayoutViewport(size: CGSize(width: 400, height: 300)),
            waitingFor: .windowLoad()
        )
        defer { page.close() }

        #expect(page.title == "ran")
        let counts = PreloadTestProtocol.requestCounts
        #expect(counts["/allowed.js"] == 1)
        #expect(counts["/denied.js"] == nil)
    }
}

private final class PreloadTestProtocol: URLProtocol, @unchecked Sendable {
    private struct State {
        var responses: [String: (String, Data)] = [:]
        var gatePath: String?
        var gateOpen = true
        var expectedBeforeRelease: Set<String> = []
        var seenPaths: Set<String> = []
        var seenHosts: Set<String> = []
        var counts: [String: Int] = [:]
        var sawAllBeforeGateRelease = false
    }

    private static let state = Mutex(State())
    private static let gateSemaphore = DispatchSemaphore(value: 0)

    static func reset(
        responses: [String: (String, Data)],
        gatePath: String?,
        expectedBeforeRelease: Set<String>
    ) {
        while gateSemaphore.wait(timeout: .now()) == .success {}
        state.withLock {
            $0 = State(
                responses: responses,
                gatePath: gatePath,
                gateOpen: gatePath == nil,
                expectedBeforeRelease: expectedBeforeRelease
            )
        }
    }

    static var requestCounts: [String: Int] { state.withLock { $0.counts } }
    static var sawAllBeforeGateRelease: Bool { state.withLock { $0.sawAllBeforeGateRelease } }
    static func sawHost(_ host: String) -> Bool { state.withLock { $0.seenHosts.contains(host) } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let pathWithQuery: String
        if let query = url.query, !query.isEmpty {
            pathWithQuery = "\(url.path)?\(query)"
        } else {
            pathWithQuery = url.path
        }
        let lookupPath = url.path
        let shouldWait: Bool
        let releaseGate: Bool
        let entry: (String, Data)?
        (shouldWait, releaseGate, entry) = Self.state.withLock { s in
            if let host = url.host { s.seenHosts.insert(host) }
            s.counts[pathWithQuery, default: 0] += 1
            s.seenPaths.insert(lookupPath)
            let hit = s.responses[lookupPath]
            let isGate = s.gatePath == lookupPath
            let readyToRelease =
                !s.expectedBeforeRelease.isEmpty
                && s.expectedBeforeRelease.isSubset(of: s.seenPaths)
            var signal = false
            if readyToRelease {
                s.sawAllBeforeGateRelease = true
                if !s.gateOpen {
                    s.gateOpen = true
                    signal = true
                }
            }
            return (isGate, signal, hit)
        }

        if releaseGate {
            Self.gateSemaphore.signal()
        }

        if shouldWait {
            // Wait up to 2s for speculative preloads to arrive before releasing
            // the blocking script response.
            _ = Self.gateSemaphore.wait(timeout: .now() + 2.0)
        }

        guard let (contentType, body) = entry else {
            let response = HTTPURLResponse(
                url: url,
                statusCode: 404,
                httpVersion: nil,
                headerFields: ["Content-Type": "text/plain"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: [
                "Content-Type": contentType,
                "Cache-Control": "no-store",
            ]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
