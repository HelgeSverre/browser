import Foundation
import Networking
import Testing

@testable import Web

struct ScriptFormDataTests {
    private let url = URL(string: "https://example.test/")!

    @Test func requestSubmitChecksTheSubmitterBeforeDispatchAndRespectsCancellation() async throws {
        let page = Page(
            html: """
                <form><button type=button></button><input type=submit disabled name=n></form>
                <button></button>
                <script>
                const form = document.forms[0], [plain, send] = form.elements, log = [];
                for (const invalid of [1, plain, document.querySelectorAll("button")[1]]) {
                    try { form.requestSubmit(invalid); } catch(e) { log.push(e.name); }
                }
                const synthetic = new SubmitEvent("go", {submitter: plain});
                if (synthetic.submitter === plain && new SubmitEvent("go").submitter === null)
                    log.push("synthetic");
                form.onsubmit = e => {
                    if (e instanceof SubmitEvent && e.isTrusted && e.bubbles && e.cancelable)
                        log.push(e.submitter === send ? "button" : e.submitter === null ? "none" : "other");
                    if (e.submitter === null) e.preventDefault();
                };
                form.onformdata = e => log.push(e.formData.has("n"));
                form.requestSubmit(null);
                send.click();
                form.requestSubmit(send);
                form.remove();
                form.requestSubmit();

                const host = document.createElement("div");
                document.body.append(host);
                const shadow = host.attachShadow({mode: "open"});
                shadow.append(form);
                form.onsubmit = null;
                shadow.addEventListener("submit", e => {
                    e.preventDefault();
                    log.push(e.composed ? e.submitter === send ? "button" : "composed" : "local");
                });
                document.addEventListener("submit", () => log.push("outside"));
                form.requestSubmit();
                form.requestSubmit(send);
                send.disabled = false;
                send.click();
                form.dispatchEvent(new SubmitEvent("submit", {composed: true, bubbles: true}));
                document.title = log.join();
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "TypeError,TypeError,NotFoundError,synthetic,none,button,false,local,button,button,composed,outside"
        )
    }

    @Test func requestedSubmissionSnapshotsOverridesAndEntriesAfterSubmitListeners() async throws {
        let page = Page(
            html: """
                <button form=f name=a value=early formnovalidate></button>
                <form id=f target=_blank><input required name=b><button name=c></button></form>
                <script>
                const form = document.forms[0], [send, field, other] = form.elements, log = [];
                field.oninvalid = () => { log.push("invalid"); form.requestSubmit(send); };
                form.onsubmit = e => {
                    log.push(e.submitter === send);
                    send.formAction = "/chosen";
                    send.formMethod = "POST";
                    send.formEnctype = "text/plain";
                    send.formTarget = "_self";
                    field.value = "filled";
                    other.click();
                };
                form.onformdata = e => {
                    log.push("data");
                    form.requestSubmit();
                    e.formData.append("d", "last");
                };
                form.requestSubmit();
                setTimeout(() => {
                    form.requestSubmit(send);
                    send.formAction = "/late";
                    document.title = log.join();
                }, 0);
                </script>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let update = try await page.runDueTask(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "invalid,true,data")
        guard case .submit(let navigation) = update?.navigation else {
            Issue.record("Expected the submit button's override")
            return
        }
        #expect(navigation.url.absoluteString == "https://example.test/chosen")
        #expect(navigation.post?.contentType == "text/plain")
        #expect(navigation.post?.data == Data("a=early\r\nb=filled\r\nd=last\r\n".utf8))
    }

    @Test func directSubmissionInsideACanceledSubmitSkipsValidationAndSubmitter() async throws {
        let page = Page(
            html: """
                <form><input name=a required><button name=b formnovalidate formaction=/unused></button></form>
                <script>
                const form = document.forms[0], button = form.elements[1], log = [];
                button.onclick = () => { log.push("click"); return false; };
                button.click();
                button.onclick = null;
                form.onsubmit = e => {
                    log.push(e.submitter === button);
                    form.submit();
                    return false;
                };
                form.onformdata = () => log.push("data");
                setTimeout(() => { button.click(); document.title = log.join(); }, 0);
                </script>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let update = try await page.runDueTask(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "click,true,data")
        guard case .submit(let navigation) = update?.navigation else {
            Issue.record("Expected direct submission")
            return
        }
        #expect(navigation.url.absoluteString == "https://example.test/?a=")
    }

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
