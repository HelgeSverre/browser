import Foundation
import Graphics
import Networking
import Synchronization
import Testing
import Web

@Suite("Linked stylesheet CSSOM", .serialized)
struct LinkedStyleSheetTests {
    @Test("Deferred edits and removals precede style reads and diagnostics", arguments: [false, true])
    func deferredStyleChanges(readDuringScript: Bool) async throws {
        let page = try await prepareLinks(
            """
            <link id=removed rel=stylesheet href="/warning.css">
            <style>p { inline-unknown: 1 }</style>
            <link id=edited rel=stylesheet href="/direct.css">
            <link rel=stylesheet href="/warning.css">
            <p>sample</p>
            <script type=module>
              document.getElementById('removed').remove();
              document.getElementById('edited').sheet.insertRule('p { height: 23px }');
              const read = () => getComputedStyle(document.querySelector('p')).height;
              console.log('edited');
              document.title = \(readDuringScript ? "read()" : "'pending'");
              window.addEventListener('load', () => { document.title += '|' + read(); });
            </script>
            """
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == (readDuringScript ? "23px|23px" : "pending|23px"))
        let entries = page.console.snapshot
        #expect(
            entries.map(\.text) == [
                "edited", "Unsupported CSS property: inline-unknown",
                "Unsupported CSS property: linked-unknown",
            ]
        )
        #expect(
            entries.last?.position
                == .init(
                    address: "https://origin.example.test/warning.css",
                    line: 1,
                    column: 5
                )
        )
    }

    @Test func linkedStyleSheetTimingFollowsTheFetch() async throws {
        let page = try await prepareLinks(
            """
            <style>p { color: red }</style>
            <link rel=stylesheet href="/same-redirect.css">
            <link rel=stylesheet href="/same-redirect.css">
            <script>
              const resources = () => performance.getEntriesByType("resource");
              const early = resources();
              window.onload = () => {
                const loaded = resources();
                const sheet = document.createElement("link");
                sheet.rel = "stylesheet";
                sheet.href = "https://other.example.test/opaque.css";
                sheet.onload = () => {
                  const entries = resources(), [first, last] = entries;
                  document.title = [early.length, loaded.length, entries.length,
                    first === early[0] && first === loaded[0], first?.initiatorType,
                    first?.name === document.querySelector("link").href, first?.responseStatus,
                    first?.decodedBodySize > 0, first?.startTime <= first?.responseEnd,
                    first?.renderBlockingStatus, last?.initiatorType, last?.name === sheet.href,
                    last?.responseStatus, last?.decodedBodySize, last?.renderBlockingStatus].join("|");
                };
                document.head.appendChild(sheet);
              };
            </script>
            """
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "1|1|2|true|link|true|200|true|true|blocking|link|true|0|0|non-blocking")
    }

    @Test("Stylesheet requests prefer CSS through redirects")
    func stylesheetRequestsPreferCSS() async throws {
        _ = try await prepareLinks(
            """
            <link rel=stylesheet href="/direct.css">
            <link rel=stylesheet href="/same-redirect.css">
            <link rel=stylesheet crossorigin href="https://other.example.test/opaque.css">
            """
        )

        let accepts = LinkedSheetProtocol.accepts.withLock { $0 }
        #expect(accepts["origin.example.test/direct.css"] == "text/css,*/*;q=0.1")
        #expect(accepts["origin.example.test/same-redirect.css"] == "text/css,*/*;q=0.1")
        #expect(accepts["origin.example.test/same-final.css"] == "text/css,*/*;q=0.1")
        #expect(accepts["other.example.test/opaque.css"] == "text/css,*/*;q=0.1")
    }

    @Test func lateRealmSeesNonMatchingStyleSheetTiming() async throws {
        let page = try await prepareLinks(
            "<link rel=stylesheet href='/direct.css' media=print>",
            beforeDelivery: """
                const entry = performance.getEntriesByType("resource")[0];
                document.title = entry?.initiatorType + "/" + entry?.renderBlockingStatus;
                """
        )
        #expect(page.title == "link/non-blocking")
    }

    @Test func insertedStylesApplyBeforeLoadAndInDocumentOrder() async throws {
        let page = try await prepareLinks(
            """
            <base href="/folder/">
            <link rel=modulepreload href="ignored.js">
            <style>p { color: green }</style><p>sample</p>
            <script>
              const preload = document.querySelector("link");
              const link = document.createElement("link");
              link.rel = "stylesheet";
              link.href = "../direct.css";
              document.head.insertBefore(link, document.querySelector("style"));
              document.title = [preload.rel, preload.href, link.getAttribute("href")].join("|");
              link.addEventListener("load", () => {
                const p = document.querySelector("p");
                document.title += "|" + (link.sheet === document.styleSheets[0]) + "|" + getComputedStyle(p).color;
                Promise.resolve().then(() => document.title += "|settled");
              });
              window.addEventListener("load", () => document.title += "|window");
            </script>
            """
        )
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "modulepreload|https://origin.example.test/folder/ignored.js|../direct.css|true|rgb(0, 128, 0)|settled|window"
        )
        #expect(LinkedSheetProtocol.requests.withLock { $0 } == ["origin.example.test/direct.css"])
    }

    @Test func stylesheetChangesOnlyNotifyCurrentLinks() async throws {
        let page = try await prepareLinks(
            """
            <p>sample</p><script>
              const removed = document.createElement("link");
              removed.setAttribute("rel", "stylesheet");
              removed.setAttribute("href", "discard.css");
              document.head.append(removed);
              removed.remove();
              const link = document.createElement("link");
              document.head.appendChild(link);
              link.setAttribute("rel", "stylesheet");
              link.setAttribute("href", "obsolete.css");
              link.setAttribute("href", "missing.css");
              document.title = "start";
              link.onerror = () => {
                document.title += "|error:" + (link.sheet === null);
                link.href = "direct.css";
              };
              link.onload = () => {
                const p = document.querySelector("p");
                document.title += "|load:" + getComputedStyle(p).color;
                link.rel = "modulepreload";
                document.title += "|" + (link.sheet === null);
              };
            </script>
            """
        )
        #expect(page.title == "start|error:true|load:rgb(255, 0, 0)|true")
        #expect(
            LinkedSheetProtocol.requests.withLock { $0 } == [
                "origin.example.test/missing.css", "origin.example.test/direct.css",
            ]
        )
    }

    @Test func replacingAnOutstandingSheetDiscardsItsCompletion() async throws {
        let page = try await prepareLinks(
            """
            <p>sample</p><script>
              const link = document.createElement("link");
              link.rel = "stylesheet";
              link.href = "direct.css";
              link.onload = () => document.title += "|" + link.sheet.href;
              link.onerror = () => document.title += "|error";
              document.title = "start";
              document.head.append(link);
            </script>
            """,
            beforeDelivery: """
                  document.querySelector("link").href = "same-redirect.css";
                """
        )
        #expect(page.title == "start|https://origin.example.test/same-final.css")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func stylePolicyRejectsLinksCreatedAfterWindowLoad() async throws {
        let page = try await prepareLinks(
            """
            <meta http-equiv="Content-Security-Policy" content="style-src 'none'">
            <script>
              window.onload = () => {
                document.title = "ready";
                const link = document.createElement("link");
                link.rel = "stylesheet";
                link.href = "direct.css";
                link.onerror = () => document.title += "|denied";
                document.head.append(link);
              };
            </script>
            """
        )
        #expect(page.title == "ready|denied")
        #expect(LinkedSheetProtocol.requests.withLock { $0.isEmpty })
    }

    private func prepareLinks(_ html: String, beforeDelivery: String? = nil) async throws -> Page {
        LinkedSheetProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LinkedSheetProtocol.self]
        let session = BrowserSession(configuration: configuration)
        let page = Page(html: html, url: URL(string: "https://origin.example.test/document")!)
        try await page.prepare(session: session)
        if let beforeDelivery {
            _ = try await page.evaluateConsole(beforeDelivery, in: page.console, session: session)
        }
        try await drainImports(on: page, session: session)
        #expect(!page.isLoadPending)
        return page
    }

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

    @Test func optInAppliesOnlyToLaterLinksAndRespectsDocumentOrigin() async throws {
        let log = NetworkLog()
        log.isRecording = true
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LinkedSheetProtocol.self]
        let session = BrowserSession(configuration: configuration)
        let page = Page(
            html: """
                <head>
                <link rel=stylesheet href="/direct.css">
                <meta http-equiv=accept-ch content="Sec-CH-UA-Arch">
                <link rel=stylesheet href="/same-redirect.css">
                <base href="https://other.example.test/">
                <link rel=stylesheet href="opaque.css">
                </head>
                """,
            url: URL(string: "https://origin.example.test/document")!
        )
        defer { page.close() }
        try await page.prepare(session: session, networkLog: log)
        let requests = log.snapshot.filter { $0.kind == .styleSheet }
        #expect(requests.count == 4)
        for request in requests {
            let optedIn =
                request.address.hasSuffix("/same-redirect.css")
                || request.address.hasSuffix("/same-final.css")
            #expect((request.requestHeaders["sec-ch-ua-arch"] != nil) == optedIn)
            #expect(request.requestHeaders["sec-ch-ua"] != nil)
        }
    }
}

private final class LinkedSheetProtocol: URLProtocol, @unchecked Sendable {
    static let requests = Mutex<[String]>([])
    static let accepts = Mutex<[String: String]>([:])

    static func reset() {
        requests.withLock { $0.removeAll() }
        accepts.withLock { $0.removeAll() }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let path = (url.host ?? "") + url.path
        Self.requests.withLock { $0.append(path) }
        if let accept = request.value(forHTTPHeaderField: "Accept") {
            Self.accepts.withLock { $0[path] = accept }
        }
        let response: HTTPURLResponse
        let data: Data
        switch (url.host, url.path) {
        case ("origin.example.test", "/warning.css"):
            response = httpResponse(url, status: 200)
            data = Data("p { linked-unknown: 1 }".utf8)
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
            response = httpResponse(
                url,
                status: 200,
                headers: ["Access-Control-Allow-Origin": "https://origin.example.test"]
            )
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
