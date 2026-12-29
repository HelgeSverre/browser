import DOM
import Foundation
import Networking
import Testing
import Web

@Suite struct ControlValueTests {
    @Test func colorInputsNormalizeNamedValues() async throws {
        let page = Page(
            html: """
                <input id=markup type=color value=red>
                <input id=assigned type=color>
                <input id=changed>
                <script>
                const markup = document.getElementById("markup");
                const assigned = document.getElementById("assigned");
                const changed = document.getElementById("changed");
                assigned.value = "AliceBlue";
                const named = assigned.value;
                assigned.value = "transparent";
                changed.value = "red";
                changed.type = "color";
                document.title = [markup.value, named, assigned.value, changed.value].join("/");
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "#ff0000/#f0f8ff/#000000/#ff0000")
    }

    @Test func temporalConstraintsUseCalendarStepsAndPermitRangesAcrossMidnight() async throws {
        let page = Page(
            html: """
                <form>
                <input type=date min=2024-02-28 step=2 value=2024-03-01>
                <input type=week value=2020-W53>
                <input type=month min=2023-12 step=2 value=2024-01>
                <input type=time min=23:00 max=01:00 value=00:15>
                <input type=datetime-local value="2024-02-29 14:30:00.000">
                </form>
                <script>
                const [date, week, month, time, local] = document.forms[0].elements;
                const log = [date.validity.valid, week.value, month.validity.stepMismatch,
                    time.validity.valid, local.value];
                date.value = "2023-02-29";
                week.value = "2021-W53";
                time.value = "12:00";
                log.push(date.value === "", week.value === "",
                    time.validity.rangeUnderflow && time.validity.rangeOverflow);
                document.title = log.join();
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,2020-W53,true,true,2024-02-29T14:30,true,true,true")
    }

    @Test func patternsMatchWholeValuesAndEachEmailAddress() async throws {
        let page = Page(
            html: #"""
                <form><input value=green><input type=email multiple value="a@b, c@d"></form>
                <script>
                const form = document.forms[0], [text, list] = form.elements;
                const flags = text.validity;
                text.pattern = "g|green";
                const log = [flags.valid];
                text.pattern = "een";
                log.push(flags.patternMismatch, form.matches(":invalid"));
                text.pattern = "(";
                log.push(flags.valid);
                text.pattern = "[\\p{Letter}--[g]]+";
                log.push(flags.patternMismatch);
                text.value = "";
                list.pattern = ".@b";
                log.push(flags.valid, list.validity.patternMismatch);
                list.pattern = ".@[bd]";
                log.push(form.checkValidity());
                document.title = log.join();
                </script>
                """#,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,true,true,true,true,true,true,true")
    }

    @Test(arguments: ["<input>", "<textarea></textarea>"])
    func lengthValidityUsesTheLastUserEditInUTF16Units(_ markup: String) async throws {
        let page = Page(
            html: """
                \(markup)
                <script>
                const field = document.querySelector("input, textarea"), state = field.validity;
                field.minLength = 3;
                field.oninput = () => {
                    field.defaultValue = field.value;
                    if (field.localName === "textarea") field.replaceChildren("replacement");
                    const log = [state.tooShort, field.minLength, field.maxLength];
                    field.maxLength = 1;
                    log.push(state.tooLong);
                    field.value = "long";
                    log.push(state.tooLong);
                    try { field.minLength = -2; } catch (e) { log.push(e.name); }
                    document.title = log.join();
                };
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let field = try #require(page.document.descendants.first { $0.isTextEntryControl })
        let id = ObjectIdentifier(field)
        for action in [
            DocumentInput.Action.focus(id), .edit(.insert("😀", replacing: nil, composing: false), target: id),
        ] {
            let input = DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            _ = try await page.runDueTask(session: session, input: input)
        }
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,3,-1,true,false,IndexSizeError")
    }

    @Test func liveValiditySeparatesStoredErrorsFromEligibilityAndReset() async throws {
        let page = Page(
            html: #"""
                <form><fieldset disabled><legend><input required></legend>
                    <textarea required></textarea>
                </fieldset></form>
                <script>
                const form = document.forms[0], [group, field, area] = form.elements;
                const flags = area.validity, checks = [];
                checks.push(flags instanceof ValidityState && flags === area.validity,
                    !group.willValidate && field.willValidate && !area.willValidate,
                    flags.valid && !flags.valueMissing && area.validationMessage === "");
                group.disabled = false;
                checks.push(flags.valueMissing && !flags.valid && area.validationMessage.length > 0);
                area.value = "x";
                area.setCustomValidity("bad\r\n\uD801");
                checks.push(flags.customError && !flags.valueMissing && area.validationMessage === "bad\n\uD801");
                area.readOnly = true;
                checks.push(flags.customError && !flags.valid && area.checkValidity() && !area.validationMessage);
                form.reset();
                area.readOnly = false;
                checks.push(flags.customError && flags.valueMissing && !area.checkValidity());
                area.setCustomValidity("");
                area.required = false;
                checks.push(flags.valid && !area.validationMessage && area.matches(":valid"));
                flags.valid = false;
                checks.push(flags.valid && !Object.hasOwn(flags, "valid"));
                try { new ValidityState(); } catch(e) { checks.push(e.name === "TypeError"); }
                const getter = Object.getOwnPropertyDescriptor(ValidityState.prototype, "valid").get;
                try { getter.call(field); } catch(e) { checks.push(e.name === "TypeError"); }
                document.title = checks.join();
                </script>
                """#,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,true,true,true,true,true,true,true,true,true,true")
    }

    @Test func validityTracksConcurrentFailuresAndTypeChanges() async throws {
        let page = Page(
            html: """
                <input type=number min=1 max=5 step=2>
                <script>
                const field = document.querySelector("input"), flags = field.validity;
                const checks = [flags.valid];
                field.value = "6";
                checks.push(flags.rangeOverflow && flags.stepMismatch && !flags.valid);
                field.value = "-1";
                checks.push(flags.rangeUnderflow && !flags.rangeOverflow && !flags.stepMismatch);
                field.type = "email";
                checks.push(!flags.rangeUnderflow && flags.typeMismatch);
                field.value = "test@example.org";
                checks.push(flags.valid && !flags.badInput && !flags.patternMismatch);
                document.title = checks.join();
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,true,true,true,true")
    }

    @Test func nonemptyValuesRespectTheInputTypeAndNumberRange() async throws {
        let page = Page(
            html: """
                <form><input type=email multiple value="a@b, bad"><input type=url value=relative>
                <input type=number min=1 max=6 step=2 value=2><input type=checkbox required></form>
                <script>
                const form = document.forms[0], [email, link, number, box] = form.elements;
                const log = [form.querySelectorAll(":invalid").length];
                email.value = "a@b, c@example.org";
                link.value = "https://example.org:65536/";
                log.push(link.validity.typeMismatch);
                link.value = "https://example.org:65535/";
                box.checked = true;
                number.value = "7";
                log.push(form.querySelectorAll(":invalid").length);
                number.value = "5";
                log.push(form.checkValidity());
                document.title = log.join();
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "4,true,1,true")
    }

    @Test func validationUsesCurrentOwnersAndSnapshotsInvalidControlsBeforeDispatch() async throws {
        let page = Page(
            html: """
                <input form=f required><form id=f>
                <select required><option value="">Pick<option value="">Other</select>
                <textarea required readonly></textarea><input disabled required>
                <input type=radio name=g required><input type=radio name=g checked>
                </form>
                <script>
                const form = document.forms[0], [field, list, area, disabled] = form.elements;
                const log = [form.matches(":invalid"), area.willValidate, disabled.matches(":valid")];
                field.oninvalid = event => {
                    log.push(event.bubbles, event.cancelable);
                    field.value = "filled";
                    list.selectedIndex = 1;
                    event.preventDefault();
                };
                list.oninvalid = () => log.push("list");
                log.push(form.checkValidity(), form.matches(":valid"));
                area.required = false;
                area.readOnly = false;
                area.setCustomValidity("fix");
                log.push(area.checkValidity(), form.matches(":invalid"));
                area.setCustomValidity("");
                log.push(form.checkValidity());
                document.title = log.join();
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,false,false,false,true,list,false,true,false,true,true")
    }

    @Test func reflectedAttributesAndLiveValuesKeepCodeUnitsUntilFormEntryCreation() async throws {
        let page = Page(
            html: #"""
                <form><input></form>
                <script>
                const form = document.forms[0], field = form.elements[0];
                const high = "\uD800", low = "\uDC01", repaired = "\uFFFD";
                field.name = {toString() { return "k" + high; }};
                const name = field.getAttributeNode("name");
                field.value = low + "\nX";
                const data = new FormData(form);
                const checks = [
                  field.name === "k" + high && name.value === field.name,
                  field.value === low + "X",
                  data.get("k" + repaired) === repaired + "X"
                ];
                field.setAttribute("value", high);
                field.setRangeText("!", 1, 2);
                checks.push(field.value === low + "!" && field.defaultValue === high);
                form.reset();
                checks.push(field.value === high);
                field.setRangeText(low, 1, 1, "end");
                checks.push(field.value === high + low && field.selectionStart === 2);
                const observer = new MutationObserver(() => {});
                observer.observe(field, {attributes: true, attributeOldValue: true});
                field.removeAttribute("name");
                checks.push(name.value === "k" + high && field.name === "" &&
                  observer.takeRecords()[0].oldValue === name.value);
                name.value = low;
                field.setAttributeNode(name);
                checks.push(field.name === low && field.cloneNode().getAttribute("name") === low);
                field.name = repaired;
                field.value = "ok";
                checks.push(name.value === repaired && field.value === "ok");
                document.title = checks.join();
                </script>
                """#,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,true,true,true,true,true,true,true,true")
    }

    @Test func controlSanitizationPreservesSurrogatesAndDistinctRadioNames() async throws {
        let page = Page(
            html: #"""
                <form><input type=email multiple><textarea></textarea><input type=radio><input type=radio></form>
                <script>
                const [field, area, a, b] = document.forms[0].elements;
                const left = "\uD803", right = "\uDFFF", pair = left + right;
                field.value = " " + left + " , " + right + " ";
                const log = [field.value === left + "," + right];
                field.type = "text";
                field.value = left + "\r\n" + right;
                area.value = left + "\r\n" + right;
                log.push(field.value === pair, area.value === left + "\n" + right);
                a.name = left;
                b.name = right;
                a.checked = b.checked = true;
                log.push(a.checked && b.checked);
                a.name = b.name = "group";
                a.value = left;
                b.value = right;
                const group = document.forms[0].elements.namedItem("group");
                group.value = right;
                log.push(b.checked && group.value === right);
                document.title = log.join();
                </script>
                """#,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,true,true,true,true")
    }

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

    @Test func textAreaDefaultsPreserveDirectTextUntilFormEntryCreation() async throws {
        let page = Page(
            html: #"""
                <form><textarea name="field"></textarea></form>
                <script>
                const form = document.forms[0], area = form.elements[0];
                const high = "\uD834", low = "\uDD1E";
                area.defaultValue = low + "\r\n";
                const checks = [area.firstChild.data === low + "\r\n", area.value === low + "\n"];
                area.value = "dirty";
                const nested = document.createElement("i");
                nested.textContent = "inner";
                area.append(nested, high);
                area.firstChild.replaceData(0, 1, high);
                checks.push(area.defaultValue === high + "\r\n" + high, area.value === "dirty");
                form.reset();
                checks.push(area.value === high + "\n" + high,
                  new FormData(form).get("field") === "\uFFFD\n\uFFFD");
                document.title = checks.join();
                </script>
                """#,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,true,true,true,true,true")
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
