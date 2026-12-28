import ConformanceSupport
import Foundation
import Networking
import Testing

@testable import Web

@Suite("XMLHttpRequest document bodies and MIME overrides", .serialized)
struct XMLHttpRequestDocumentAndConformanceTests {
    @Test func serializesHTMLAndXMLDocumentBodiesWithUTF8ContentTypes() async throws {
        try await withLoopbackServer { line, headers, body in
            let type = headers["content-type"] ?? ""
            if line.hasPrefix("POST /html ") {
                let valid =
                    type == "text/html;charset=UTF-8"
                    && body.contains("<div id=\"html-marker\">caf\u{00e9}</div>")
                return (valid ? "200 OK" : "400 Bad Request", valid ? "html" : "html:\(type)")
            }
            if line.hasPrefix("POST /xml ") {
                let valid =
                    type == "application/xml;charset=UTF-8"
                    && body.contains("<item>café</item>")
                return (valid ? "200 OK" : "400 Bad Request", valid ? "xml" : "xml:\(type)")
            }
            if line.hasPrefix("POST /author ") {
                let valid =
                    type == "application/custom;charset=UTF-8"
                    && body.contains("<item>café</item>")
                return (valid ? "200 OK" : "400 Bad Request", valid ? "author" : "author:\(type)")
            }
            if line.hasPrefix("GET /reentrant "), body.isEmpty, type.isEmpty {
                return ("200 OK", "reentrant")
            }
            return ("404 Not Found", "missing")
        } run: { url in
            let session = BrowserSession()
            let page = Page(
                html: """
                    <title>pending</title>
                    <div id="html-marker">café</div>
                    <script>
                    const post = (path, body, header) => new Promise(resolve => {
                      const x = new XMLHttpRequest();
                      x.open("POST", path);
                      if (header) x.setRequestHeader("Content-Type", header);
                      x.onload = () => resolve(`${x.status}:${x.responseText}`);
                      x.send(body);
                    });
                    (async () => {
                      const xml = new DOMParser().parseFromString("<item>café</item>", "application/xml");
                      document.title = [
                        await post("/html", document),
                        await post("/xml", xml),
                        await post("/author", xml, "application/custom;charset=ISO-8859-1"),
                        await new Promise(resolve => {
                          const x = new XMLHttpRequest();
                          x.open("POST", "/discarded");
                          x.onload = () => resolve(`${x.status}:${x.responseText}`);
                          x.send({toString() { x.open("GET", "/reentrant"); return "discarded"; }});
                        })
                      ].join("|");
                    })().catch(error => document.title = error.name);
                    </script>
                    """,
                url: url
            )
            defer { page.close() }
            try await page.prepare(session: session)
            try await waitForResult(on: page, session: session)
            #expect(page.title == "200:html|200:xml|200:author|200:reentrant")
            #expect(page.diagnostics.isEmpty)
        }
    }

    @Test func usesTheOverrideMIMEForBlobResponsesAndSortsResponseHeaders() async throws {
        try await withLoopbackServer { line, _, _ in
            guard line.hasPrefix("GET /response ") else { return ("404 Not Found", "missing") }
            return (
                "200 OK\r\nX-Zebra: z\r\nAlpha: a\r\nX_Name: n\r\nXalpha: x\r\nMiddle: m\r\nContent-Type: text/plain;charset=ISO-8859-1",
                "ok"
            )
        } run: { url in
            let session = BrowserSession()
            let page = Page(
                html: """
                    <title>pending</title>
                    <script>
                    const x = new XMLHttpRequest();
                    x.open("GET", "/response");
                    x.responseType = "blob";
                    x.overrideMimeType("Application/X-Override; Charset=US-ASCII; level=1");
                    x.onload = () => {
                      const headers = x.getAllResponseHeaders();
                      const ordered = ["alpha:", "content-type:", "middle:", "x-zebra:", "xalpha:", "x_name:"].every((name, i, names) =>
                        i === 0 || headers.indexOf(names[i - 1]) < headers.indexOf(name));
                      document.title = `${x.response.type}|${ordered}`;
                    };
                    x.send();
                    </script>
                    """,
                url: url
            )
            defer { page.close() }
            try await page.prepare(session: session)
            try await waitForResult(on: page, session: session)
            #expect(page.title == "application/x-override;charset=US-ASCII;level=1|true")
            #expect(page.diagnostics.isEmpty)
        }
    }

    @Test func fallsBackToOctetStreamForAnUnparseableOverrideMIME() async throws {
        try await withLoopbackServer { _, _, _ in
            ("200 OK\r\nContent-Type: text/plain", "ok")
        } run: { url in
            let session = BrowserSession()
            let page = Page(
                html: """
                    <title>pending</title>
                    <script>
                    const x = new XMLHttpRequest();
                    x.open("GET", "/");
                    x.responseType = "blob";
                    x.overrideMimeType("not a MIME type");
                    x.onload = () => document.title = x.response.type;
                    x.send();
                    </script>
                    """,
                url: url
            )
            defer { page.close() }
            try await page.prepare(session: session)
            try await waitForResult(on: page, session: session)
            #expect(page.title == "application/octet-stream")
            #expect(page.diagnostics.isEmpty)
        }
    }
}
