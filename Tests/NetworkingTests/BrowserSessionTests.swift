import Foundation
import XCTest

@testable import Networking

final class BrowserSessionTests: XCTestCase {
    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    func testDocumentCookiesRespectHostPathSecureExpiryAndHttpOnly() async throws {
        let session = BrowserSession(configuration: configuration())
        let document = URL(string: "https://app.example.test/account/profile")!

        await session.setDocumentCookie("host=yes", for: document)
        await session.setDocumentCookie("path=yes; Path=/account", for: document)
        await session.setDocumentCookie("secure=yes; Secure", for: document)
        await session.setDocumentCookie("gone=yes; Max-Age=0", for: document)
        await session.setDocumentCookie("hidden=yes; HttpOnly", for: document)

        let visible = await session.documentCookie(for: document)
        let elsewhere = await session.documentCookie(for: URL(string: "https://app.example.test/elsewhere")!)
        let insecure = await session.documentCookie(
            for: URL(string: "http://app.example.test/account/profile")!)
        let subdomain = await session.documentCookie(
            for: URL(string: "https://other.example.test/account/profile")!)
        XCTAssertEqual(visible, "host=yes; path=yes; secure=yes")
        XCTAssertEqual(elsewhere, "")
        XCTAssertEqual(insecure, "host=yes; path=yes")
        XCTAssertEqual(subdomain, "")
    }

    func testCookieSizeAndPerDomainLimitsAreEnforced() async throws {
        let session = BrowserSession(configuration: configuration())
        let url = URL(string: "https://limits.example.test/")!
        await session.setDocumentCookie("oversized=" + String(repeating: "x", count: 4_100), for: url)
        let oversized = await session.documentCookie(for: url)
        XCTAssertEqual(oversized, "")

        for index in 0...180 {
            await session.setDocumentCookie("item\(index)=yes", for: url)
        }
        let names = await session.documentCookie(for: url).split(separator: ";").map {
            $0.trimmingCharacters(in: .whitespaces).split(separator: "=")[0]
        }
        XCTAssertEqual(names.count, 180)
        XCTAssertFalse(names.contains("item0"))
        XCTAssertTrue(names.contains("item180"))
    }

    func testRedirectsApplyCookiesToTheNextHop() async throws {
        StubURLProtocol.handler = { request in
            let url = request.url!
            if url.path == "/start" {
                return response(
                    url, 302, ["Location": "/finish", "Set-Cookie": "redirect=yes; Path=/; HttpOnly"])
            }
            return response(url, 200, [:], Data((request.value(forHTTPHeaderField: "Cookie") ?? "").utf8))
        }

        let session = BrowserSession(configuration: configuration())
        let result = try await session.fetch(URL(string: "https://redirect.example.test/start")!)
        XCTAssertEqual(result.status, 200)
        XCTAssertEqual(result.url.path, "/finish")
        XCTAssertEqual(String(decoding: result.data, as: UTF8.self), "redirect=yes")
        let documentVisible = await session.documentCookie(for: result.url)
        XCTAssertEqual(documentVisible, "")
    }

    func testTopLevelRedirectRetainsAFragmentAndSendsOnlyLaxCookiesCrossSite() async throws {
        StubURLProtocol.handler = { request in
            let url = request.url!
            switch (url.host, url.path) {
            case ("destination.example.test", "/set"):
                return response(
                    url, 200,
                    [
                        "Set-Cookie": "strict=1; Path=/; SameSite=Strict, lax=1; Path=/; SameSite=Lax"
                    ])
            case ("origin.unrelated.test", "/start"):
                return response(url, 302, ["Location": "https://destination.example.test/finished"])
            default:
                return response(url, 200, [:], Data((request.value(forHTTPHeaderField: "Cookie") ?? "").utf8))
            }
        }

        let session = BrowserSession(configuration: configuration())
        _ = try await session.fetch(URL(string: "https://destination.example.test/set")!)
        let result = try await session.fetch(URL(string: "https://origin.unrelated.test/start#section")!)

        XCTAssertEqual(result.url.absoluteString, "https://destination.example.test/finished#section")
        XCTAssertEqual(String(decoding: result.data, as: UTF8.self), "lax=1")
    }

    func testRedirectFragmentOverridesTheRequestedFragment() async throws {
        StubURLProtocol.handler = { request in
            let url = request.url!
            if url.path == "/start" {
                return response(url, 302, ["Location": "/finished#replacement"])
            }
            return response(url, 200, [:])
        }

        let session = BrowserSession(configuration: configuration())
        let result = try await session.fetch(URL(string: "https://navigation.example.test/start#original")!)
        XCTAssertEqual(result.url.absoluteString, "https://navigation.example.test/finished#replacement")
    }

    func testSecureSubresourcesRejectAnInsecureRedirect() async throws {
        StubURLProtocol.handler = { request in
            response(request.url!, 302, ["Location": "http://assets.example.test/plain.css"])
        }
        let session = BrowserSession(configuration: configuration())

        do {
            _ = try await session.fetch(
                URL(string: "https://assets.example.test/secure.css")!,
                topLevel: URL(string: "https://document.example.test/page")!)
            XCTFail("expected insecureRedirect")
        } catch let error as BrowserSessionError {
            XCTAssertEqual(error, .insecureRedirect)
        }
    }

    func testRequestPolicyBlocksTheRedirectTargetAndResponseExposesHeaders() async throws {
        StubURLProtocol.handler = { request in
            let url = request.url!
            if url.path == "/start" {
                return response(url, 302, ["Location": "/blocked"])
            }
            return response(url, 200, ["Content-Security-Policy": "default-src 'self'"])
        }
        let policy = ResourceRequestPolicy { $0.path != "/blocked" }
        let session = BrowserSession(configuration: configuration())

        do {
            _ = try await session.fetch(
                URL(string: "https://document.example.test/start")!, requestPolicy: policy)
            XCTFail("expected policyRejected")
        } catch let error as BrowserSessionError {
            XCTAssertEqual(error, .policyRejected)
        }

        let allowed = try await session.fetch(
            URL(string: "https://document.example.test/allowed")!, requestPolicy: policy)
        XCTAssertEqual(allowed.headerValues(for: "content-security-policy"), ["default-src 'self'"])
    }

    func testCancellationStopsAnOutstandingFetch() async throws {
        let session = BrowserSession(configuration: configuration())
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await session.fetch(URL(string: "https://wait.example.test/resource")!)
        }

        switch await task.result {
        case .success:
            XCTFail("expected cancellation")
        case .failure(let error):
            XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled)
        }
    }

    func testSameSiteBlocksCrossSiteLaxAndStrictCookies() async throws {
        StubURLProtocol.handler = { request in
            let url = request.url!
            if url.path == "/set" {
                return response(
                    url, 200,
                    [
                        "Set-Cookie":
                            "lax=1; Path=/, strict=1; Path=/; SameSite=Strict, none=1; Path=/; SameSite=None; Secure"
                    ])
            }
            return response(url, 200, [:], Data((request.value(forHTTPHeaderField: "Cookie") ?? "").utf8))
        }
        let session = BrowserSession(configuration: configuration())
        let url = URL(string: "https://site.example.test/set")!
        _ = try await session.fetch(url)

        let sameSite = try await session.fetch(
            URL(string: "https://site.example.test/check")!,
            topLevel: URL(string: "https://www.example.test/")!)
        XCTAssertEqual(String(decoding: sameSite.data, as: UTF8.self), "lax=1; strict=1; none=1")

        let crossSite = try await session.fetch(
            URL(string: "https://site.example.test/check")!, topLevel: URL(string: "https://unrelated.test/")!
        )
        XCTAssertEqual(String(decoding: crossSite.data, as: UTF8.self), "none=1")
    }

    func testPublicSuffixPreventsCookiesCrossingHostedSites() async throws {
        StubURLProtocol.handler = { request in
            let url = request.url!
            if url.path == "/set" {
                return response(
                    url, 200, ["Set-Cookie": "escaped=1; Domain=github.io; Path=/; SameSite=None; Secure"])
            }
            return response(url, 200, [:], Data((request.value(forHTTPHeaderField: "Cookie") ?? "").utf8))
        }
        let session = BrowserSession(configuration: configuration())
        _ = try await session.fetch(URL(string: "https://project.github.io/set")!)
        let otherSite = try await session.fetch(URL(string: "https://unrelated.github.io/check")!)
        XCTAssertEqual(String(decoding: otherSite.data, as: UTF8.self), "")
    }

    func testSchemefulSameSiteUsesTheRegistrableDomainFromPSL() async throws {
        StubURLProtocol.handler = { request in
            let url = request.url!
            if url.path == "/set" {
                return response(
                    url, 200, ["Set-Cookie": "strict=1; Domain=example.co.uk; Path=/; SameSite=Strict"])
            }
            return response(url, 200, [:], Data((request.value(forHTTPHeaderField: "Cookie") ?? "").utf8))
        }
        let session = BrowserSession(configuration: configuration())
        _ = try await session.fetch(URL(string: "https://api.example.co.uk/set")!)

        let related = try await session.fetch(
            URL(string: "https://www.example.co.uk/check")!,
            topLevel: URL(string: "https://portal.example.co.uk/")!)
        XCTAssertEqual(String(decoding: related.data, as: UTF8.self), "strict=1")

        let unrelated = try await session.fetch(
            URL(string: "https://www.example.co.uk/check")!,
            topLevel: URL(string: "https://different.co.uk/")!)
        XCTAssertEqual(String(decoding: unrelated.data, as: UTF8.self), "")
    }

    func testCookieViewAppliesTheSessionCookiePolicyToAValueSnapshot() async throws {
        let session = BrowserSession(configuration: configuration())
        let url = URL(string: "https://app.example.co.uk/account/profile")!
        await session.setDocumentCookie("initial=yes", for: url)

        var view = await session.cookieView(for: url)
        view.set("next=yes; Path=/account")
        view.set("hidden=yes; HttpOnly")

        XCTAssertEqual(view.value, "initial=yes; next=yes")
        let sessionValue = await session.documentCookie(for: url)
        XCTAssertEqual(sessionValue, "initial=yes")
        await session.setDocumentCookie("next=yes; Path=/account", for: url)
        let replayedValue = await session.documentCookie(for: url)
        XCTAssertEqual(replayedValue, "initial=yes; next=yes")
    }

    func testDeclaredOversizedResponseFailsBeforeBodyCollection() async throws {
        StubURLProtocol.handler = { request in
            response(request.url!, 200, ["Content-Length": "20971521"])
        }
        let session = BrowserSession(configuration: configuration())
        do {
            _ = try await session.fetch(URL(string: "https://size.example.test/large")!)
            XCTFail("expected responseTooLarge")
        } catch let error as BrowserSessionError {
            XCTAssertEqual(error, .responseTooLarge)
        }
    }

    private func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return configuration
    }
}

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (response, data) = handler(request)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func response(_ url: URL, _ status: Int, _ headers: [String: String], _ data: Data = Data()) -> (
    HTTPURLResponse, Data
) {
    (HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!, data)
}
