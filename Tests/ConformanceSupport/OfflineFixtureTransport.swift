import Foundation
import Networking

/// Intercept every request so an unavailable or cross-origin fixture can never reach the network.
open class OfflineFixtureTransport: URLProtocol, @unchecked Sendable {
    open class var origin: URL { URL(string: "https://web-platform.test")! }
    open class func statusCode(for request: URLRequest) -> Int { 200 }

    package static func session() -> BrowserSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [self]
        return BrowserSession(configuration: configuration)
    }

    open class func responseBody(path: String) throws -> Data? { nil }

    open class func response(for request: URLRequest) throws -> (body: Data, contentType: String?)? {
        guard let path = request.url?.path, let body = try responseBody(path: path) else { return nil }
        return (body, nil)
    }

    /// Only an actual request can fail. Optional metadata probes do not count.
    open class func unavailable(_ url: URL?) {}

    public final override class func canInit(with request: URLRequest) -> Bool { true }
    public final override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    public final override func stopLoading() {}

    public final override func startLoading() {
        guard let url = request.url, url.scheme == Self.origin.scheme, url.host == Self.origin.host,
            url.port == nil, url.user == nil, url.password == nil,
            !url.path.hasSuffix(".headers"),
            let resolved = try? Self.response(for: request)
        else {
            Self.unavailable(request.url)
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        let defaultType =
            switch url.pathExtension {
            case "js": "text/javascript; charset=utf-8"
            case "css": "text/css; charset=utf-8"
            case "xht", "xhtml": "application/xhtml+xml; charset=utf-8"
            case "png": "image/png"
            case "ttf": "font/ttf"
            case "txt": "text/plain; charset=utf-8"
            default: "text/html; charset=utf-8"
            }
        let type = resolved.contentType ?? defaultType
        var headers = ["content-type": type]
        if let metadata = try? Self.responseBody(path: url.path + ".headers") {
            for line in String(decoding: metadata, as: UTF8.self).split(whereSeparator: \.isNewline) {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let name = line[..<colon].lowercased()
                headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: Self.statusCode(for: request),
            httpVersion: nil,
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: resolved.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
