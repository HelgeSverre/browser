import DOM
import Foundation
import Graphics
import HTML
import Networking
import Testing

@testable import Web

struct FormSubmissionTests {
    @Test func formEncodingPrefersAcceptedLabelAndEscapesUnrepresentableScalars() throws {
        let document = HTMLParser.parse(
            "<form><input name=q value='あ ★'><input type=hidden name=_charset_></form>"
        )
        document.documentCharset = "Shift_JIS"
        let form = try #require(document.descendants.first { $0.tag == "form" })
        let url = URL(string: "https://example.org/")!
        defer { withExtendedLifetime(document) {} }
        let inherited = try #require(FormSubmission(form: form, documentURL: url, baseURL: url))
        #expect(inherited.url.query == "q=%82%A0+%81%9A&_charset_=Shift_JIS")
        form.setAttribute("accept-charset", value: "invalid latin1")
        let override = try #require(FormSubmission(form: form, documentURL: url, baseURL: url))
        #expect(override.url.query == "q=%26%2312354%3B+%26%239733%3B&_charset_=windows-1252")
    }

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

    @Test func buttonTypeInputsMeasurePaintUpdateAndSubmitNormally() async throws {
        let url = URL(string: "https://example.org/form")!
        let page = Page(
            html: """
                <style>
                  .styled { background: #005cba; color: #ffffff; border: 0; border-radius: 20px; width: 180px; height: 40px; }
                </style>
                <form action="/done">
                  <input id=sub type=submit class=styled name=go value="Continue">
                  <input id=defsub type=submit>
                  <input id=defrst type=reset>
                  <input id=empty type=submit value="">
                  <input id=btn type=button value="Details">
                  <input id=blankbtn type=button>
                </form>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let viewport = CGSize(width: 600, height: 240)
        let first = page.layout(viewport: viewport)

        func textRuns(in commands: [DrawCommand]) -> [(text: String, origin: CGPoint, color: Color)] {
            commands.compactMap {
                guard case .text(let text, _, let color, let origin, _) = $0 else { return nil }
                return (text, origin, color)
            }
        }
        let runs = textRuns(in: first.displayList.commands)
        let texts = runs.map(\.text)
        #expect(texts.contains("Continue"))
        #expect(texts.contains("Submit"))
        #expect(texts.contains("Reset"))
        #expect(texts.contains("Details"))

        let sub = try #require(page.document.descendants.first { $0["id"] == "sub" })
        let defsub = try #require(page.document.descendants.first { $0["id"] == "defsub" })
        let empty = try #require(page.document.descendants.first { $0["id"] == "empty" })
        let btn = try #require(page.document.descendants.first { $0["id"] == "btn" })
        let blankbtn = try #require(page.document.descendants.first { $0["id"] == "blankbtn" })

        let subFrame = try #require(first.frames[ObjectIdentifier(sub)])
        let defsubFrame = try #require(first.frames[ObjectIdentifier(defsub)])
        let emptyFrame = try #require(first.frames[ObjectIdentifier(empty)])
        let btnFrame = try #require(first.frames[ObjectIdentifier(btn)])
        let blankFrame = try #require(first.frames[ObjectIdentifier(blankbtn)])

        #expect(subFrame.size == CGSize(width: 180, height: 40))
        #expect(defsubFrame.width > emptyFrame.width)
        #expect(btnFrame.width > blankFrame.width)
        #expect(emptyFrame.height > 10)
        #expect(blankFrame.height > 10)

        let styledRun = try #require(runs.first { $0.text == "Continue" })
        #expect(styledRun.color == Color(1, 1, 1, 1))
        #expect(styledRun.origin.x > subFrame.minX + 20 && styledRun.origin.x < subFrame.maxX - 20)
        #expect(styledRun.origin.y > subFrame.minY + 12 && styledRun.origin.y < subFrame.maxY - 6)

        // Updating value dynamically updates the painted label.
        sub.setControlValue("Proceed")
        btn.setAttribute("value", value: "More Info")
        let updated = page.layout(viewport: viewport)
        let updatedTexts = textRuns(in: updated.displayList.commands).map(\.text)
        #expect(updatedTexts.contains("Proceed"))
        #expect(!updatedTexts.contains("Continue"))
        #expect(updatedTexts.joined(separator: " ").contains("More Info"))

        // Clicking the labeled submit input hits the input and submits its form.
        let subID = ObjectIdentifier(sub)
        let center = CGPoint(x: subFrame.midX, y: subFrame.midY)
        #expect(updated.hitRegions.last { $0.contains(center) }?.nodeID == subID)
        let docID = ObjectIdentifier(page.document)
        let down = DocumentInput(
            documentID: docID,
            action: .pointer(.down, target: subID, focus: subID, mouse: .init())
        )
        let up = DocumentInput(
            documentID: docID,
            action: .pointer(.up, target: subID, focus: subID, mouse: .init())
        )
        _ = try await page.runDueTask(session: session, input: down)
        let result = try await page.runDueTask(session: session, input: up)
        guard case .submit(let navigation) = result?.navigation else {
            Issue.record("Expected clicking labeled <input type=submit> to submit the form")
            return
        }
        #expect(navigation.url.absoluteString == "https://example.org/done?go=Proceed")
    }
}
