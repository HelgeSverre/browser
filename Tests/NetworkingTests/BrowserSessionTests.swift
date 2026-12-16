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

    func testCookiePrefixesRequireSecureHTTPProvenanceAndHostScope() async throws {
        let secure = URL(string: "https://prefix.example.test/nested/page")!
        StubURLProtocol.handler = { request in
            let url = request.url!
            if url.path == "/network" {
                let cookies = [
                    "__Http-network=accepted; Secure; HttpOnly; Path=/",
                    "__Host-Http-network=accepted; Secure; HttpOnly; Path=/",
                    "__Http-missing=rejected; HttpOnly; Path=/",
                    "__Host-subpath=rejected; Secure; Path=/nested",
                    "__Secure-network=rejected; Path=/",
                ]
                return response(url, 200, ["Set-Cookie": cookies.joined(separator: ", ")])
            }
            return response(url, 200, [:], Data((request.value(forHTTPHeaderField: "Cookie") ?? "").utf8))
        }

        let session = BrowserSession(configuration: configuration())
        for cookie in [
            "__Secure-client=accepted; Secure", "__Host-client=accepted; Secure; Path=/",
            "__SECURE-case=rejected", "__Host-missing-path=rejected; Secure",
            "__Host-domain=rejected; Secure; Path=/; Domain=prefix.example.test",
            "__Http-client=rejected; Secure", "__Host-Http-client=rejected; Secure; Path=/",
        ] {
            await session.setDocumentCookie(cookie, for: secure)
        }
        _ = try await session.fetch(URL(string: "https://prefix.example.test/network")!)
        let documentCookies = await session.documentCookie(for: secure)
        XCTAssertEqual(documentCookies, "__Secure-client=accepted; __Host-client=accepted")
        let result = try await session.fetch(secure)
        XCTAssertEqual(
            String(decoding: result.data, as: UTF8.self),
            "__Secure-client=accepted; __Host-client=accepted; __Http-network=accepted; __Host-Http-network=accepted")
    }

    func testInsecureResponseCannotOverlayASecureCookie() async throws {
        let secure = URL(string: "https://example.test/secure/check")!
        let session = BrowserSession(configuration: configuration())
        await session.setDocumentCookie("session=protected; Secure; Path=/secure", for: secure)
        StubURLProtocol.handler = { request in
            let cookies = "session=overwrite; Path=/secure, session=shadow; Path=/secure/check, session=independent; Path=/other"
            return response(request.url!, 200, ["Set-Cookie": cookies])
        }
        _ = try await session.fetch(URL(string: "http://example.test/")!)
        let protected = await session.documentCookie(for: secure)
        let independent = await session.documentCookie(for: URL(string: "https://example.test/other")!)
        XCTAssertEqual(protected, "session=protected")
        XCTAssertEqual(independent, "session=independent")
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
        await session.setDocumentCookie("redirect=no; Path=/", for: result.url)
        await session.setDocumentCookie("redirect=; Path=/; Max-Age=0", for: result.url)
        let repeated = try await session.fetch(result.url)
        XCTAssertEqual(String(decoding: repeated.data, as: UTF8.self), "redirect=yes")
        let documentVisible = await session.documentCookie(for: result.url)
        XCTAssertEqual(documentVisible, "")
    }

    func testCrossSiteTopLevelNavigationRedirectAndUserReloadSendOnlyLaxCookies() async throws {
        StubURLProtocol.handler = { request in
            let url = request.url!
            switch (url.host, url.path) {
            case ("destination.example.test", "/set"):
                return response(
                    url, 200,
                    [
                        "Set-Cookie": "strict=1; Path=/; SameSite=Strict, lax=1; Path=/; SameSite=Lax"
                    ])
            case ("destination.example.test", "/via"):
                return response(url, 302, ["Location": "https://origin.unrelated.test/start"])
            case ("origin.unrelated.test", "/start"):
                return response(url, 302, ["Location": "https://destination.example.test/finished"])
            default:
                return response(url, 200, [:], Data((request.value(forHTTPHeaderField: "Cookie") ?? "").utf8))
            }
        }

        let session = BrowserSession(configuration: configuration())
        _ = try await session.fetch(URL(string: "https://destination.example.test/set")!)
        let typed = try await session.navigate(to: URL(string: "https://destination.example.test/finished")!)
        XCTAssertEqual(String(decoding: typed.data, as: UTF8.self), "strict=1; lax=1")
        let initiated = try await session.navigate(
            to: URL(string: "https://destination.example.test/finished")!,
            source: .initiatedBy(URL(string: "https://origin.unrelated.test/link-source")!))
        XCTAssertEqual(String(decoding: initiated.data, as: UTF8.self), "lax=1")
        let redirected = try await session.navigate(
            to: URL(string: "https://destination.example.test/via#section")!)
        XCTAssertEqual(redirected.url.absoluteString, "https://destination.example.test/finished#section")
        XCTAssertEqual(redirected.navigationContext, .crossSite)
        XCTAssertEqual(String(decoding: redirected.data, as: UTF8.self), "lax=1")
        let reloaded = try await session.navigate(
            to: redirected.url, source: .userReload(redirected.navigationContext))
        XCTAssertEqual(String(decoding: reloaded.data, as: UTF8.self), "lax=1")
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

    func testSecureDocumentRejectsInsecureSubresourcesAtEveryHop() async throws {
        let insecure = URL(string: "http://assets.example.test/plain.css")!
        let secure = URL(string: "https://assets.example.test/secure.css")!
        let document = URL(string: "https://document.example.test/page")!
        StubURLProtocol.handler = { request in
            request.url == secure
                ? response(secure, 302, ["Location": insecure.absoluteString])
                : response(insecure, 200, [:])
        }
        let session = BrowserSession(configuration: configuration())
        for url in [insecure, secure] {
            do {
                _ = try await session.fetch(url, topLevel: document)
                XCTFail("Loaded insecure subresource")
            } catch let error as BrowserSessionError {
                XCTAssertEqual(error, .mixedContent)
            }
        }
        let navigation = try await session.fetch(insecure)
        XCTAssertEqual(navigation.status, 200)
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

    func testCancellationBeforeAndDuringAFetch() async throws {
        let session = BrowserSession(configuration: configuration())
        let url = URL(string: "https://wait.example.test/resource")!
        for cancelBeforeStart in [true, false] {
            let started = XCTestExpectation(description: "request reached the transport")
            StubURLProtocol.handler = { _ in
                started.fulfill()
                return nil
            }
            let task = Task {
                if cancelBeforeStart { withUnsafeCurrentTask { $0?.cancel() } }
                return try await session.fetch(url)
            }
            if !cancelBeforeStart {
                await fulfillment(of: [started], timeout: 3)
                task.cancel()
            }
            switch await task.result {
            case .success:
                XCTFail("expected cancellation")
            case .failure(let error):
                XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled)
            }
        }
    }

    func testSubresourcesApplySameSiteToSendingAndStoringCookies() async throws {
        let origin = URL(string: "https://www.example.test/")!
        let remote = URL(string: "https://unrelated.test/")!
        let seed = URL(string: "https://site.example.test/set")!
        let check = URL(string: "https://site.example.test/check")!
        StubURLProtocol.handler = { request in
            let url = request.url!
            if url == seed {
                let cookies = "lax=1; Path=/, strict=1; Path=/; SameSite=Strict, none=1; Path=/; SameSite=None; Secure"
                return response(url, 200, ["Set-Cookie": cookies])
            }
            if url == remote { return response(url, 302, ["Location": check.absoluteString]) }
            return response(url, 200, [:], Data((request.value(forHTTPHeaderField: "Cookie") ?? "").utf8))
        }

        let session = BrowserSession(configuration: configuration())
        _ = try await session.fetch(seed, topLevel: remote)
        let stored = try await session.fetch(check)
        XCTAssertEqual(String(decoding: stored.data, as: UTF8.self), "none=1")

        let firstParty = BrowserSession(configuration: configuration())
        _ = try await firstParty.fetch(seed)
        let sameSite = try await firstParty.fetch(check, topLevel: origin)
        XCTAssertEqual(String(decoding: sameSite.data, as: UTF8.self), "lax=1; strict=1; none=1")
        for (url, document) in [(check, remote), (remote, origin)] {
            let crossSite = try await firstParty.fetch(url, topLevel: document)
            XCTAssertEqual(String(decoding: crossSite.data, as: UTF8.self), "none=1")
        }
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

    func testResponseSizeLimitChecksBothHeadersAndReceivedBytes() async throws {
        let size = 20 * 1_024 * 1_024 + 1
        let session = BrowserSession(configuration: configuration())
        for declared in [true, false] {
            StubURLProtocol.handler = { request in
                declared
                    ? response(request.url!, 200, ["Content-Length": String(size)])
                    : response(request.url!, 200, [:], Data(repeating: 0, count: size))
            }
            do {
                _ = try await session.fetch(URL(string: "https://size.example.test/large")!)
                XCTFail("expected responseTooLarge")
            } catch let error as BrowserSessionError {
                XCTAssertEqual(error, .responseTooLarge)
            }
        }
    }

    private func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return configuration
    }
}

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (HTTPURLResponse, Data)?)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        guard let (response, data) = handler(request) else { return }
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
