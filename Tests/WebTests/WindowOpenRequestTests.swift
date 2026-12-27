import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

struct WindowOpenRequestTests {
    private let source = URL(string: "https://page.test/source/path#fragment")!

    private func session() -> BrowserSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AuxiliaryProtocol.self]
        return BrowserSession(configuration: configuration)
    }

    @Test(arguments: [
        ("", false, false),
        ("popup,width=240,NoOpEnEr", true, false),
        (",= NOOPENER = == YES noreferrer = false", true, false),
        ("noopener=1,noopener=-000,noreferrer=0yes", false, false),
        ("noopener=0 noreferrer=TrUe", true, true),
        ("noopener =, noreferrer = +0007trailing", true, true),
        ("noopener=\t-2,noreferrer=1,noreferrer=no", true, false),
        ("noopener\u{a0}noreferrer", false, false),
    ])
    func openerFeatures(_ features: String, _ noopener: Bool, _ noreferrer: Bool) async throws {
        let page = Page(html: "<script>0</script>", url: source)
        defer { page.close() }
        try await page.prepare(session: BrowserSession(), referrerHeaders: ["origin"])
        let bridge = try #require(page.scripts)
        let request = try #require(
            try WindowOpenRequest(url: "", target: "", features: features, from: bridge)
        )
        #expect(request.url == nil)
        #expect(request.initialURL.absoluteString == "about:blank")
        #expect(request.noopener == noopener)
        #expect(request.noreferrer == noreferrer)
        #expect(request.referrerPolicy == (noreferrer ? .noReferrer : .origin))
    }

    @Test func parsesAgainstDocumentBaseBeforeSelectingAnAuxiliary() async throws {
        let page = Page(html: "<base href='/base/'><script>0</script>", url: source)
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        let bridge = try #require(page.scripts)
        func open(_ url: String, target: String = "_BlAnK") throws -> WindowOpenRequest? {
            try WindowOpenRequest(url: url, target: target, features: "", from: bridge)
        }
        let request = try #require(try open("child page?q"))
        #expect(request.url?.absoluteString == "https://page.test/base/child%20page?q")
        #expect(request.source == source)
        let blank = try #require(try open("about:blank?x#fragment"))
        #expect(blank.initialHref == "about:blank?x#fragment")
        #expect(blank.url == nil)
        #expect(try open("about:blank")?.initialHref == "about:blank")
        #expect(try open("about:%62lank") == nil)
        #expect(try open("about:/blank") == nil)
        #expect(try open("child", target: "_self") == nil)
        #expect(try open("child", target: "_parent") == nil)
        #expect(try open("child", target: "_top") == nil)
        #expect(try open("child", target: "_custom") == nil)
        let named = try #require(try open("child", target: "existing"))
        #expect(named.targetName == "existing")
        #expect(request.targetName == "")
        let detached = try #require(
            try WindowOpenRequest(url: "child", target: "existing", features: "noopener", from: bridge)
        )
        #expect(detached.targetName == "")
        #expect(throws: JSHostException.self) { try open("http://[", target: "_self") }
        for address in ["data:,text", "javascript:0", "//user@page.test", "//other.test", "//page.test:81"] {
            #expect(try open(address) == nil)
            let destination = try #require(try WindowOpenRequest.resolve(address, from: bridge))
            #expect(WindowOpenRequest(navigatingTo: destination, from: bridge) == nil)
        }
    }

    @Test(arguments: ["/sandbox", "/isolated", "/allowed"])
    func onlyUnrestrictedInitiatorsCanOpen(_ path: String) async throws {
        let allowed = path == "/allowed"
        let root = AuxiliaryContext(allowWithoutActivation: true) { command in
            guard case .open(let child) = command else {
                Issue.record("Unexpected navigation for a blank document")
                return
            }
            defer { child.close() }
            #expect(allowed)
        }
        defer { root.close() }
        let page = try await Page.load(
            URL(string: path, relativeTo: source)!.absoluteURL,
            session: session(),
            options: Page.LoadOptions(history: NavigationHistory(), context: root)
        )
        defer { page.close() }
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == (allowed ? "about:blank?x#fragment" : "declined"))
    }

    @Test func navigationRechecksRedirectsAndPreservesReferrerRestrictions() async throws {
        let session = session()
        let page = Page(html: "<script>0</script>", url: source)
        defer { page.close() }
        try await page.prepare(session: session, referrerHeaders: ["origin"])
        let bridge = try #require(page.scripts)
        func load(_ path: String, _ features: String = "") async throws -> Response {
            let request = try #require(
                try WindowOpenRequest(url: path, target: "", features: features, from: bridge)
            )
            return try await session.navigate(
                to: #require(request.url),
                source: .initiatedBy(request.source),
                requestPolicy: request.requestPolicy,
                referrerPolicy: request.referrerPolicy
            )
        }
        let ordinary = try await load("/redirect", "noopener")
        #expect(String(decoding: ordinary.data, as: UTF8.self) == "https://page.test/")
        let privateLoad = try await load("/redirect", "noreferrer")
        #expect(String(decoding: privateLoad.data, as: UTF8.self) == "absent")
        for path in ["/foreign", "/sandbox", "/isolated"] {
            await #expect(throws: BrowserSessionError.policyRejected) { try await load(path) }
        }
    }
}

private final class AuxiliaryProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        #expect(url.host == "page.test")
        var fields: [String: String] =
            switch url.path {
            case "/redirect":
                [
                    "Location": "/final", "Referrer-Policy": "unsafe-url",
                    "Content-Security-Policy": "sandbox",
                ]
            case "/foreign": ["Location": "https://other.test/final"]
            case "/sandbox":
                [
                    "Content-Security-Policy": "img-src 'none', sandbox allow-scripts allow-same-origin"
                ]
            case "/isolated": ["Cross-Origin-Opener-Policy": #"same-origin;report-to="group""#]
            default:
                [
                    "Content-Security-Policy-Report-Only": "sandbox",
                    "Cross-Origin-Opener-Policy": "unsafe-none",
                ]
            }
        fields["Content-Type"] = "text/html"
        let response = HTTPURLResponse(
            url: url,
            statusCode: fields["Location"] == nil ? 200 : 302,
            httpVersion: "HTTP/1.1",
            headerFields: fields
        )!
        let body =
            url.path == "/final"
            ? request.value(forHTTPHeaderField: "Referer") ?? "absent"
            : """
            <script>
            const child = open("about:blank?x#fragment");
            document.title = child ? child.location.href : "declined";
            </script>
            """
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
