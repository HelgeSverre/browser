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
}
