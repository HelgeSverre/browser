import Foundation
import Graphics
import Networking
import Synchronization
import Testing
import Web

@Suite("Linked stylesheet CSSOM", .serialized)
struct LinkedStyleSheetTests {
    @Test("Loaded links retain order and deny opaque CSS rules")
    func linkedSheetsPreserveOriginBoundaries() async throws {
        LinkedSheetProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LinkedSheetProtocol.self]
        let page = Page(
            html: """
                <link id=direct rel=stylesheet href="/direct.css">
                <style id=inline>p { color: green }</style>
                <link id=redirected rel=stylesheet href="/redirect.css">
                <link id=opaque rel=stylesheet href="https://other.example.test/opaque.css">
                <link id=missing rel=stylesheet href="/missing.css">
                <p id=target>sample</p>
                <script>
                  const direct = document.getElementById('direct').sheet;
                  const inline = document.getElementById('inline').sheet;
                  const redirected = document.getElementById('redirected').sheet;
                  const opaque = document.getElementById('opaque').sheet;
                  const missing = document.getElementById('missing').sheet;
                  const sheets = document.styleSheets;
                  const errors = [];
                  for (const sheet of [redirected, opaque]) {
                    try { sheet.cssRules; } catch (error) {
                      errors.push(error instanceof DOMException, error.name, error.code);
                    }
                  }
                  try { opaque.insertRule('p { width: 71px }'); } catch (error) {
                    errors.push(error instanceof DOMException, error.name, error.code);
                  }
                  direct.insertRule('p { height: 31px }');
                  document.title = [sheets.length, sheets[0] === direct, sheets[1] === inline,
                    sheets[2] === redirected, sheets[3] === opaque, direct.ownerNode.id,
                    direct.href, redirected.href, opaque.href, missing === null,
                    direct.cssRules.length, getComputedStyle(document.getElementById('target')).color,
                    getComputedStyle(document.getElementById('target')).height, errors.join(',')].join('|');
                </script>
                """,
            url: URL(string: "https://origin.example.test/document")!
        )

        try await page.prepare(session: BrowserSession(configuration: configuration))

        #expect(page.diagnostics == [.resourceLoadFailure])
        let requests = LinkedSheetProtocol.requests.withLock { $0 }
        #expect(requests.count == 5)
        #expect(
            Set(requests) == [
                "origin.example.test/direct.css", "origin.example.test/redirect.css",
                "other.example.test/opaque.css", "origin.example.test/missing.css",
                "origin.example.test/final.css",
            ]
        )
        #expect(
            page.title
                == "4|true|true|true|true|direct|https://origin.example.test/direct.css|"
                + "https://origin.example.test/final.css|https://other.example.test/opaque.css|true|2|"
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
        case ("origin.example.test", "/redirect.css"):
            response = httpResponse(url, status: 302, headers: ["Location": "/final.css"])
            data = Data()
        case ("origin.example.test", "/final.css"):
            response = httpResponse(url, status: 200)
            data = Data("p { color: purple }".utf8)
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
