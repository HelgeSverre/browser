import Foundation
import Graphics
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
            policyHeaders: ["frame-src https://child.example.test"],
            sandbox: "allow-scripts"
        )
        let loaded = try await policy.load(URL(string: "https://child.example.test/allowed")!, using: session)
        #expect(loaded.url.path == "/allowed")

        await #expect(throws: BrowserSessionError.policyRejected) {
            try await policy.load(URL(string: "https://child.example.test/redirect")!, using: session)
        }
        let requests = FramePolicyProtocol.requests.withLock { $0 }
        #expect(requests == ["child.example.test/allowed", "child.example.test/redirect"])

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
        #expect(bareSandbox.sandbox?.allowsScripts == false)
        #expect(bareSandbox.sandbox?.preservesOrigin == false)
        let unsupportedSandbox = FramePolicy(embedderURL: embedder, sandbox: "allow-popups")
        await #expect(throws: FrameLoadError.unsupportedSandbox) {
            try await unsupportedSandbox.load(
                URL(string: "https://child.example.test/allowed")!,
                using: session
            )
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

    @Test("External frame content uses the child response URL and policy loader")
    func loadsExternalFrameIntoItsOwnDocument() async throws {
        FramePolicyProtocol.reset()
        let session = BrowserSession(configuration: FramePolicyProtocol.configuration())
        let page = Page(
            html:
                "<style>body{margin:0}iframe{display:block;width:40px;height:20px;border:0}</style><iframe src='https://child.example.test/document'></iframe>",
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
    static let referrers = Mutex<[String?]>([])
    static let cookies = Mutex<[String?]>([])

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FramePolicyProtocol.self]
        return configuration
    }

    static func reset() {
        requests.withLock { $0.removeAll() }
        referrers.withLock { $0.removeAll() }
        cookies.withLock { $0.removeAll() }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        Self.requests.withLock { $0.append("\(url.host ?? "")\(url.path)") }
        Self.referrers.withLock { $0.append(request.value(forHTTPHeaderField: "Referer")) }
        Self.cookies.withLock { $0.append(request.value(forHTTPHeaderField: "Cookie")) }
        let response: HTTPURLResponse
        switch (url.host, url.path) {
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
