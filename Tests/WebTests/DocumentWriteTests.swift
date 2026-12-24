import Foundation
import Graphics
import Layout
import Networking
import Testing
import Web

@Suite struct DocumentWriteTests {
    private let url = URL(string: "https://example.org/")!

    @Test func writesResumeTokenizationAndKeepLiveNodes() async throws {
        let page = Page(
            html: """
                <style>span { display: block; height: 11px }</style><div><script>
                  document.write('<span id="it');
                  document.write('em">', 2, ' &am');
                  const item = document.getElementById('item');
                  const text = item.firstChild;
                  item.setAttribute('data-state', 'live');
                  document.writeln('p; ', 3, '</span>');
                  if (text === item.firstChild && text.data === '2 & 3') document.title = 'ok';
                </script><i>after</i></div>
                """,
            url: url
        )
        let after = try #require(page.document.descendants.first { $0.tag == "i" })
        try await page.prepare(session: BrowserSession())

        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
        let container = try #require(after.parent)
        #expect(container.children.map(\.tag) == ["script", "span", "#text", "i"])
        #expect(container.children.last === after)
        #expect(container.children.first { $0.tag == "#text" }?.data == "\n")
        let item = try #require(container.children.first { $0["id"] == "item" })
        #expect(item["data-state"] == "live")
        #expect(item.textContent == "2 & 3")
        let result = page.layout(viewport: CGSize(width: 120, height: 80))
        #expect(result.frames[ObjectIdentifier(item)]?.height == 11)
    }

    @Test func headScriptWritesIntoBodyBeforeOriginalContent() async throws {
        let page = Page(
            html: #"""
                <head><script>
                  document.write('<b>first</b><script>document.write("<i id=inner")');
                  document.write('<\/script>>nested</i>');
                  document.write('<b>', document.getElementById('inner').textContent, '</b>');
                </script><script>document.write('<em>later</em>')</script></head><body><p>after</p></body>
                """#,
            url: url
        )
        try await page.prepare(session: BrowserSession())

        #expect(page.diagnostics.isEmpty)
        let body = try #require(page.document.descendants.first { $0.tag == "body" })
        #expect(body.children.map(\.tag) == ["b", "script", "i", "b", "script", "em", "p"])
        #expect(body.children.last { $0.tag == "b" }?.textContent == "nested")
    }

    @Test func currentScriptRestoresTheOuterElementThroughScriptCleanup() async throws {
        let page = Page(
            html: #"""
                <title></title><script id=outer>
                  document.write('<script id=inner>document.title += document.currentScript.id;<\/script>');
                  document.title += '/' + document.currentScript.id;
                  Promise.resolve().then(() => document.title += '/' + document.currentScript?.id);
                  window.onload = () => document.title += '/' + document.currentScript;
                </script>
                """#,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "inner/outer/outer/null")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func writtenExternalScriptPrecedesLaterWrittenAndOriginalScripts() async throws {
        let page = Page(
            html: #"""
                <title>start</title><script>
                  const external = document.createElement("script");
                  external.src = "data:text/javascript,document.title%2B%3D%271%27";
                  document.write(external.outerHTML);
                  const inline = document.createElement("script");
                  inline.text = 'if (1 < 2 && 3 > 2) document.title += "2"';
                  document.write(inline.outerHTML);
                </script><script>document.title += '3'</script>
                """#,
            url: url
        )
        try await page.prepare(session: BrowserSession())

        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "start123")
    }

    @Test(
        "A blocking script's event handler writes at the insertion point",
        arguments: [
            "onload='add()' src='data:text/javascript,'",
            "onerror='add()' src='blob:https://example.test/none'",
        ]
    )
    func scriptEventHandlersWriteAtTheInsertionPoint(attributes: String) async throws {
        let page = Page(
            html: #"""
                <title>start</title><script>
                  function add() { document.write('<b></b><script>document.title += "1"<\/script>'); }
                </script><body><script \#(attributes)></script><i></i><script>document.title += '2'</script>
                """#,
            url: url
        )
        try await page.prepare(session: BrowserSession())

        #expect(page.title == "start12")
        #expect(page.document.descendants.map(\.tag).filter { ["b", "i"].contains($0) } == ["b", "i"])
    }

    @Test func parserWrittenScriptsUseTheCurrentPolicy() async throws {
        let page = Page(
            html: #"""
                <head><title>safe</title><script>
                  document.write('<meta http-equiv="Content-Security-Policy" content="script-src \'none\'">');
                  document.write('<script>document.title="unexpected"<\/script>');
                </script></head>
                """#,
            url: url
        )
        try await page.prepare(session: BrowserSession())

        #expect(page.title == "safe")
        #expect(page.diagnostics == [.scriptPolicyRejected])
    }

    @Test func nestedWritesAllowFollowingScriptsToRun() async throws {
        let page = Page(
            html: #"""
                <script>
                  let count = 0;
                  function again() { if (++count < 12) document.write('<script>again()<\/script>'); }
                  again();
                </script><script>document.title = 'done' + count</script>
                """#,
            url: url
        )
        try await page.prepare(session: BrowserSession())

        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "done12")
    }

    @Test func writesWithoutAnInsertionPointDoNotReplaceTheDocument() async throws {
        let page = Page(
            html: """
                <p>content</p><script>
                  setTimeout(() => {
                    try { document.write('<b>bad</b>'); }
                    catch (error) { document.title = error.name; }
                  }, 0);
                </script>
                """,
            url: url
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        _ = try await page.runDueTask(session: session)

        #expect(page.title == "InvalidStateError")
        #expect(page.document.descendants.first { $0.tag == "p" }?.textContent == "content")
        #expect(page.document.descendants.allSatisfy { $0.tag != "b" })
    }

    @Test func openReplacesADocumentWithClosedWrittenMarkup() async throws {
        let page = Page(
            html: #"""
                <title>pending</title><script>
                  const doc = document.implementation.createHTMLDocument("old");
                  const old = doc.documentElement;
                  const results = [doc.open() === doc, doc.childNodes.length];
                  doc.write('<!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 4.01 Transitional//EN">');
                  doc.writeln("<title>new</title><span>");
                  doc.write("<b>x</b>");
                  doc.close();
                  results.push(doc.childNodes.length, doc.doctype.publicId, doc.compatMode,
                    doc.title, doc.body.firstChild.localName, doc.body.textContent === "\nx", !old.parentNode);
                  doc.write("<p>implicit</p>");
                  doc.close();
                  results.push(doc.compatMode, doc.body.innerHTML, doc.doctype === null);
                  const xml = document.implementation.createDocument(null, "root");
                  try { xml.open(); results.push("opened"); } catch (error) { results.push(error.name); }
                  document.title = results.join("|");
                </script>
                """#,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "true|0|2|-//W3C//DTD HTML 4.01 Transitional//EN|CSS1Compat|new|span|true|true"
                + "|BackCompat|<p>implicit</p>|true|InvalidStateError"
        )
    }

    @Test(arguments: [false, true])
    func framesDocumentRestylesAfterWritesAndStyleTextChanges(dynamic: Bool) async throws {
        let session = BrowserSession()
        let page = Page(
            html: #"""
                <title>pending</title><body>\#(dynamic ? "" : "<iframe srcdoc='<script></script>'></iframe>")<script>
                  const frame = document.querySelector("iframe") || document.createElement("iframe");
                  frame.onload = () => setTimeout(() => {
                    const doc = frame.contentDocument;
                    doc.open();
                    doc.write("<style>img { height: 10px; }</style><img alt='' src='data:image/gif;base64,"
                      + "R0lGODlhAQABAID/AMDAwAAAACH5BAEAAAAALAAAAAABAAEAAAICRAEAOw=='>");
                    doc.close();
                    const image = doc.images[0];
                    let tries = 0;
                    const measure = () => {
                      if (!image.complete && ++tries < 50) { setTimeout(measure, 10); return; }
                      const heights = [image.height, image.naturalHeight, image.offsetHeight, image.getBoundingClientRect().height];
                      doc.styleSheets[0].ownerNode.firstChild.data = "img { height: 20px; }";
                      heights.push(image.height);
                      doc.styleSheets[0].ownerNode.firstChild.appendData(" img { height: 30px; }");
                      heights.push(image.height);
                      doc.styleSheets[0].ownerNode.appendChild(doc.createTextNode("img { height: 40px; }"));
                      heights.push(image.height);
                      const rules = doc.styleSheets[0].cssRules;
                      doc.styleSheets[0].insertRule("img { height: 50px; }", rules.length);
                      heights.push(image.height, rules.length, doc.styleSheets[0].href === null);
                      const style = doc.styleSheets[0].ownerNode;
                      const snapshot = style.textContent;
                      style.firstChild.data = "img { height: 25px; }";
                      style.removeChild(style.lastChild);
                      style.firstChild.data = snapshot;
                      heights.push(image.height, doc.styleSheets[0].cssRules.length);
                      document.title = heights.join();
                    };
                    setTimeout(measure, 10);
                  }, 0);
                  if (!frame.parentNode) {
                    frame.srcdoc = "";
                    document.body.appendChild(frame);
                  }
                </script>
                """#,
            url: url
        )
        defer { page.close() }
        let size = CGSize(width: 800, height: 600)
        try await page.prepare(session: session, viewport: .init(size: size))
        var layout: LayoutEngine? = page.makeLayout(viewport: size)
        _ = layout?.paint(scroll: 0)
        while page.nextTaskDeadline != nil {
            if let update = try await page.runDueTask(session: session), update.applyLayout(to: &layout) {
                if layout == nil { layout = page.makeLayout(viewport: size) }
                _ = layout?.paint(scroll: 0)
            }
        }
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "10,1,10,10,20,30,40,50,4,true,40,3")
    }

    @Test func documentStreamSharesBufferAcrossRealmsAndFollowsScriptingFlag() async throws {
        let session = BrowserSession()
        let page = Page(
            html: #"""
                <title>pending</title>
                <iframe id="scripted" srcdoc="<script>window.finish = () => { document.write('<p>shared</p><noscript><b>raw</b></noscript>'); document.close(); };</script>"></iframe>
                <iframe id="sandboxed" sandbox="allow-same-origin" srcdoc="<p>old</p>"></iframe>
                <script>
                  window.onload = () => {
                    const scripted = document.getElementById("scripted");
                    const finish = scripted.contentWindow.finish;
                    scripted.contentDocument.open();
                    scripted.contentDocument.write("<p>open</p>");
                    finish();
                    const sandboxed = document.getElementById("sandboxed").contentDocument;
                    sandboxed.open();
                    sandboxed.write("<noscript><b id='fallback'>shown</b></noscript>");
                    sandboxed.close();
                    document.title = [
                      scripted.contentDocument.body.firstChild.textContent,
                      scripted.contentDocument.body.children[1].textContent,
                      scripted.contentDocument.querySelector("noscript b") === null,
                      sandboxed.querySelector("noscript b")?.textContent
                    ].join("|");
                  };
                </script>
                """#,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session)
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "open|shared|true|shown")
    }

    @Test func completedFrameDocumentStreamDispatchesReadinessAndLoadOnce() async throws {
        let session = BrowserSession()
        let page = Page(
            html: #"""
                <iframe srcdoc="<p>initial</p>"></iframe>
                <script>
                  window.onload = () => setTimeout(() => {
                    const frame = document.querySelector("iframe");
                    const doc = frame.contentDocument;
                    const events = [];
                    doc.addEventListener("readystatechange", () => events.push(doc.readyState));
                    doc.addEventListener("DOMContentLoaded", () => events.push("DCL"));
                    frame.contentWindow.addEventListener("load", () => events.push("load"));
                    doc.open();
                    events.push(doc.readyState);
                    doc.write("<body><p>replacement</p></body>");
                    doc.close();
                    doc.close();
                    setTimeout(() => {
                      document.title = [doc.body.textContent, ...events, doc.readyState].join("|");
                    }, 0);
                  }, 0);
                </script>
                """#,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session)
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "replacement|loading|loading|interactive|DCL|complete|load|complete")
    }
}
