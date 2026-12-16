import Foundation
import Networking
import Testing
import Web

@Suite("Linked stylesheet MIME types")
struct StyleSheetMIMETypeTests {
    @Test("Only supported final response types affect the cascade and CSSOM")
    func acceptsOnlySupportedFinalResponseTypes() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StyleMIMEProtocol.self]
        let page = Page(
            html: """
                <!doctype html>
                <link id=css rel=stylesheet href="/css">
                <link id=missing rel=stylesheet href="/missing-type">
                <link id=invalid rel=stylesheet href="/invalid-type">
                <link id=data rel=stylesheet href="data:text/css,p%7Bwidth%3A29px%7D">
                <link id=html rel=stylesheet href="/markup.css" type="text/css">
                <link id=redirect rel=stylesheet href="/redirect">
                <link id=nosniff rel=stylesheet href="/nosniff">
                <p id=target>sample</p>
                <script>
                  const ids = ['css', 'missing', 'invalid', 'data', 'html', 'redirect', 'nosniff'];
                  const computed = getComputedStyle(document.getElementById('target'));
                  document.title = [document.styleSheets.length,
                    ...ids.map(id => document.getElementById(id).sheet !== null),
                    computed.height, computed.width, computed.paddingLeft, computed.paddingRight].join('|');
                </script>
                """,
            url: URL(string: "https://document.example.test/page")!
        )

        try await page.prepare(session: BrowserSession(configuration: configuration))

        #expect(page.title == "4|true|true|true|true|false|false|false|11px|29px|23px|17px")
        #expect(page.diagnostics == [.resourceLoadFailure])
    }
}

private final class StyleMIMEProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let result: (status: Int, headers: [String: String], source: String) =
            switch url.path {
            case "/css":
                (
                    200, ["Content-Type": #"Text/CSS; charset=UTF-8; note="a,text/html;""#],
                    "p { height: 11px }"
                )
            case "/missing-type":
                (200, [:], "p { padding-left: 23px }")
            case "/invalid-type":
                (200, ["Content-Type": #""null""#], "p { padding-right: 17px }")
            case "/markup.css":
                (200, ["Content-Type": "text/html"], "p { height: 71px }")
            case "/redirect":
                (302, ["Location": "/final", "Content-Type": "text/css"], "")
            case "/final":
                (200, ["Content-Type": "text/css, text/plain"], "p { width: 53px }")
            case "/nosniff":
                (200, ["X-Content-Type-Options": "nosniff"], "p { padding-left: 97px }")
            default:
                (404, [:], "")
            }
        let response = HTTPURLResponse(
            url: url,
            statusCode: result.status,
            httpVersion: "HTTP/1.1",
            headerFields: result.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(result.source.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
