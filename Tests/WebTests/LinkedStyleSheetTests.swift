import Foundation
import Graphics
import Networking
import Synchronization
import Testing
import Web

@Suite("Linked stylesheet CSSOM", .serialized)
struct LinkedStyleSheetTests {
    @Test("Loaded links classify redirect chains by origin")
    func linkedSheetsPreserveOriginBoundaries() async throws {
        LinkedSheetProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LinkedSheetProtocol.self]
        let page = Page(
            html: """
                <link id=direct rel=stylesheet href="/direct.css">
                <style id=inline>p { color: green }</style>
                <link id=same-redirect rel=stylesheet href="/same-redirect.css">
                <link id=cross-return rel=stylesheet href="/cross-return.css">
                <link id=opaque rel=stylesheet href="https://other.example.test/opaque.css">
                <link id=missing rel=stylesheet href="/missing.css">
                <p id=target>sample</p>
                <script>
                  const direct = document.getElementById('direct').sheet;
                  const inline = document.getElementById('inline').sheet;
                  const sameRedirect = document.getElementById('same-redirect').sheet;
                  const crossReturn = document.getElementById('cross-return').sheet;
                  const opaque = document.getElementById('opaque').sheet;
                  const missing = document.getElementById('missing').sheet;
                  const sheets = document.styleSheets;
                  const errors = [];
                  for (const sheet of [crossReturn, opaque]) {
                    try { sheet.cssRules; } catch (error) {
                      errors.push(error instanceof DOMException, error.name, error.code);
                    }
                  }
                  try { crossReturn.insertRule('p { width: 71px }'); } catch (error) {
                    errors.push(error instanceof DOMException, error.name, error.code);
                  }
                  direct.insertRule('p { height: 31px }');
                  document.title = [sheets.length, sheets[0] === direct, sheets[1] === inline,
                    sheets[2] === sameRedirect, sheets[3] === crossReturn, sheets[4] === opaque,
                    direct.ownerNode.id, direct.href, sameRedirect.href, crossReturn.href, opaque.href,
                    missing === null, direct.cssRules.length, sameRedirect.cssRules.length,
                    getComputedStyle(document.getElementById('target')).color,
                    getComputedStyle(document.getElementById('target')).height, errors.join(',')].join('|');
                </script>
                """,
            url: URL(string: "https://origin.example.test/document")!
        )

        try await page.prepare(session: BrowserSession(configuration: configuration))

        #expect(page.diagnostics == [.resourceLoadFailure])
        let requests = LinkedSheetProtocol.requests.withLock { $0 }
        #expect(requests.count == 8)
        #expect(
            Set(requests) == [
                "origin.example.test/direct.css", "origin.example.test/same-redirect.css",
                "origin.example.test/same-final.css", "origin.example.test/cross-return.css",
                "other.example.test/redirect-hop.css", "origin.example.test/returned.css",
                "other.example.test/opaque.css", "origin.example.test/missing.css",
            ]
        )
        #expect(
            page.title
                == "5|true|true|true|true|true|direct|https://origin.example.test/direct.css|"
                + "https://origin.example.test/same-final.css|https://origin.example.test/returned.css|"
                + "https://other.example.test/opaque.css|true|2|1|"
                + "rgb(0, 0, 255)|31px|true,SecurityError,18,true,SecurityError,18,true,SecurityError,18"
        )
        let target = try #require(page.document.descendants.first { $0["id"] == "target" })
        #expect(
            page.layout(viewport: CGSize(width: 240, height: 120)).frames[ObjectIdentifier(target)]?.height
                == 31
        )
    }
}

private final class LinkedSheetProtocol: URLProtocol, @unchecked Sendable {
    static let requests = Mutex<[String]>([])

    static func reset() { requests.withLock { $0.removeAll() } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        Self.requests.withLock { $0.append("\(url.host ?? "")\(url.path)") }
        let response: HTTPURLResponse
        let data: Data
        switch (url.host, url.path) {
        case ("origin.example.test", "/direct.css"):
            response = httpResponse(url, status: 200)
            data = Data("p { color: red }".utf8)
        case ("origin.example.test", "/same-redirect.css"):
            response = httpResponse(
                url,
                status: 302,
                headers: ["Location": "/same-final.css", "Content-Type": "text/plain"]
            )
            data = Data()
        case ("origin.example.test", "/same-final.css"):
            response = httpResponse(url, status: 200)
            data = Data("p { color: purple }".utf8)
        case ("origin.example.test", "/cross-return.css"):
            response = httpResponse(
                url,
                status: 302,
                headers: ["Location": "https://other.example.test/redirect-hop.css"]
            )
            data = Data()
        case ("other.example.test", "/redirect-hop.css"):
            response = httpResponse(
                url,
                status: 302,
                headers: ["Location": "https://origin.example.test/returned.css"]
            )
            data = Data()
        case ("origin.example.test", "/returned.css"):
            response = httpResponse(url, status: 200)
            data = Data("p { color: orange }".utf8)
        case ("other.example.test", "/opaque.css"):
            response = httpResponse(url, status: 200)
            data = Data("p { color: blue }".utf8)
        default:
            response = httpResponse(url, status: 404)
            data = Data()
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func httpResponse(_ url: URL, status: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers.merging(["Content-Type": "text/css"]) { current, _ in current }
        )!
    }
}
