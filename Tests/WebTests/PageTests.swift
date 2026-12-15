import Foundation
import Graphics
import Networking
import Testing
import Web

@Suite struct PageTests {
    let origin = URL(string:"https://example.org/start")!

    @Test func scriptMutatesLayoutAndCookies() async throws {
        let session = BrowserSession()
        let page = Page(html:"""
        <title>Before</title><style>.active { height: 32px; background: #ff0000 }</style>
        <p id="greeting">Before</p>
        <script>
          let p = document.getElementById('greeting');
          p.className = 'active';
          p.textContent = 'Hello ' + (2 + 2);
          document.title = p.textContent;
          document.cookie = 'theme=dark; Path=/';
        </script>
        """,url:origin)
        try await page.prepare(session:session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "Hello 4")
        let node = try #require(page.document.descendants.first { $0["id"] == "greeting" })
        #expect(node.textContent == "Hello 4")
        let result = page.layout(viewport:CGSize(width:400,height:250))
        #expect(result.frames[ObjectIdentifier(node)]?.height == 32)
        #expect(result.displayList.commands.contains { command in
            if case .fill(_,let color,_) = command { return color == Color(1,0,0,1) }
            return false
        })
        #expect(await session.documentCookie(for:origin) == "theme=dark")
    }

    @Test(arguments:["<script type='application/json'>","<script type='application/ld+json'>","<script nomodule>"])
    func nonExecutableScripts(_ opening:String) async throws {
        let page = Page(html:"<title>OK</title>" + opening + "document.title='bad'</script>",url:origin)
        try await page.prepare(session:BrowserSession())
        #expect(page.title == "OK")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func disabledScripts() async throws {
        let page = Page(html:"<title>safe</title><script>document.title='changed'</script>",url:origin)
        try await page.prepare(session:BrowserSession(),scripting:false)
        #expect(page.title == "safe")
    }

    @Test func resourceBoundaries() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:dir.appending(path:"site"),withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let file = dir.appending(path:"site/index.html")
        try "body{color:red}".write(to:dir.appending(path:"private.css"),atomically:true,encoding:.utf8)
        try "body{color:blue}".write(to:dir.appending(path:"site/public.css"),atomically:true,encoding:.utf8)
        try FileManager.default.createSymbolicLink(at:dir.appending(path:"site/alias.css"),withDestinationURL:dir.appending(path:"private.css"))
        let html = ["public.css","alias.css","../private.css","https://example.org/global.css"].map { "<link rel='stylesheet' href='\($0)'>" }.joined()
        try html.write(to:file,atomically:true,encoding:.utf8)
        let page = try await Page.load(file)
        #expect(page.styles == "body{color:blue}\n")
        #expect(page.diagnostics.count == 3)
    }

    @Test func linkHitTestingAfterScrolling() async throws {
        let page = Page(html:"<div style='height:300px'></div><a href='/path'>Click</a>",url:origin)
        try await page.prepare(session:BrowserSession())
        let size = CGSize(width:300,height:200)
        let first = try #require(page.layout(viewport:size).links.first)
        let second = try #require(page.layout(viewport:size,scroll:190).links.first)
        #expect(first.href == "/path")
        #expect(first.rect.minY - second.rect.minY == 190)
    }
}
