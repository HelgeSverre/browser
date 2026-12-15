import Foundation
import Graphics
import Layout
import Networking
import Testing
import Web

@Suite struct PageTests {
    let origin = URL(string: "https://example.org/start")!

    @Test func scriptMutatesLayoutAndCookies() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>.active { height: 32px; background: #ff0000 }</style>
                <svg><title>Icon</title></svg><p id="greeting">Before</p>
                <script>
                  let p = document.getElementById('greeting');
                  p.className = 'active';
                  p.textContent = 'Hello ' + (2 + 2);
                  document.title = '  ' + p.textContent + '   test  ';
                  document.cookie = 'theme=dark; Path=/';
                </script>
                """, url: origin)
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "Hello 4 test")
        #expect(page.document.descendants.first { $0.tag == "svg" }?.textContent == "Icon")
        let node = try #require(page.document.descendants.first { $0["id"] == "greeting" })
        #expect(node.textContent == "Hello 4")
        let result = page.layout(viewport: CGSize(width: 400, height: 250))
        #expect(result.frames[ObjectIdentifier(node)]?.height == 32)
        #expect(
            result.displayList.commands.contains { command in
                if case .fill(_, let color, _) = command { return color == Color(1, 0, 0, 1) }
                return false
            })
        #expect(await session.documentCookie(for: origin) == "theme=dark")
    }

    @Test(arguments: [
        "<script type='application/json'>", "<script type='application/ld+json'>", "<script nomodule>",
    ])
    func nonExecutableScripts(_ opening: String) async throws {
        let page = Page(html: "<title>OK</title>" + opening + "document.title='bad'</script>", url: origin)
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "OK")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func diagnosticsUseRedactedCategoriesAndAllowLaterScripts() async throws {
        let page = Page(
            html: """
                <script type='module'>document.title='module'</script>
                <script>let malformed = ;</script>
                <script>missingCall()</script>
                <script type=" TEXT/JAVASCRIPT ">document.title='finished'</script>
                """, url: URL(string: "https://user:secret@example.org/path?token=value#private")!)
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "finished")
        #expect(page.diagnostics == [.unsupportedScript, .scriptSyntaxFailure, .scriptRuntimeFailure])
        let summary = try #require(page.diagnosticSummary)
        #expect(!summary.contains("secret"))
        #expect(!summary.contains("token"))
        #expect(!summary.contains("malformed"))
    }

    @Test func failedResourcesAreBoundedAndDoNotRevealTheirPaths() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let links = (0..<2).map { "<link rel='stylesheet' href='missing-\($0)?credential=private'>" }.joined()
        let page = Page(html: links, url: directory.appending(path: "index.html"))
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics == [.resourceLoadFailure])
        #expect(page.diagnosticSummary == PageDiagnostic.resourceLoadFailure.summary)
    }

    @Test func disabledScripts() async throws {
        let page = Page(html: "<title>safe</title><script>document.title='changed'</script>", url: origin)
        try await page.prepare(session: BrowserSession(), scripting: false)
        #expect(page.title == "safe")
    }

    @Test func metaPolicyAppliesToSubsequentScripts() async throws {
        let page = Page(
            html: """
                <script>document.title = 'before'</script>
                <meta http-equiv='Content-Security-Policy' content="DEFAULT-SRC 'none'">
                <script>document.title = 'blocked'</script><script>document.title = 'also blocked'</script>
                """, url: origin)
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "before")
        #expect(page.diagnostics == [.scriptPolicyRejected])
    }

    @Test(arguments: [true, false])
    func fallbackMarkupFollowsTheDocumentScriptingFlag(_ scripting: Bool) async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".html")
        defer { try? FileManager.default.removeItem(at: file) }
        try """
            <title>Static</title><body><noscript><a href="/plain">Alternative</a></noscript>
            <script>document.title = 'Dynamic';</script>
            """.write(to: file, atomically: true, encoding: .utf8)
        let page = try await Page.load(file, scripting: scripting)
        #expect(page.title == (scripting ? "Dynamic" : "Static"))
        let links = page.layout(viewport: CGSize(width: 300, height: 200)).links
        #expect(links.contains { $0.href == "/plain" } == !scripting)
    }

    @Test func cookieReadsApplyPolicyWithinOneScript() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <title>Initial</title>
                <script>
                    document.cookie = 'live=1; Path=/';
                    document.cookie = 'other=2; Domain=org';
                    document.cookie = 'hidden=3; Path=/admin';
                    document.cookie = 'forbidden=4; HttpOnly';
                    document.title = document.cookie;
                    document.cookie = 'live=; Max-Age=0; Path=/';
                    document.title = document.title + '/' + document.cookie;
                </script>
                """, url: origin)
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "live=1/")
        #expect(await session.documentCookie(for: origin).isEmpty)
        #expect(await session.documentCookie(for: URL(string: "https://example.org/admin")!) == "hidden=3")
    }

    @Test func styleSheetLinksAndMedia() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "p{height:42px}".write(
            to: directory.appending(path: "site.css"), atomically: true, encoding: .utf8)
        let page = Page(
            html: """
                <link rel="preload\tStyleSheet" as="style" href="site.css" media="(min-width: 360px)">
                <link rel="alternate stylesheet" href="other.css" title="Other">
                <link rel="stylesheet" disabled href="off.css">
                <link rel="preload" href="suggestion.css" as="style">
                <style media="print">p{height:100px}</style><p>Visible</p>
                """, url: directory.appending(path: "index.html"))
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        let paragraph = try #require(page.document.descendants.first { $0.tag == "p" })
        let identifier = ObjectIdentifier(paragraph)
        #expect(page.layout(viewport: CGSize(width: 360, height: 300)).frames[identifier]?.height == 42)
        #expect(page.layout(viewport: CGSize(width: 320, height: 300)).frames[identifier]?.height ?? 0 < 42)
    }

    @Test func embeddedStylesAndEncodedFragments() async throws {
        let page = Page(
            html: """
                <link rel="stylesheet" href="data:text/css,body%7Bmargin%3A0%7D%20section%7Bheight%3A137px%7D">
                <section></section><section id="letter é"></section><section></section>
                """, url: URL(string: "https://example.org/start#letter%20%C3%A9")!)
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        let target = try #require(page.document.descendants.first { $0["id"] != nil })
        let id = ObjectIdentifier(target)
        let viewport = CGSize(width: 380, height: 110)
        #expect(page.layout(viewport: viewport).frames[id]?.minY == 0)
        #expect(page.layout(viewport: viewport, scroll: 0).frames[id]?.minY == 137)
        #expect(page.scrollOffset(forFragment: "missing", viewport: viewport) == 0)
        #expect(page.scrollOffset(forFragment: "#letter%20%C3%A9", viewport: viewport) == 137)
        #expect(page.scrollOffset(forFragment: "letter é", viewport: CGSize(width: 380, height: 400)) == 11)
    }

    @Test func embeddedStylesRejectUnknownTypesAndCorruptBase64() async throws {
        let page = Page(
            html: """
                <link rel="stylesheet" href="data:application/json,h1%7Bcolor:red%7D">
                <link rel="stylesheet" href="data:text/css;base64,!!!!">
                <link rel="stylesheet" href="data:text/css;base64,Ym9keXt9">
                """, url: origin)
        try await page.prepare(session: BrowserSession())
        #expect(page.styles == "body{}\n")
        #expect(page.diagnostics == [.resourceLoadFailure])
    }

    @Test func resourceBoundaries() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(
            at: dir.appending(path: "site"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "site/index.html")
        try "body{color:red}".write(to: dir.appending(path: "private.css"), atomically: true, encoding: .utf8)
        try "body{color:blue}".write(
            to: dir.appending(path: "site/public.css"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            at: dir.appending(path: "site/alias.css"), withDestinationURL: dir.appending(path: "private.css"))
        let html = ["public.css", "alias.css", "../private.css", "https://example.org/global.css"].map {
            "<link rel='stylesheet' href='\($0)'>"
        }.joined()
        try html.write(to: file, atomically: true, encoding: .utf8)
        let page = try await Page.load(file)
        #expect(page.styles == "body{color:blue}\n")
        #expect(page.diagnostics == [.resourceLoadFailure])
    }

    @Test func linkHitTestingAfterScrolling() async throws {
        let page = Page(html: "<div style='height:300px'></div><a href='/path'>Click</a>", url: origin)
        try await page.prepare(session: BrowserSession())
        let size = CGSize(width: 300, height: 200)
        let first = try #require(page.layout(viewport: size).links.first)
        let second = try #require(page.layout(viewport: size, scroll: 190).links.first)
        #expect(first.href == "/path")
        #expect(first.rect.minY - second.rect.minY == 190)
    }
}
