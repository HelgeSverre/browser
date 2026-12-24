import ContentBlocking
import Foundation

/// Answers a blocked request with a harmless file. As a URL protocol it shares CORS checks, streaming
/// and the network log with a real response.
final class StandInProtocol: URLProtocol, @unchecked Sendable {
    private static let key = "stand-in"

    static func answer(_ request: inout URLRequest, with standIn: StandIn) {
        let copy = (request as NSURLRequest).mutableCopy() as! NSMutableURLRequest
        setProperty(standIn.name, forKey: key, in: copy)
        // Nothing leaves this computer, and a file from the lists must not stay in the cache.
        copy.cachePolicy = .reloadIgnoringLocalCacheData
        request = copy as URLRequest
    }

    override class func canInit(with request: URLRequest) -> Bool {
        property(forKey: key, in: request) != nil
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
            let standIn = (Self.property(forKey: Self.key, in: request) as? String).flatMap(StandIn.init),
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: [
                    "Content-Type": standIn.mimeType,
                    "Content-Length": String(standIn.data.count),
                    "Access-Control-Allow-Origin": request.value(forHTTPHeaderField: "Origin") ?? "*",
                    "Access-Control-Allow-Credentials": "true",
                    "Cross-Origin-Resource-Policy": "cross-origin",
                ]
            )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotDecodeContentData))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: standIn.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
