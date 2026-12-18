import Foundation
import Networking
import Testing

@testable import Web

struct ScriptFormDataTests {
    private let url = URL(string: "https://example.test/")!

    @Test func constructorCopiesTheEntryListAfterDispatch() async throws {
        let page = Page(
            html: #"""
                <form><textarea name=a>old</textarea><input name=f type=file>
                  <button name=b value=chosen></button><input type=image name=i>
                </form>
                <script>
                const form = document.forms[0], log = [];
                let eventData;
                form.elements[0].value = "x\ny";
                document.addEventListener("formdata", event => {
                    eventData = event.formData;
                    log.push(event instanceof FormDataEvent, event.isTrusted, event.target === form);
                    try { new FormData(form); } catch (e) { log.push(e.name); }
                    eventData.append("a", "more");
                }, {once: true});
                const data = new FormData(form, document.querySelector("button"));
                const file = data.get("f");
                eventData.delete("a");
                log.push(data !== eventData, data.getAll("a").join("/") === "x\ny/more",
                    file === eventData.get("f"), file instanceof File, file.size, data.get("b"));
                const image = document.querySelector('input[type=image]');
                const other = new FormData(form, image);
                log.push([...other.keys()].join("/"), other.get("i.x"));
                const synthetic = new FormDataEvent("other", {formData: data});
                log.push(!synthetic.isTrusted && synthetic.formData === data);
                document.title = log.join();
                </script>
                """#,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title == "true,true,true,InvalidStateError,true,true,true,true,0,chosen,a/f/i.x/i.y,0,true"
        )
    }

    @Test func formDataEditsAffectSubmissionAndRecursiveSubmissionsAreIgnored() async throws {
        let page = Page(
            html: """
                <form><input name=x value=original></form>
                <script>
                const form = document.forms[0];
                form.onformdata = event => {
                    form.submit();
                    event.formData.set("x", "new value");
                    event.formData.append("x", new File([], "note"));
                };
                setTimeout(() => form.submit(), 0);
                </script>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let update = try await page.runDueTask(session: session)
        #expect(page.diagnostics.isEmpty)
        guard case .submit(let navigation) = update?.navigation else {
            Issue.record("Expected a form submission")
            return
        }
        #expect(navigation.url.absoluteString == "https://example.test/?x=new+value&x=note")
    }

    @Test func bodySnapshotsFilesAndValuesBeforeFurtherMutation() async throws {
        let page = Page(
            html: #"""
                <script>
                (async () => {
                    const data = new FormData();
                    const original = new File(["abc"], "source", {type:"text/plain", lastModified: 10});
                    data.append("a", "first");
                    data.append("b", original);
                    data.append("a", "second");
                    data.set("a", "x\ny");
                    data.append("b", original, "renamed");
                    const request = new Request("/", {method:"POST", body:data});
                    const response = new Response(data);
                    const log = [data.get("b") === original, data.getAll("b")[1].lastModified];
                    data.delete("b");
                    for (const body of [request, response]) {
                        const parsed = await body.formData();
                        const files = parsed.getAll("b");
                        log.push([...parsed.keys()].join("/"), parsed.get("a") === "x\r\ny",
                            files[0].name, files[1].name, await files[1].text(), body.bodyUsed);
                        try { await body.formData(); } catch (e) { log.push(e.name); }
                    }
                    document.title = log.join();
                })();
                </script>
                """#,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        let expected = ",a/b/b,true,source,renamed,abc,true,TypeError"
        #expect(page.title == "true,10" + expected + expected)
    }
}
