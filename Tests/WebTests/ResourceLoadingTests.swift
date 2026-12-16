import Foundation
import Networking
import Synchronization
import Testing
import Web

@Suite("Subresource loading", .serialized)
struct ResourceLoadingTests {
    @Test("Only font faces referenced by author declarations are fetched")
    func unusedFontFacesAreNotFetched() async throws {
        FontSelectionProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FontSelectionProtocol.self]
        let page = Page(
            html: """
                <style>
                @font-face { font-family: Retained; src: url(retained.woff2) }
                @font-face { font-family: Unused; src: url(unused.woff2) }
                @font-face { font-family: Shorthand; src: url(shorthand.woff2) }
                @media (min-width: 1000px) {
                    .card:hover::before { font-f\\61mily: Retained }
                }
                .caption { font: italic 12px Shorthand }
                </style>
                <p>text</p>
                """,
            url: URL(string: "https://resources.example.test/")!
        )
        try await page.prepare(session: BrowserSession(configuration: configuration))
        #expect(page.diagnostics.isEmpty)
        let requested = Set(FontSelectionProtocol.requested.withLock { $0 })
        #expect(requested == ["retained.woff2", "shorthand.woff2"])
    }

    @Test("Each free slot admits a request even while earlier ones are pending", arguments: [false, true])
    func rollingRequests(cancel: Bool) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResourceWindowProtocol.self]
        let session = BrowserSession(configuration: configuration)
        let task = Task {
            let links = (0..<7).map { "<link rel=stylesheet href='/style-\($0).css'>" }.joined()
            let page = Page(html: links, url: URL(string: "https://resources.example.test/")!)
            try await page.prepare(session: session)
            return page.diagnostics
        }
        defer { task.cancel() }

        // Hold every request. Releasing one of the six must admit the seventh.
        try await ResourceWindowProtocol.waitForRequests(6)
        try #require(ResourceWindowProtocol.pending.withLock { $0.popLast() }).finish()
        try await ResourceWindowProtocol.waitForRequests(6)
        if cancel {
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
        } else {
            for request in ResourceWindowProtocol.pending.withLock({ $0 }) { request.finish() }
            let diagnostics = try await task.value
            #expect(diagnostics.isEmpty)
        }
    }
}

private final class FontSelectionProtocol: URLProtocol, @unchecked Sendable {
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
            headerFields: ["Content-Type": "font/woff2"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data([0, 1, 2, 3]))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class ResourceWindowProtocol: URLProtocol, @unchecked Sendable {
    struct Request: Sendable {
        let id: ObjectIdentifier
        let finish: @Sendable () -> Void
    }
    static let pending = Mutex<[Request]>([])

    static func waitForRequests(_ count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while pending.withLock({ $0.count }) < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(pending.withLock { $0.count } == count)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let request = Request(id: ObjectIdentifier(self)) { [weak self] in self?.finish() }
        Self.pending.withLock { $0.append(request) }
    }

    override func stopLoading() {
        let id = ObjectIdentifier(self)
        Self.pending.withLock { $0.removeAll { $0.id == id } }
    }

    func finish() {
        stopLoading()
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "text/css"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("body {}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
