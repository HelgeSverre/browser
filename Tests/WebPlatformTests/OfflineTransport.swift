import Foundation
import Networking

/// Always intercept requests, including unexpected origins. Never fall through to the network.
final class OfflineTransport: URLProtocol, @unchecked Sendable {
    static let origin = URL(string: "https://web-platform.test")!

    static func session() -> BrowserSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineTransport.self]
        return BrowserSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.scheme == Self.origin.scheme, url.host == Self.origin.host,
            url.port == nil, let data = try? Self.responseBody(path: url.path)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        let type =
            switch url.pathExtension {
            case "js": "text/javascript"
            case "css": "text/css"
            case "xht", "xhtml": "application/xhtml+xml"
            default: "text/html"
            }
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": type + "; charset=utf-8"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func responseBody(path: String) throws -> Data? {
        if path == "/resources/testharnessreport.js" {
            // WPT reserves this URL for integration with the browser's test driver.
            return Data(
                """
                setup({output: false});
                add_completion_callback(function(tests, status) {
                    document.title = JSON.stringify({
                        status: status.status,
                        message: status.message,
                        tests: tests.map(function(t) {
                            return {name: t.name, status: t.status, message: t.message};
                        })
                    });
                });
                """.utf8
            )
        }
        return try Manifest.loaded.get().files[path]
    }
}
