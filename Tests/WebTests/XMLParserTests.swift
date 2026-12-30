import Foundation
import Networking
import Testing

@testable import DOM
@testable import Web

@Suite("XML parser, XHR responseXML, and worker XHR", .serialized)
struct XMLParserTests {
    private let pageURL = URL(string: "https://xml.example.test/dir/page")!

    private func waitForTitle(_ page: Page, _ expected: String, session: BrowserSession) async throws {
        try await waitForResult(on: page, session: session) {
            $0.title == expected || !$0.diagnostics.isEmpty
        }
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == expected)
    }

    private func runScript(_ script: String, session: BrowserSession? = nil) async throws -> String {
        let activeSession = session ?? XMLTestTransport.session()
        let page = Page(html: "<script>\(script)</script>", url: pageURL)
        defer { page.close() }
        try await page.prepare(session: activeSession)
        try await waitForResult(on: page, session: activeSession) {
            $0.title != pageURL.absoluteString && !$0.title.isEmpty || !$0.diagnostics.isEmpty
        }
        #expect(page.diagnostics.isEmpty)
        return page.title
    }

    @Test func domParserParsesNamespacedXMLWithCasePreservation() async throws {
        let result = try await runScript(
            #"""
            const xml = [
              '<?xml version="1.0" encoding="UTF-8"?>',
              '<!DOCTYPE Capabilities>',
              '<!-- header -->',
              '<Capabilities xmlns="http://example.org/cap" xmlns:meta="http://example.org/meta" version="1.0">',
              '  <meta:Title xml:lang="en">Sample &amp; Map &lt;1&gt; &quot;A&quot; &apos;B&apos; &#65; &#x42;</meta:Title>',
              '  <Layer id="L1">',
              '    <Identifier>base</Identifier>',
              '    <Summary><![CDATA[x < y & z > w]]></Summary>',
              '    <!-- note -->',
              '    <?proc key="val"?>',
              '  </Layer>',
              '</Capabilities>'
            ].join("\r\n");
            const doc = new DOMParser().parseFromString(xml, "application/xml");
            const root = doc.documentElement;
            const title = doc.getElementsByTagName("meta:Title")[0];
            const titleNS = doc.getElementsByTagNameNS("http://example.org/meta", "Title")[0];
            const titleAnyNS = doc.getElementsByTagNameNS("*", "Title")[0];
            const capAll = doc.getElementsByTagNameNS("http://example.org/cap", "*");
            const layer = doc.querySelector("Layer");
            const ident = doc.querySelector("Identifier");
            const summary = doc.querySelector("Summary");
            const cdata = summary.firstChild;
            const comment = Array.from(layer.childNodes).find(n => n.nodeType === 8);
            const pi = Array.from(layer.childNodes).find(n => n.nodeType === 7);
            const checks = [
              doc instanceof XMLDocument,
              doc.contentType === "application/xml",
              doc.doctype !== null && doc.doctype.name === "Capabilities",
              doc.childNodes[0] === doc.doctype && doc.childNodes[1].nodeType === 8,
              root.tagName === "Capabilities",
              root.localName === "Capabilities",
              root.prefix === null,
              root.namespaceURI === "http://example.org/cap",
              root.getAttribute("version") === "1.0",
              root.getAttributeNode("version").namespaceURI === null,
              title === titleNS && title === titleAnyNS,
              title.prefix === "meta",
              title.localName === "Title",
              title.tagName === "meta:Title",
              title.namespaceURI === "http://example.org/meta",
              title.getAttributeNS("http://www.w3.org/XML/1998/namespace", "lang") === "en",
              title.textContent === "Sample & Map <1> \"A\" 'B' A B",
              capAll.length === 4,
              doc.getElementsByTagName("Layer").length === 1,
              doc.getElementsByTagName("layer").length === 0,
              layer !== null && layer.getAttribute("id") === "L1",
              doc.querySelector("layer") === null,
              doc.querySelectorAll("Layer").length === 1,
              ident !== null && ident.textContent === "base",
              doc.querySelector("Title") === title,
              cdata.nodeType === 4 && cdata.data === "x < y & z > w" && summary.textContent === "x < y & z > w",
              comment !== undefined && comment.data.trim() === "note",
              pi !== undefined && pi.target === "proc" && pi.data === 'key="val"',
              layer.children.length === 2
            ];
            document.title = checks.every(Boolean) ? "passed" : checks.map((v, i) => v ? "" : i).filter(Boolean).join(",");
            """#
        )
        #expect(result == "passed")
    }

    @Test func domParserSupportsAllXMLMIMETypesAndLateNamespaceDeclarations() async throws {
        let result = try await runScript(
            #"""
            const p = new DOMParser();
            const textDoc = p.parseFromString('<ns:Item ns:k="v" xmlns:ns="http://example.org/ns"/>', "text/xml");
            const svgDoc = p.parseFromString('<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink"><use xlink:href="#a"/></svg>', "image/svg+xml");
            const xhtmlDoc = p.parseFromString('<html xmlns="http://www.w3.org/1999/xhtml"><body><Div>ok</Div></body></html>', "application/xhtml+xml");
            const use = svgDoc.querySelector("use");
            const divUpper = xhtmlDoc.getElementsByTagName("Div")[0];
            const checks = [
              textDoc instanceof XMLDocument && textDoc.contentType === "text/xml",
              textDoc.documentElement.namespaceURI === "http://example.org/ns",
              textDoc.documentElement.getAttributeNS("http://example.org/ns", "k") === "v",
              svgDoc instanceof XMLDocument && svgDoc.contentType === "image/svg+xml",
              svgDoc.documentElement.namespaceURI === "http://www.w3.org/2000/svg",
              use !== null && use.namespaceURI === "http://www.w3.org/2000/svg",
              use.getAttributeNS("http://www.w3.org/1999/xlink", "href") === "#a",
              xhtmlDoc instanceof XMLDocument && xhtmlDoc.contentType === "application/xhtml+xml",
              xhtmlDoc.documentElement.namespaceURI === "http://www.w3.org/1999/xhtml",
              divUpper !== undefined && divUpper.tagName === "Div" && xhtmlDoc.getElementsByTagName("div").length === 0
            ];
            document.title = checks.every(Boolean) ? "passed" : checks.map((v, i) => v ? "" : i).filter(Boolean).join(",");
            """#
        )
        #expect(result == "passed")
    }

    @Test func domParserReturnsParserErrorDocumentForMalformedXML() async throws {
        let result = try await runScript(
            #"""
            const p = new DOMParser();
            const badInputs = [
              "",
              "<root>",
              "<Root></root>",
              "<unbound:Tag/>",
              '<a x="1" x="2"/>',
              "<a xmlns:p=''/>",
              "<a>&unknown;</a>",
              "<a/><b/>",
              "<a>]]></a>",
              "<a><!-- bad -- comment --></a>",
              "<a x='1'y='2'/>",
              "<a xmlns:x='u' xmlns:y='u' x:k='1' y:k='2'/>"
            ];
            const ok = badInputs.every(input => {
              const doc = p.parseFromString(input, "text/xml");
              const err = doc.querySelector("parsererror");
              return doc instanceof XMLDocument && doc.contentType === "text/xml" &&
                doc.documentElement.tagName === "parsererror" &&
                err === doc.documentElement && err.textContent.length > 0;
            });
            document.title = ok ? "passed" : "failed";
            """#
        )
        #expect(result == "passed")
    }

    @Test(arguments: [true, false])
    func xmlNavigationUsesTheByteOrderMarkAndRejectsMalformedUTF16(littleEndian: Bool) throws {
        func parse(_ units: [UInt16], odd: Bool = false) throws -> Node {
            var data = Data()
            for unit in [0xFEFF] + units {
                let low = UInt8(truncatingIfNeeded: unit)
                let high = UInt8(unit >> 8)
                data.append(contentsOf: littleEndian ? [low, high] : [high, low])
            }
            if odd { data.append(0) }
            let response = Response(data: data, url: pageURL, status: 200, mimeType: "application/xml")
            let document = try #require(NavigatedDocument.nonHTML(for: response))
            #expect(document.documentCharset == (littleEndian ? "UTF-16LE" : "UTF-16BE"))
            return document
        }
        let valid = Array("<item>ñ🌱</item>".utf16)
        let root = try #require(parse(valid).children.first)
        #expect(root.tag == "item")
        #expect(root.textContent == "ñ🌱")
        let malformed = Array("<item>".utf16) + [0xD801] + Array("</item>".utf16)
        #expect(try parse(malformed).children.first?.tag == "parsererror")
        #expect(try parse(valid, odd: true).children.first?.tag == "parsererror")
    }

    @Test func xmlParserHandlesDeepNestingAndEntities() {
        let depth = 300
        let open = String(repeating: "<n>", count: depth)
        let close = String(repeating: "</n>", count: depth)
        let doc = XMLDocumentParser.parse("\(open)ok&#x21;\(close)", contentType: .xml)
        #expect(doc.firstElementChild?.tag == "n")
        #expect(doc.firstElementChild?.textContent == "ok!")
    }

    @Test func xhrParsesResponseXMLAndEnforcesResponseTypeRules() async throws {
        let session = XMLTestTransport.session()
        let result = try await runScript(
            #"""
            const load = (path, type, override) => new Promise(resolve => {
              const x = new XMLHttpRequest();
              x.open("GET", path);
              if (type !== null) x.responseType = type;
              if (override) x.overrideMimeType(override);
              x.onloadend = () => resolve(x);
              x.send();
            });
            Promise.all([
              load("caps.xml", "document"),
              load("item.xml", ""),
              load("page.html", "document"),
              load("page.html", ""),
              load("broken.xml", "document"),
              load("plain-xml.txt", "", "text/xml"),
              load("item.xml", "text"),
              load("untyped.xml", "")
            ]).then(([docXHR, defaultXHR, htmlDocXHR, htmlDefaultXHR, brokenXHR, overrideXHR, textXHR, untypedXHR]) => {
              let invalidState = false;
              try { textXHR.responseXML; } catch (e) { invalidState = e.name === "InvalidStateError"; }
              let docTextError = false;
              try { docXHR.responseText; } catch (e) { docTextError = e.name === "InvalidStateError"; }
              let overrideError = false;
              try { defaultXHR.overrideMimeType("text/plain"); } catch (e) { overrideError = e.name === "InvalidStateError"; }
              const capsDoc = docXHR.responseXML;
              const checks = [
                docXHR.responseType === "document",
                capsDoc instanceof XMLDocument && capsDoc === docXHR.response && capsDoc === docXHR.responseXML,
                capsDoc.getElementsByTagNameNS("http://example.org/meta", "Title")[0].textContent === "Map",
                docTextError,
                defaultXHR.responseType === "",
                defaultXHR.response === defaultXHR.responseText && defaultXHR.responseText.includes("<Item>"),
                defaultXHR.responseXML instanceof XMLDocument && defaultXHR.responseXML.contentType === "text/xml",
                defaultXHR.responseXML.querySelector("Value").textContent === "42",
                htmlDocXHR.responseXML instanceof Document && !(htmlDocXHR.responseXML instanceof XMLDocument),
                htmlDocXHR.responseXML.querySelector("p").textContent === "hello",
                htmlDefaultXHR.responseXML === null,
                brokenXHR.responseXML === null && brokenXHR.response === null,
                overrideXHR.responseXML instanceof XMLDocument,
                overrideXHR.responseXML.querySelector("Note").textContent === "overridden",
                overrideError,
                invalidState,
                untypedXHR.responseXML instanceof XMLDocument && untypedXHR.responseXML.documentElement.tagName === "Root"
              ];
              document.title = checks.every(Boolean) ? "passed" : checks.map((v, i) => v ? "" : i).filter(Boolean).join(",");
            });
            """#,
            session: session
        )
        #expect(result == "passed")
    }

    @Test(arguments: ["classic", "blob"])
    func dedicatedWorkerCanUseXMLHttpRequest(_ kind: String) async throws {
        let session = XMLTestTransport.session()
        let setup =
            kind == "classic"
            ? "const w = new Worker('xhr-worker.js');"
            : #"""
            const code = `
              const fetchXHR = (url, type) => new Promise(resolve => {
                const x = new XMLHttpRequest();
                x.open("GET", url);
                if (type) x.responseType = type;
                x.onload = () => resolve(x);
                x.send();
              });
              Promise.all([
                fetchXHR("https://xml.example.test/dir/note.txt", "text"),
                fetchXHR("https://xml.example.test/dir/data.json", "json"),
                fetchXHR("https://xml.example.test/dir/bytes.bin", "arraybuffer")
              ]).then(([t, j, b]) => {
                const prev = t.responseType;
                t.responseType = "document";
                const ok = !("responseXML" in t) && t.responseType === prev &&
                  t.status === 200 && t.responseText === "hello worker" &&
                  t.getResponseHeader("X-Tag") === "worker" &&
                  t.getAllResponseHeaders().includes("x-tag: worker") &&
                  j.response.count === 3 &&
                  new Uint8Array(b.response)[0] === 9 && new Uint8Array(b.response)[1] === 7;
                postMessage(ok ? "passed" : "failed");
              });
            `;
            const w = new Worker(URL.createObjectURL(new Blob([code], {type: "text/javascript"})));
            """#
        let page = Page(
            html: "<script>\(setup)\nw.onmessage = e => document.title = e.data;</script>",
            url: pageURL
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await waitForTitle(page, "passed", session: session)
    }
}

private final class XMLTestTransport: URLProtocol, @unchecked Sendable {
    static func session() -> BrowserSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [XMLTestTransport.self]
        return BrowserSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        var headers = ["Content-Type": "text/plain"]
        var body = ""
        var binary: Data?
        var status = 200

        switch url.path {
        case "/dir/caps.xml":
            headers["Content-Type"] = "application/xml; charset=utf-8"
            body =
                #"<Capabilities xmlns="http://example.org/cap" xmlns:meta="http://example.org/meta"><meta:Title>Map</meta:Title></Capabilities>"#
        case "/dir/item.xml":
            headers["Content-Type"] = "text/xml"
            body = "<Item><Value>42</Value></Item>"
        case "/dir/page.html":
            headers["Content-Type"] = "text/html"
            body = "<!DOCTYPE html><p>hello</p>"
        case "/dir/broken.xml":
            headers["Content-Type"] = "application/xml"
            body = "<Open><Close></Open>"
        case "/dir/plain-xml.txt":
            headers["Content-Type"] = "text/plain"
            body = "<Note>overridden</Note>"
        case "/dir/untyped.xml":
            headers = [:]
            body = "<Root/>"
        case "/dir/note.txt":
            headers["Content-Type"] = "text/plain"
            headers["X-Tag"] = "worker"
            body = "hello worker"
        case "/dir/data.json":
            headers["Content-Type"] = "application/json"
            body = #"{"count":3}"#
        case "/dir/bytes.bin":
            headers["Content-Type"] = "application/octet-stream"
            binary = Data([9, 7])
        case "/dir/xhr-worker.js":
            headers["Content-Type"] = "text/javascript"
            body = #"""
                const load = (path, type) => new Promise(resolve => {
                  const x = new XMLHttpRequest();
                  x.open("GET", path);
                  if (type) x.responseType = type;
                  x.onload = () => resolve(x);
                  x.send();
                });
                Promise.all([
                  load("note.txt", "text"),
                  load("data.json", "json"),
                  load("bytes.bin", "arraybuffer")
                ]).then(([t, j, b]) => {
                  const prev = t.responseType;
                  t.responseType = "document";
                  const ok = !("responseXML" in t) && t.responseType === prev &&
                    t.status === 200 && t.responseText === "hello worker" &&
                    t.getResponseHeader("X-Tag") === "worker" &&
                    t.getAllResponseHeaders().includes("x-tag: worker") &&
                    j.response.count === 3 &&
                    new Uint8Array(b.response)[0] === 9 && new Uint8Array(b.response)[1] === 7;
                  postMessage(ok ? "passed" : "failed");
                });
                """#
        default:
            status = 404
        }

        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: binary ?? Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
