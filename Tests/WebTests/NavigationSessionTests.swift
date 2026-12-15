import Foundation
import Networking
import Testing
import Web

@Suite("Page navigation session")
struct NavigationSessionTests {
    @Test func redirectedPageKeepsTheSessionAndFinalURL() async throws {
        let session = BrowserSession(configuration: configuration())
        let first = try await Page.load(
            URL(string: "https://origin.example.test/start#saved")!, session: session, scripting: false)
        let second = try await Page.load(
            URL(string: "https://destination.example.test/again")!, session: session, scripting: false)

        #expect(first.url.absoluteString == "https://destination.example.test/next#saved")
        #expect(first.title == "Reached")
        #expect(second.title == "visit=accepted")
    }

    @Test func locationFragmentReplacesTheOriginalFragment() async throws {
        let session = BrowserSession(configuration: configuration())
        let page = try await Page.load(
            URL(string: "https://origin.example.test/rewrite#old")!, session: session, scripting: false)

        #expect(page.url.absoluteString == "https://destination.example.test/next#new")
    }

    private func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NavigationProtocol.self]
        return configuration
    }
}

private final class NavigationProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let result: (HTTPURLResponse, Data)
        switch (url.host, url.path) {
        case ("origin.example.test", "/start"):
            result = response(url, 302, ["Location": "https://destination.example.test/next"])
        case ("origin.example.test", "/rewrite"):
            result = response(url, 302, ["Location": "https://destination.example.test/next#new"])
        case ("destination.example.test", "/next"):
            result = response(
                url, 200, ["Set-Cookie": "visit=accepted; Path=/; HttpOnly; SameSite=Lax"],
                Data("<title>Reached</title>".utf8))
        case ("destination.example.test", "/again"):
            let title = request.value(forHTTPHeaderField: "Cookie") ?? ""
            result = response(url, 200, [:], Data("<title>\(title)</title>".utf8))
        default:
            result = response(url, 404, [:])
        }
        client?.urlProtocol(self, didReceive: result.0, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: result.1)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func response(
    _ url: URL, _ status: Int, _ headers: [String: String], _ data: Data = Data()
) -> (HTTPURLResponse, Data) {
    (HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!, data)
}
