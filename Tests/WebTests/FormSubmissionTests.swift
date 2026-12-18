import DOM
import Foundation
import HTML
import Networking
import Testing

@testable import Web

struct FormSubmissionTests {
    @Test func enterUsesTheFirstOwnedSubmitButtonOrTheSingleFieldFallbackWithoutScripts() async throws {
        let url = URL(string: "https://example.org/")!
        for (controls, events, expected) in [
            (
                "<input type=image form=f name=go><button form=f></button>", ["change", "click", "submit"],
                "go.x=0&go.y=0&q=v"
            ),
            ("<button form=f disabled></button><input type=submit form=f>", ["change"], nil),
            ("<input form=f type=search>", ["change"], nil),
            ("<input form=f type=date>", ["change", "submit"], "q=v"),
        ] {
            let page = Page(
                html: controls + "<form id=f><input name=q></form>",
                url: url,
                scripting: false
            )
            defer { page.close() }
            let session = BrowserSession()
            try await page.prepare(session: session)
            let field = try #require(page.document.descendants.first { $0["name"] == "q" })
            let document = ObjectIdentifier(page.document)
            let id = ObjectIdentifier(field)
            var log: [String] = []
            field.addEventListener("change") { event in
                log.append(event.type)
                (event.target as? Node)?.setControlValue("v")
            }
            for type in ["click", "submit"] {
                page.document.addEventListener(type) { log.append($0.type) }
            }
            for action in [
                DocumentInput.Action.focus(id),
                .edit(.insert("draft", replacing: nil, composing: false), target: id),
            ] {
                let input = DocumentInput(documentID: document, action: action)
                _ = try await page.runDueTask(session: session, input: input)
            }
            let enter = KeyboardEventDetails(key: "Enter", code: "Enter")
            var key = DocumentInput(documentID: document, action: .key(enter, down: true))
            key.nativeTextTarget = id
            let update = try await page.runDueTask(session: session, input: key)
            #expect(update?.handledKeyboardActivation == true)
            #expect(log == events)
            if let expected {
                guard case .submit(let navigation) = update?.navigation else {
                    Issue.record("Expected submission for \(controls)")
                    continue
                }
                #expect(navigation.url.query == expected)
            } else {
                #expect(update?.navigation == nil)
            }
        }
    }

    @Test func getReplacesTheQueryWithLiveSuccessfulEntriesInTreeOrder() throws {
        let document = HTMLParser.parse(
            """
            <input form=f name=n value=early>
            <form id=f action="next?old#end" enctype="text/plain">
              <input name=n value=old readonly dirname=d dir=auto><input value=unnamed>
              <input name=skip form=elsewhere><input type=submit name=button>
              <fieldset disabled><legend><input name=c type=checkbox></legend><input name=skip></fieldset>
              <input name=skip type=radio><datalist><input name=skip></datalist>
              <select name=n multiple>
                <option selected>A B</option><optgroup disabled><option selected>skip</option></optgroup>
                <option value="+" selected></option>
              </select>
              <input type=hidden name=_CHARSET_ value=old>
            </form>
            """
        )
        defer { withExtendedLifetime(document) {} }
        let form = try #require(document.descendants.first { $0.tag == "form" })
        let field = try #require(form.descendants.first { $0["name"] == "n" })
        field.setControlValue("א &~")
        let checkbox = try #require(form.descendants.first { $0["name"] == "c" })
        checkbox.inputChecked = true
        let address = URL(string: "https://example.org/page")!
        let base = URL(string: "https://example.org/dir/")!
        let result = try #require(FormSubmission(form: form, documentURL: address, baseURL: base))
        #expect(result.post == nil)
        #expect(
            result.url.absoluteString
                == "https://example.org/dir/next?n=early&n=%D7%90+%26%7E&d=rtl&c=on&n=A+B&n=%2B&_CHARSET_=UTF-8#end"
        )
    }

    @Test func postEncodingsPreserveTheActionAndNormalizeLineBreaks() throws {
        let document = HTMLParser.parse(
            """
            <base target=pane><form method=post>
             <textarea name="a&quot;&#13;b">one&#10;two</textarea><input type=file name=f>
            </form>
            """
        )
        defer { withExtendedLifetime(document) {} }
        let form = try #require(document.descendants.first { $0.tag == "form" })
        let address = URL(string: "https://example.org/page?old#section")!
        let base = URL(string: "https://example.org/dir/")!
        func submit(_ encoding: String) throws -> FormPost {
            form.setAttribute("enctype", value: encoding)
            let submission = try #require(FormSubmission(form: form, documentURL: address, baseURL: base))
            #expect(submission.url == address)
            #expect(submission.target == "pane")
            return try #require(submission.post)
        }

        let urlEncoded = try submit("invalid")
        #expect(urlEncoded.contentType == "application/x-www-form-urlencoded")
        #expect(urlEncoded.data == Data("a%22%0D%0Ab=one%0D%0Atwo&f=".utf8))
        let plain = try submit("text/plain")
        #expect(plain.contentType == "text/plain")
        #expect(plain.data == Data("a\"\r\nb=one\r\ntwo\r\nf=\r\n".utf8))
        let multipart = try submit("multipart/form-data")
        let prefix = "multipart/form-data; boundary="
        #expect(multipart.contentType.hasPrefix(prefix))
        let boundary = multipart.contentType.dropFirst(prefix.count)
        #expect(!boundary.isEmpty)
        let body =
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"a%22%0D%0Ab\"\r\n\r\none\r\ntwo\r\n"
            + "--\(boundary)\r\nContent-Disposition: form-data; name=\"f\"; filename=\"\"\r\n"
            + "Content-Type: application/octet-stream\r\n\r\n\r\n--\(boundary)--\r\n"
        #expect(multipart.data == Data(body.utf8))
    }
}
