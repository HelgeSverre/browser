import ConformanceSupport
import Foundation
import Networking
import Testing

@testable import Web

@Suite("XMLHttpRequest document bodies and MIME overrides", .serialized)
struct XMLHttpRequestDocumentAndConformanceTests {
    @Test func decodesDataURLsWithoutMakingANetworkRequest() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <title>pending</title>
                <script>
                function read(url, charset, binary = false) {
                  return new Promise(resolve => {
                    const x = new XMLHttpRequest();
                    x.open("GET", url);
                    if (charset) x.overrideMimeType("text/plain; charset=" + charset);
                    if (binary) x.responseType = "arraybuffer";
                    x.onload = () => resolve(binary ? new Uint8Array(x.response).join(",") : x.responseText);
                    x.onerror = () => resolve("error");
                    x.send();
                  });
                }
                Promise.all([
                  read("data:text/plain,%80#ignored", "windows-1252"),
                  read("data:text/plain,%C3%B1", "UTF-7"),
                  read("data:text/plain,%FF%FE%41%00", "iso-2022-cn"),
                  read("data:text/plain,xyz", "HZ-gb-2312"),
                  read("data:text/plain;charset=replacement,"),
                  read("data:application/octet-stream;base64,AP8=", null, true)
                ]).then(values => document.title = values.join("|"), e => document.title = e.name);
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session, policyHeaders: ["connect-src data:"])
        try await waitForResult(on: page, session: session)
        #expect(page.title == "€|ñ|A|\u{FFFD}||0,255")
        #expect(page.diagnostics.isEmpty)
    }

    @Test(arguments: ["connect-src data:", "connect-src 'none'"])
    func localRequestsRespectPolicyAndCanBeAborted(_ policy: String) async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <title>pending</title>
                <script>
                function read(url, abortAt) {
                  return new Promise(resolve => {
                    const x = new XMLHttpRequest(), log = [];
                    x.open("GET", url);
                    x.onreadystatechange = () => { if (x.readyState === abortAt) x.abort(); };
                    for (const type of ["error", "abort", "load"]) {
                      x.addEventListener(type, () => log.push(type + x.status));
                    }
                    x.onloadend = () => resolve(log.join(" "));
                    x.send();
                    log.push("sent");
                    if (abortAt === 1) x.abort();
                  });
                }
                Promise.all([read("data:,x", 1), read("data:,y", 2), read("data:;base64,?")])
                  .then(values => document.title = values.join("|"), e => document.title = e.name);
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session, policyHeaders: [policy])
        try await waitForResult(on: page, session: session)
        let second = policy == "connect-src data:" ? "abort0" : "error0"
        #expect(page.title == "sent abort0|sent \(second)|sent error0")
        #expect(page.diagnostics.isEmpty)
    }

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
