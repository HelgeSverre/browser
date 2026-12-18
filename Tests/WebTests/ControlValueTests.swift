import Foundation
import Networking
import Testing
import Web

@Suite struct ControlValueTests {
    @Test func replacementUsesNormalizedUTF16OffsetsAndPreservesSelection() async throws {
        let page = Page(
            html: #"""
                <input value="A😀B"><textarea></textarea>
                <script>
                const field = document.querySelector('input'), area = document.querySelector('textarea');
                const seen = [];
                field.setSelectionRange(1, 3, "backward");
                field.type = 'password';
                seen.push(field.selectionDirection);
                field.setRangeText("XY");
                seen.push(field.value, field.selectionStart, field.selectionEnd, field.selectionDirection);
                field.type = "email";
                seen.push(field.selectionStart === null);
                try { field.selectionStart = 1; } catch (error) { seen.push(error.name); }
                try { field.setSelectionRange(0, 0); } catch (error) { seen.push(error.name); }
                field.type = 'text';
                seen.push(field.selectionEnd);
                area.value = "a\r\n😀cd";
                area.setSelectionRange(3, 5);
                area.setRangeText("z", 2, 4, "preserve");
                seen.push(area.value === "a\nzcd", area.selectionStart, area.selectionEnd);
                document.title = seen.join();
                </script>
                """#,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "backward,AXYB,1,3,none,true,InvalidStateError,InvalidStateError,0,true,2,4")
    }

    @Test func changedSelectionQueuesBubblingEventsWithoutEditing() async throws {
        let page = Page(
            html: """
                <input value=ab>
                <script>
                const field = document.querySelector('input');
                const seen = [];
                document.oninput = document.onchange = () => seen.push('edit');
                document.onselect = e => {
                  if (e.target === field && e.isTrusted && !e.cancelable) seen.push('select');
                  document.title = seen.join();
                };
                field.onselectionchange = () => { seen.push('changed'); document.title = seen.join(); };
                field.select();
                field.select();
                field.selectionDirection = "backward";
                seen.push('sync');
                document.title = seen.join();
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        let session = BrowserSession()
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.title == "sync")
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "sync,changed,select,select")
    }

    @Test func liveCollectionsFollowFormOwnershipAndTreeOrder() async throws {
        let page = Page(
            html: """
                <input id=early form=a><form id=a name=first><fieldset>
                  <input type=image><input id=inside form=b><button></button>
                </fieldset></form><form id=b></form><textarea form=a></textarea>
                <script>
                const forms = document.forms, a = forms.first, b = forms.namedItem("b");
                const controls = a.elements, set = controls[1], child = b.elements[0];
                const log = [
                  forms === document.forms && forms instanceof HTMLCollection && forms[0] === a,
                  controls === a.elements && controls instanceof HTMLFormControlsCollection &&
                    controls instanceof HTMLCollection && controls.length === a.length,
                  Array.from(controls, el => el.localName).join("/"),
                  set.elements === set.elements && set.elements.length === 3 && set.elements.inside === child
                ];
                child.removeAttribute("form");
                log.push(controls[2] === child && b.length === 0);
                b.appendChild(child);
                log.push(!controls.inside && b.elements.item(0) === child);
                a.setAttribute("id", "other");
                log.push(controls.length, forms.a === undefined && forms.other === a);
                document.body.removeChild(a);
                log.push(forms.length, controls.length);
                document.title = log.join();
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,true,input/fieldset/button/textarea,true,true,true,2,true,1,2")
    }

    @Test func explicitFormLinksUseTheFirstMatchingElementInTheirOwnTree() async throws {
        let page = Page(
            html: """
                <span id=x></span><form id=x><input form=x></form><select form=x></select>
                <script>
                const form = document.forms[0], list = form.elements, other = document.implementation.createHTMLDocument();
                const log = [list.length, other.forms.length];
                document.querySelector("span").removeAttribute("id");
                const select = list[1];
                log.push(!Reflect.deleteProperty(form, 1) && !Reflect.defineProperty(list, 0, {value: null}));
                form.name = "f";
                select.name = "entry";
                log.push(list.length, select.form === form && form[1] === list.entry && document.forms.f === form);
                const shadow = document.createElement("div");
                document.body.appendChild(shadow);
                shadow.attachShadow({mode: "open"}).appendChild(select);
                log.push(list.length, select.form === null);
                other.body.appendChild(form);
                log.push(document.forms.length, other.forms.length, list.length);
                document.title = log.join();
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "0,0,true,2,true,1,true,0,1,1")
    }

    @Test func repeatedControlNamesProduceLiveRadioLists() async throws {
        let page = Page(
            html: """
                <form><input id=g type=checkbox checked><input name=g type=radio>
                <input name=g type=radio value=two checked><input name=length></form>
                <script>
                const exposed = "HTMLFormControlsCollection" in window && "RadioNodeList" in window;
                const controls = document.forms.item(0).elements, group = controls.namedItem("g");
                const log = [
                  exposed && group instanceof RadioNodeList &&
                    group instanceof NodeList && group.length === 3,
                  controls.g.item(1) === controls[1] && controls.namedItem("") === null,
                  controls.namedItem("length") === controls[3] && controls.length === 4,
                  group.value
                ];
                group.value = "on";
                group.value = "missing";
                log.push(group.value, group[1].checked && !group[2].checked);
                controls[0].removeAttribute("id");
                controls[2].setAttribute("name", "other");
                log.push(group.length, group.item(0) === controls.g, controls.other === controls[2]);
                document.title = log.join();
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,true,true,two,on,true,1,true,true")
    }

    @Test func submissionPropertiesReflectTheirContentAttributes() async throws {
        let page = Page(
            html: """
                <base href="/dir/"><form method=invalid enctype=invalid></form>
                <script>
                const f = document.forms[0];
                const log = [f.action === document.URL, f.method, f.encoding];
                f.action = "save";
                f.method = "PoSt";
                f.target = "pane";
                f.acceptCharset = "UTF-8";
                f.noValidate = true;
                f.encoding = "TEXT/PLAIN";
                log.push(f.action, f.method, f.enctype, f.getAttribute("target"),
                  f.getAttribute("accept-charset"), f.hasAttribute("novalidate"));
                f.action = "";
                f.enctype = "multipart/form-data";
                log.push(f.action === document.URL, f.encoding);
                document.title = log.join();
                </script>
                """,
            url: URL(string: "https://example.org/page?old")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title == "true,get,application/x-www-form-urlencoded,https://example.org/dir/save,"
                + "post,text/plain,pane,UTF-8,true,true,multipart/form-data"
        )
    }

    @Test func submitRequiresAFormAndIgnoresInactiveDocuments() async throws {
        let page = Page(
            html: """
                <form></form>
                <script>
                setTimeout(() => {
                  const f = document.forms[0], log = [];
                  try { f.submit.call(document.body); } catch (error) { log.push(error.name); }
                  f.remove();
                  log.push(f.submit() === undefined);
                  document.implementation.createHTMLDocument().body.appendChild(f);
                  log.push(f.submit() === undefined);
                  document.title = log.join();
                }, 0);
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        while let update = try await page.runDueTask(session: session) {
            #expect(update.navigation == nil)
        }
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "TypeError,true,true")
    }

    @Test func resetUsesCurrentOwnersAndDefaultsAfterCancelableListeners() async throws {
        let page = Page(
            html: """
                <form id=f><textarea>first</textarea><input value=keep></form>
                <form id=g></form><input form=g value=old disabled>
                <script>
                const f = document.querySelector("form"), area = document.querySelector("textarea");
                const [leaving, entering] = document.querySelectorAll("input");
                area.value = leaving.value = entering.value = "edited";
                const log = [];
                document.oninput = document.onchange = e => log.push(e.type);
                document.onreset = e => log.push(e.target === f, area.value);
                f.onreset = () => { f.reset(); return false; };
                f.reset();
                log.push(area.value);
                f.onreset = () => {
                    leaving.setAttribute("form", "g");
                    entering.setAttribute("form", "f");
                    area.defaultValue = "second";
                };
                f.reset();
                log.push(area.value, leaving.value, entering.value);
                area.defaultValue = "third";
                entering.defaultValue = "new";
                log.push(area.value, entering.value);
                document.title = log.join();
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,edited,edited,true,edited,second,edited,old,third,new")
    }

    @Test func resetButtonActivationHonorsClickCancellationAndFieldsetDisabling() async throws {
        let page = Page(
            html: """
                <form id=f><input type=checkbox checked><input type=radio name=x checked>
                <input type=radio name=x checked></form>
                <fieldset disabled><legend><button form=f><span>Clear</span></button></legend>
                <fieldset><legend><input type=reset form=f></legend></fieldset></fieldset>
                <input form=f type=reset>
                <script>
                const [box, a, b, blocked, reset] = document.querySelectorAll("input");
                const button = document.querySelector("button"), log = [];
                button.type = "reset";
                box.checked = false;
                box.indeterminate = true;
                a.checked = true;
                document.onreset = e => log.push(e.type);
                blocked.click();
                button.disabled = true;
                button.click();
                button.disabled = false;
                button.addEventListener("click", e => e.preventDefault(), {once:true});
                button.click();
                log.push(box.checked);
                button.firstChild.click();
                log.push(box.checked, box.indeterminate, a.checked, b.checked);
                box.defaultChecked = false;
                log.push(box.checked);
                a.checked = true;
                reset.click();
                log.push(b.checked);
                document.title = log.join();
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "false,reset,true,true,false,true,false,reset,true")
    }

    @Test func programmaticValuesSurviveChangesToTheirDefaultsWithoutUserEvents() async throws {
        let page = Page(
            html: #"""
                <input value="one"><textarea>initial</textarea>
                <script>
                const field = document.querySelector('input'), area = document.querySelector('textarea');
                let events = 0;
                document.addEventListener('input', () => ++events);
                document.addEventListener('change', () => ++events);
                const seen = [field.value, area.value];
                field.value = "a\r\nb";
                field.defaultValue = 'other';
                area.value = "a\rb\r\nc";
                area.defaultValue = 'updated';
                const copy = area.cloneNode(true);
                copy.textContent = 'new';
                seen.push(field.value, field.defaultValue, area.value === 'a\nb\nc', area.textContent,
                          copy.value === area.value, copy.defaultValue);
                field.value = null;
                seen.push(field.value === '', events);
                document.title = seen.join();
                </script>
                """#,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "one,initial,ab,other,true,updated,true,new,true,0")
    }

    @Test func changingTypeTransfersValuesAccordingToTheNewMode() async throws {
        let page = Page(
            html: """
                <input type=checkbox><input type=range value=1 step=2>
                <script>
                const [field, slider] = document.querySelectorAll('input');
                const seen = [field.value];
                field.setAttribute('type', 'text');
                field.value = '7';
                field.setAttribute('type', 'radio');
                seen.push(field.getAttribute('value'));
                field.setAttribute('type', 'file');
                try { field.value = 'x' } catch (e) { seen.push(e.name, field.value === '') }
                slider.value = '4';
                seen.push(slider.value, slider.defaultValue);
                slider.setAttribute('max', '4');
                seen.push(slider.value);
                document.title = seen.join();
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "on,7,InvalidStateError,true,5,1,3")
    }
}
