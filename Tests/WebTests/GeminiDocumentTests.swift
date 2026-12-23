import ConformanceSupport
import DOM
import Foundation
import Networking
import Synchronization
import Testing

@testable import Web

@Suite(.timeLimit(.minutes(1)))
struct GeminiDocumentTests {
    @Test func eachLineIsItsOwnBlock() {
        let source =
            "#Title\r\n\nOne \r\n=>/a\tTwo  words\n=> b\n=>\n* Item\n*Text\n>  Quote\n#### Deep\n"
            + "```  art \n=> kept  \n # \n```ignored\nEnd"
        #expect(
            Gemtext.blocks(source) == [
                .heading(level: 1, "Title"), .text(""), .text("One "),
                .link(address: "/a", name: "Two  words"), .link(address: "b", name: "b"), .text("=>"),
                .item("Item"), .text("*Text"), .quote("Quote"), .heading(level: 3, "# Deep"),
                .preformatted(["=> kept  ", " # "], description: "art"), .text("End"),
            ]
        )
        #expect(Gemtext.blocks("```\na") == [.preformatted(["a"], description: "")])
    }

    private func document(
        _ status: String,
        _ body: Data = Data(),
        breaksOff: Bool = false,
        throughProxy: Bool = false
    ) async throws -> Node {
        let result = Mutex<Response?>(nil)
        try await withGeminiServer { _ in
            ServerReply(Data("\(status)\r\n".utf8) + body, breaksOff: breaksOff)
        } run: { url in
            let session = BrowserSession()
            if throughProxy {
                session.geminiSettings.withLock { $0.proxy = GeminiProxy("127.0.0.1:\(url.port ?? 0)") }
            }
            let response = try await session.navigate(to: url)
            result.withLock { $0 = response }
        }
        let response = try #require(result.withLock { $0 })
        return try #require(NavigatedDocument.nonHTML(for: response))
    }

    private func nodes(_ tag: String, in document: Node) -> [Node] {
        document.descendants.filter { $0.tag == tag }
    }

    @Test func gemtextShowsMarkupAsText() async throws {
        let body = "Before\n## <b>Name</b>\n* a\n* b\n=> javascript:x <i>\n```\n a  <u>\n```\n"
        let document = try await document("20 text/gemini; lang=nb", Data(body.utf8))
        #expect(nodes("title", in: document).map(\.textContent) == ["<b>Name</b>"])
        #expect(nodes("html", in: document).first?["lang"] == "nb")
        #expect(nodes("li", in: document).count == 2 && nodes("ul", in: document).count == 1)
        #expect(nodes("a", in: document).map(\.textContent) == ["<i>"])
        #expect(nodes("pre", in: document).map(\.textContent) == [" a  <u>"])
        #expect(["b", "i", "u"].allSatisfy { nodes($0, in: document).isEmpty })
    }

    @Test func textUsesTheCharsetNamedAndUTF8Otherwise() async throws {
        let latin = try await document("20 text/plain; charset=iso-8859-1", Data([0x63, 0xE9]))
        #expect(nodes("pre", in: latin).first?.textContent == "c\u{E9}")
        let unnamed = try await document("20 text/x-note", Data("\u{E9}".utf8))
        #expect(nodes("pre", in: unnamed).first?.textContent == "\u{E9}")
    }

    @Test(arguments: [("10", "text"), ("11", "password")])
    func aPromptAsksForInput(status: String, type: String) async throws {
        let document = try await document("\(status) Your <b>name</b>?")
        #expect(nodes("label", in: document).first?.textContent == "Your <b>name</b>?")
        #expect(nodes("input", in: document).first?["type"] == type)
    }

    @Test func aFailureShowsTheServersWordsAndARedirectOutsideShowsItsLink() async throws {
        let failure = try await document("51 No <b>such</b> page")
        #expect(nodes("p", in: failure).contains { $0.textContent == "No <b>such</b> page" })
        let redirect = try await document("30 https://example.test/")
        #expect(nodes("a", in: redirect).map { $0["href"] } == ["https://example.test/"])
    }

    @Test func aPageThatBreaksOffSaysSo() async throws {
        let notes = nodes("p", in: try await document("20 text/gemini", Data("Half".utf8), breaksOff: true))
            .filter { $0["role"] == "note" }
        #expect(notes.count == 1)
        let whole = try await document("20 text/gemini", Data("Whole".utf8))
        #expect(!nodes("p", in: whole).contains { $0["role"] == "note" })
    }

    @Test func aRequestForAnIdentityNamesTheProblemAndOffersAChoiceOnlyWithoutAProxy() async throws {
        var titles: Set<String> = []
        for status in ["60", "61", "62"] {
            let page = try await document("\(status) Members only")
            titles.insert(try #require(nodes("title", in: page).first).textContent)
            #expect(nodes("p", in: page).contains { $0.textContent == "Members only" })
            #expect(nodes("p", in: page).contains { $0["role"] == "note" })
        }
        #expect(titles.count == 3)
        let relayed = try await document("60 Members only", throughProxy: true)
        #expect(!nodes("p", in: relayed).contains { $0["role"] == "note" })
    }

    @Test func aPromptSendsTheAnswerAsTheQuery() async throws {
        let requests = Mutex<[String]>([])
        try await withGeminiServer { data in
            let line = String(decoding: data, as: UTF8.self)
            requests.withLock { $0.append(line) }
            return ServerReply(line.contains("?two") ? "20 text/plain\r\nDone" : "11 Password\r\n")
        } run: { url in
            let session = BrowserSession()
            let address = try #require(URL(string: url.absoluteString + "ask?old"))
            let page = try await Page.load(address, session: session)
            defer { page.close() }
            let field = ObjectIdentifier(try #require(nodes("input", in: page.document).first))
            let document = ObjectIdentifier(page.document)
            for action in [
                DocumentInput.Action.focus(field),
                .edit(.insert("two words", replacing: nil, composing: false), target: field),
            ] {
                let input = DocumentInput(documentID: document, action: action)
                _ = try await page.runDueTask(session: session, input: input)
            }
            let enter = KeyboardEventDetails(key: "Enter", code: "Enter")
            var key = DocumentInput(documentID: document, action: .key(enter, down: true))
            key.nativeTextTarget = field
            let update = try await page.runDueTask(session: session, input: key)
            guard case .submit(let navigation) = update?.navigation else {
                Issue.record("Expected a submission")
                return
            }
            #expect(navigation.isSensitive)
            let result = try await Page.load(navigation.url, session: session)
            defer { result.close() }
            #expect(nodes("pre", in: result.document).map(\.textContent) == ["Done"])
            let asked = url.absoluteString + "ask"
            #expect(requests.withLock { $0 } == ["\(asked)?old\r\n", "\(asked)?two%20words\r\n"])
        }
    }
}
