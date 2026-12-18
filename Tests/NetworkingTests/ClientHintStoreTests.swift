import Foundation
import XCTest

@testable import Networking

final class ClientHintStoreTests: XCTestCase {
    private let url = URL(string: "https://origin.test/start")!
    private let arch = ClientHint.uaArch
    private let bits = ClientHint.uaBitness

    private func response(_ fields: [String: [String]]) -> Response {
        Response(data: Data(), url: url, status: 200, mimeType: nil, headers: fields)
    }

    func testOptInIsBoundToTheHTTPSOriginAndSession() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HintProtocol.self]
        let session = BrowserSession(configuration: configuration)
        let other = BrowserSession(configuration: configuration)
        func check(_ session: BrowserSession, _ address: String, sent: Bool) async throws {
            let response = try await session.navigate(to: URL(string: address)!)
            XCTAssertEqual(String(decoding: response.data, as: UTF8.self), sent ? "yes" : "no", address)
        }
        try await check(session, "http://origin.test/start", sent: false)
        try await check(session, "http://origin.test/next", sent: false)
        try await check(session, "https://origin.test/start", sent: false)
        try await check(session, "https://ORIGIN.test:443/next", sent: true)
        try await check(other, "https://origin.test/next", sent: false)
        try await check(session, "https://origin.test:8443/next", sent: false)
        try await check(session, "https://sub.origin.test/next", sent: false)
        for path in ["reset", "challenge", "attachment"] {
            try await check(session, "https://origin.test/\(path)", sent: true)
            // The next request must omit the hint before its response opts in again.
            try await check(session, "https://origin.test/start", sent: false)
        }
    }

    func testCachedClearSiteDataDoesNotRevokeANewerOptIn() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HintProtocol.self]
        let cache = URLCache(memoryCapacity: 1_000_000, diskCapacity: 0)
        configuration.urlCache = cache
        let cached = url.deletingLastPathComponent().appending(path: "cached")
        let fields = [
            "Cache-Control": "max-age=600", "Clear-Site-Data": "\"clientHints\"",
            "Accept-CH": "Sec-CH-UA-Bitness",
        ]
        let http = HTTPURLResponse(url: cached, statusCode: 200, httpVersion: nil, headerFields: fields)!
        let data = Data("cached".utf8)
        cache.storeCachedResponse(CachedURLResponse(response: http, data: data), for: URLRequest(url: cached))
        let session = BrowserSession(configuration: configuration)
        _ = try await session.navigate(to: url)
        let document = try await session.navigate(to: cached)
        XCTAssertEqual(document.data, data)
        XCTAssertEqual(document.acceptedClientHints, [arch])
        let resource = try await session.fetchForScript(cached, from: url)
        XCTAssertEqual(resource.data, data)
        let stream = try await session.fetchScriptStream(cached, from: url)
        let chunk = try await stream.next()
        XCTAssertEqual(chunk, data)
        let probe = try await session.navigate(to: url)
        XCTAssertEqual(probe.data, Data("yes".utf8))
    }

    func testValidFieldsReplaceTheOptInAndEmptyFieldsClearIt() {
        var store = ClientHintStore()
        let request = URLRequest(url: url)
        func apply(_ fields: [String]) {
            let reply = response(["Accept-CH": fields])
            XCTAssertFalse(store.update(from: reply, sent: request, available: [arch, bits]))
        }
        apply(["Sec-CH-UA-Arch;note=\"a, ,b\", Unknown", "SEC-CH-UA-BITNESS"])
        XCTAssertEqual(store.hints(for: url), [arch, bits])
        apply(["Sec-CH-UA-Arch"])
        for invalid in [
            [], ["Sec-CH-UA-Bitness bad"], ["Sec-CH-UA-Bitness", "\"quoted\""],
            ["Sec-CH-UA-Bitness bad, "], ["Sec-CH-UA-Bitness;note=\"a, ,b\" bad"],
        ] {
            apply(invalid)
            XCTAssertEqual(store.hints(for: url), [arch])
        }
        for optOut in [
            [""], ["Sec-CH-UA-Bitness", ""], ["Unknown"], [", Sec-CH-UA-Bitness"],
            ["Sec-CH-UA-Bitness, "], ["Sec-CH-UA-Bitness, \t, Sec-CH-UA-Arch"],
        ] {
            apply(["Sec-CH-UA-Arch"])
            apply(optOut)
            XCTAssertTrue(store.hints(for: url).isEmpty, "\(optOut)")
        }
    }

    func testOnlyNewDeliverableCriticalHintsTriggerSafeRetries() {
        let request = URLRequest(url: url)
        let fields = ["Accept-CH": ["Sec-CH-UA-Arch"], "Critical-CH": ["unknown", "SEC-CH-UA-ARCH"]]
        let reply = response(fields)
        var store = ClientHintStore()
        XCTAssertFalse(store.update(from: reply, sent: request, available: []))
        XCTAssertEqual(store.hints(for: url), [arch])
        XCTAssertFalse(store.update(from: reply, sent: request, available: [arch]))

        for method in ["POST", "GET"] {
            var store = ClientHintStore()
            var sent = request
            sent.httpMethod = method
            XCTAssertEqual(store.update(from: reply, sent: sent, available: [arch]), method == "GET")
            XCTAssertEqual(store.hints(for: url), [arch])
        }
        var sent = request
        sent.setValue("\"sample\"", forHTTPHeaderField: "Sec-CH-UA-Arch")
        store = ClientHintStore()
        XCTAssertFalse(store.update(from: reply, sent: sent, available: [arch]))
        let mismatch = response(["Accept-CH": ["Sec-CH-UA-Bitness"], "Critical-CH": ["Sec-CH-UA-Arch"]])
        XCTAssertFalse(store.update(from: mismatch, sent: request, available: [arch, bits]))
        XCTAssertEqual(store.hints(for: url), [bits])
        let criticalOnly = response(["Critical-CH": ["Sec-CH-UA-Arch"]])
        XCTAssertFalse(store.update(from: criticalOnly, sent: request, available: [arch]))
        XCTAssertEqual(store.hints(for: url), [bits])
        let low = response(["Accept-CH": ["Sec-CH-UA"], "Critical-CH": ["Sec-CH-UA"]])
        XCTAssertFalse(store.update(from: low, sent: request, available: [.ua]))
    }

    func testClearSiteDataOverridesOptInAndCriticalRetry() {
        let request = URLRequest(url: url)
        for type in ["cache", "cookies", "clientHints", "*", "storage", "unknown"] {
            var store = ClientHintStore()
            let initial = response(["Accept-CH": ["Sec-CH-UA-Arch"]])
            XCTAssertFalse(store.update(from: initial, sent: request, available: [arch]))
            XCTAssertFalse(store.clearIfRequested(by: response(["Clear-Site-Data": ["\"cookies\", bare"]])))
            let reply = response([
                "Clear-Site-Data": ["\"unrelated, type\", \"\(type)\""],
                "Accept-CH": ["Sec-CH-UA-Bitness"], "Critical-CH": ["Sec-CH-UA-Bitness"],
            ])
            let keepsHints = type == "storage" || type == "unknown"
            XCTAssertEqual(store.update(from: reply, sent: request, available: [bits]), keepsHints, type)
            XCTAssertEqual(store.hints(for: url), keepsHints ? [bits] : [], type)
        }
    }
}

private final class HintProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.path != "/cached" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let fields: [String: String] =
            switch url.path {
            case "/start": ["Accept-CH": "Sec-CH-UA-Arch"]
            case "/reset", "/challenge": ["Clear-Site-Data": "\"clientHints\""]
            case "/attachment":
                ["Content-Disposition": "attachment", "Clear-Site-Data": "\"cache\""]
            default: [:]
            }
        let status = url.path == "/challenge" ? 401 : 200
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: fields)!
        let sent = request.value(forHTTPHeaderField: "Sec-CH-UA-Arch") != nil
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((sent ? "yes" : "no").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
