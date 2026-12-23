import ConformanceSupport
import DOM
import Foundation
import Networking
import Synchronization
import Testing

@testable import Web

@Suite(.timeLimit(.minutes(1)))
struct GopherDocumentTests {
    private static let place = URL(string: "gopher://example.test/")!

    private func document(_ path: String, _ body: Data, type: String) throws -> Node {
        let url = try #require(URL(string: Self.place.absoluteString + path))
        let response = Response(data: body, url: url, status: 200, mimeType: type)
        return try #require(NavigatedDocument.nonHTML(for: response))
    }

    @Test func aMenuShowsNamesAsTextAndLinksOnlyWhatATabCanOpen() throws {
        let selector = "/a/../b ?c#d"
        let body =
            "i<b>Bold</b>\t\t\t0\r\n0Notes\t\(selector)\texample.test\t70\r\n"
            + "hSite\tURL:https://example.org/\t\t70\r\n8Login\t\texample.test\t23\r\n.\r\n"
        let document = try document("1/docs", Data(body.utf8), type: GopherAddress.menuType)
        let list = try #require(document.descendants.first { $0.tag == "pre" })
        #expect(!document.descendants.contains { $0.tag == "b" })
        #expect(list.textContent.contains("<b>Bold</b>") && list.textContent.contains("Login"))
        let links = document.descendants.filter { $0.tag == "a" }
        #expect(links.map(\.textContent) == ["Notes", "Site"])
        #expect(document.descendants.first { $0.tag == "title" }?.textContent == "example.test/docs")
        // The link must survive the URL parser that follows it.
        let href = try #require(links.first?["href"])
        let destination = try #require(URLRecord.resolve(href, relativeTo: Self.place))
        #expect(GopherAddress(destination)?.selector == Data(selector.utf8))
        #expect(links.last?["href"] == "https://example.org/")
    }

    @Test(arguments: [
        (Data("caf\u{E9}\r\n.\r\n".utf8), "caf\u{E9}\n"), (Data([0x63, 0xE9]), "c\u{E9}"),
        (Data("<i>".utf8), "<i>"),
    ])
    func textIsUTF8OrLatin1(body: Data, expected: String) throws {
        let document = try document("0a", body, type: "text/plain")
        #expect(document.descendants.first { $0.tag == "pre" }?.textContent == expected)
    }

    @Test func anImageIsShownFromTheBytesReceived() throws {
        let document = try document("Ia", Data("GIF89a".utf8), type: "image/gif")
        #expect(document.descendants.first { $0.tag == "img" }?["src"] == "data:image/gif;base64,R0lGODlh")
    }

    @Test func aSearchFormSendsTheWordsAndShowsTheirMenu() async throws {
        let requests = Mutex<[String]>([])
        try await withGopherServer { data in
            requests.withLock { $0.append(String(decoding: data, as: UTF8.self)) }
            return ServerReply(Data("1Found\t/found\texample.test\t70\r\n".utf8))
        } run: { server in
            let session = BrowserSession()
            let url = try #require(URL(string: server.absoluteString + "7/find"))
            let page = try await Page.load(url, session: session)
            defer { page.close() }
            let field = try #require(page.document.descendants.first { $0.tag == "input" })
            let document = ObjectIdentifier(page.document)
            let id = ObjectIdentifier(field)
            for action in [
                DocumentInput.Action.focus(id),
                .edit(.insert("two words", replacing: nil, composing: false), target: id),
            ] {
                let input = DocumentInput(documentID: document, action: action)
                _ = try await page.runDueTask(session: session, input: input)
            }
            let enter = KeyboardEventDetails(key: "Enter", code: "Enter")
            var key = DocumentInput(documentID: document, action: .key(enter, down: true))
            key.nativeTextTarget = id
            let update = try await page.runDueTask(session: session, input: key)
            guard case .submit(let navigation) = update?.navigation else {
                Issue.record("Expected a submission")
                return
            }
            #expect(navigation.url.absoluteString == url.absoluteString + "%09two%20words")
            #expect(requests.withLock { $0.isEmpty })
            let result = try await Page.load(navigation.url, session: session)
            defer { result.close() }
            #expect(requests.withLock { $0 } == ["/find\ttwo words\r\n"])
            #expect(result.document.descendants.filter { $0.tag == "a" }.map(\.textContent) == ["Found"])
        }
    }

    @Test func anHTMLItemRunsNoScriptAndHasNoOrigin() async throws {
        try await withGopherServer { _ in
            ServerReply(Data("<title>Before</title><script>document.title = 'After'</script>".utf8))
        } run: { server in
            let url = try #require(URL(string: server.absoluteString + "h/page"))
            let page = try await Page.load(url, session: BrowserSession())
            defer { page.close() }
            #expect(page.title == "Before")
            #expect(page.sandboxedOrigin)
        }
    }

    @Test func aWebPageCanNavigateToALocalServerButNotEmbedIt() async throws {
        let requests = Mutex<[String]>([])
        try await withGopherServer { data in
            requests.withLock { $0.append(String(decoding: data, as: UTF8.self)) }
            return ServerReply(Data("Local".utf8))
        } run: { server in
            let address = server.absoluteString
            try await withLoopbackServer { line, _, _ in
                let body =
                    line.contains("/embed")
                    ? """
                    <iframe src="\(address)0frame"></iframe><img src="\(address)Iimage">
                    <script>fetch("\(address)0fetch").catch(() => { document.title = "refused" })</script>
                    """
                    : "<script>location.href = '\(address)0local'</script>"
                return ("200 OK\r\nContent-Type: text/html", body)
            } run: { web in
                let session = BrowserSession()
                let embedding = try await Page.load(web.appending(path: "embed"), session: session)
                embedding.close()
                #expect(requests.withLock { $0.isEmpty })
                let page = try await Page.load(web, session: session)
                defer { page.close() }
                #expect(page.url.absoluteString == address + "0local")
                #expect(requests.withLock { $0 } == ["local\r\n"])
            }
        }
    }
}
