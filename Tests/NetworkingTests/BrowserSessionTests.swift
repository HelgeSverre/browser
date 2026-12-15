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
        let insecure = await session.documentCookie(for: URL(string: "http://app.example.test/account/profile")!)
        let subdomain = await session.documentCookie(for: URL(string: "https://other.example.test/account/profile")!)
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
        let names = await session.documentCookie(for: url).split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces).split(separator: "=")[0] }
        XCTAssertEqual(names.count, 180)
        XCTAssertFalse(names.contains("item0"))
        XCTAssertTrue(names.contains("item180"))
    }

    func testRedirectsApplyCookiesToTheNextHop() async throws {
        StubURLProtocol.handler = { request in
            let url = request.url!
            if url.path == "/start" {
                return response(url, 302, ["Location": "/finish", "Set-Cookie": "redirect=yes; Path=/; HttpOnly"])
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

    func testSameSiteBlocksCrossSiteLaxAndStrictCookies() async throws {
        StubURLProtocol.handler = { request in
            let url = request.url!
            if url.path == "/set" {
                return response(url, 200, ["Set-Cookie": "lax=1; Path=/, strict=1; Path=/; SameSite=Strict, none=1; Path=/; SameSite=None; Secure"])
            }
            return response(url, 200, [:], Data((request.value(forHTTPHeaderField: "Cookie") ?? "").utf8))
        }
        let session = BrowserSession(configuration: configuration())
        let url = URL(string: "https://site.example.test/set")!
        _ = try await session.fetch(url)

        let sameSite = try await session.fetch(URL(string: "https://site.example.test/check")!, topLevel: URL(string: "https://www.example.test/")!)
        XCTAssertEqual(String(decoding: sameSite.data, as: UTF8.self), "lax=1; strict=1; none=1")

        let crossSite = try await session.fetch(URL(string: "https://site.example.test/check")!, topLevel: URL(string: "https://unrelated.test/")!)
        XCTAssertEqual(String(decoding: crossSite.data, as: UTF8.self), "none=1")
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

private func response(_ url: URL, _ status: Int, _ headers: [String: String], _ data: Data = Data()) -> (HTTPURLResponse, Data) {
    (HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!, data)
}
