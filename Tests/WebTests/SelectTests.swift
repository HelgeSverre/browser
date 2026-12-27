import CSS
import DOM
import Foundation
import Networking
import Testing
import Web

@Suite struct SelectTests {
    @Test func listBoxSelectsEnabledRowsAndNotifiesOnlyForUserChanges() async throws {
        let page = Page(
            html: """
                <title>Log</title><select multiple><option>A<optgroup disabled label=Group><option>B</optgroup>
                <option hidden>C<option style="display:none">D<option>E<option>F</select>
                <script>
                  const s = document.querySelector("select");
                  const selected = s.selectedOptions;
                  s.addEventListener("keydown", e => e.preventDefault(), {once:true});
                  s.addEventListener("mousedown", e => e.preventDefault(), {once:true});
                  s.addEventListener("input", () => document.title += s.value + selected.length);
                  s.addEventListener("change", () => document.title += document.querySelectorAll("option:checked").length);
                  s.value = "A";
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let select = try #require(page.document.descendants.first { $0.tag == "select" })
        let id = ObjectIdentifier(select)
        func send(_ action: DocumentInput.Action) async throws {
            let input = DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            let update = try await page.runDueTask(session: session, input: input)
            #expect(update?.selectPicker == nil)
        }
        try await send(.focus(id))
        var down = KeyboardEventDetails(key: "ArrowDown", code: "ArrowDown")
        down.modifiers.shiftKey = true
        try await send(.key(down, down: true))
        #expect(page.title == "Log")
        try await send(.key(down, down: true))
        #expect(page.title == "LogA22")
        func click(_ index: Int, toggle: Bool = false, extend: Bool = false, dragTo: Int? = nil) async throws
        {
            var mouse = MouseEventDetails()
            mouse.modifiers.metaKey = toggle
            mouse.modifiers.shiftKey = extend
            let row = ObjectIdentifier(select.options[index])
            try await send(.pointer(.down, target: row, focus: id, mouse: mouse))
            let end = ObjectIdentifier(select.options[dragTo ?? index])
            try await send(.pointer(.up, target: end, focus: id, mouse: mouse))
        }
        try await click(5)
        try await click(1)
        try await click(2)
        #expect(page.title == "LogA22")
        try await click(0, toggle: true)
        try await click(5, extend: true)
        try await click(5, extend: true)
        #expect(page.title == "LogA22E11A33")
        try await click(4, dragTo: 5)
        var home = KeyboardEventDetails(key: "Home", code: "Home")
        home.modifiers.ctrlKey = true
        try await send(.key(home, down: true))
        #expect(page.title == "LogA22E11A33E22")
        try await send(.key(KeyboardEventDetails(key: " ", code: "Space"), down: true))
        #expect(page.title == "LogA22E11A33E22A33")
        try await click(0)
        try await send(.edit(.selectAll, target: id))
        try await send(.edit(.selectAll, target: id))
        #expect(page.title.hasSuffix("A11A33"))
        #expect(page.diagnostics.isEmpty)
    }

    @Test func listBoxMovesFromTheSelectionLeftByKeydown() async throws {
        let page = Page(
            html: """
                <select size=3 onkeydown="this.selectedIndex = 0" oninput="document.title += this.value">
                  <option selected>A<option>B<option>C
                </select>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let select = try #require(page.document.descendants.first { $0.tag == "select" })
        let key = KeyboardEventDetails(key: "ArrowDown", code: "ArrowDown")
        let actions: [DocumentInput.Action] = [
            .focus(ObjectIdentifier(select)), .key(key, down: true), .key(key, down: true),
        ]
        for action in actions {
            let input = DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            _ = try await page.runDueTask(session: session, input: input)
        }
        #expect(page.title == "BB")
    }

    private func run(_ markup: String, script: String) async throws -> String {
        let page = Page(
            html: "\(markup)<script>\(script)</script>",
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        return page.title
    }

    @Test func formResetRestoresEveryOptionBeforeChoosingTheSingleWinner() async throws {
        let result = try await run(
            """
            <form><select><option selected>A<option selected>B</select>
            <select multiple><option selected>A<option selected>B</select>
            <select><option disabled>A<option>B</select></form>
            """,
            script: """
                const [single, many, fallback] = document.querySelectorAll("select");
                single.selectedIndex = 0;
                many.selectedIndex = 1;
                fallback.selectedIndex = -1;
                document.querySelector("form").reset();
                const log = [single.value, many.selectedOptions.length, fallback.value];
                many.options[1].defaultSelected = false;
                log.push(many.selectedOptions.length);
                document.title = log.join();
                """
        )
        #expect(result == "B,2,B,1")
    }

    @Test func pickerCommitsLiveSelectionBeforeBubblingEvents() async throws {
        let page = Page(
            html: """
                <title></title><select><option>One</option><optgroup disabled label="Group"><option>X</option></optgroup>
                <option value="two" label="Two">Other</option></select>
                <script>
                  const s = document.querySelector("select");
                  for (const type of ["input", "change"]) {
                    document.addEventListener(type, e => {
                      if (e.target === s)
                        document.title += [type, s.value, s.selectedIndex, e.composed].join(":") + ";";
                    });
                  }
                  s.addEventListener("keydown", e => e.preventDefault(), {once:true});
                  s.value = "two";
                  s.selectedIndex = 0;
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let select = try #require(page.document.descendants.first { $0.tag == "select" })
        let id = ObjectIdentifier(select)
        func send(_ action: DocumentInput.Action) async throws -> Page.TaskUpdate? {
            let input = DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            return try await page.runDueTask(session: session, input: input)
        }
        _ = try await send(.focus(id))
        let key = KeyboardEventDetails(key: " ", code: "Space")
        let canceled = try await send(.key(key, down: true))
        #expect(canceled?.canceled == true)
        #expect(canceled?.selectPicker == nil)
        func open() async throws -> SelectPicker {
            let update = try await send(.key(key, down: true))
            #expect(update?.handledKeyboardActivation == true)
            return try #require(update?.selectPicker)
        }
        let isOpen = ElementSelector("select:open")
        for choice in [nil, 0, 1] {
            let picker = try await open()
            #expect(isOpen.matches(select))
            _ = try await send(.select(picker.id, index: choice))
            #expect(!isOpen.matches(select))
            _ = try await send(.select(picker.id, index: 2))
            #expect(select.selectedIndex == 0)
        }
        let stale = try await open()
        select.options[2].setAttribute("disabled", value: "")
        _ = try await send(.select(stale.id, index: 2))
        select.options[2].removeAttribute("disabled")
        #expect(page.title.isEmpty)
        let picker = try await open()
        let update = try await send(.select(picker.id, index: 2))
        #expect(update?.needsLayout == true)
        #expect(page.title == "input:two:2:true;change:two:2:false;")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func liveOptionsFollowOwnershipAndTreeOrder() async throws {
        let result = try await run(
            "<select><option id=a>A</option><optgroup><option name=b>B</option></optgroup></select><select></select>",
            script: """
                const [s, other] = document.querySelectorAll('select'), list = s.options;
                const group = s.lastChild, b = list.namedItem('b');
                const initial = list instanceof HTMLOptionsCollection && list instanceof HTMLCollection &&
                    list.a === list[0] && list.item(1) === b && b.index === 1 && s[1] === b;
                const wrap = document.createElement('div');
                wrap.append(group);
                other.append(wrap);
                other.required = true;
                b.value = '';
                const validity = other.validity;
                wrap.prepend(b);
                const wrapped = validity.valueMissing && other.matches(':invalid');
                group.append(b);
                const grouped = validity.valid && other.checkValidity();
                for (const tag of ['select', 'hr', 'option', 'datalist', 'selectedcontent', 'optgroup']) {
                  const parent = document.createElement(tag);
                  parent.append(document.createElement('option'));
                  group.append(parent);
                }
                const after = list === s.options && list.item(1) === null && !list.b &&
                    other.options[0] === b && b.index === 0 && other.length === 2;
                document.title = [initial, wrapped, grouped, after, ...[...list].map(o => o.value)].join();
                """
        )
        #expect(result == "true,true,true,true,A")
    }

    @Test func indexedOptionsMutateTheOwningParentWithoutInputEvents() async throws {
        let result = try await run(
            "<select><option>A</option><optgroup><option>B</option></optgroup></select>",
            script: """
                const s = document.querySelector("select"), list = s.options, group = s.lastChild;
                const seen = [], old = s[1], choice = new Option("C", "c", false, true);
                s.oninput = s.onchange = () => seen.push("event");
                const observer = new MutationObserver(() => {});
                observer.observe(s, {childList: true, subtree: true});
                list.add(old, old);
                seen.push(observer.takeRecords().length);
                s.add(old, 1);
                seen.push(observer.takeRecords().some(r => r.addedNodes[0] === old));
                s[1] = choice;
                const record = observer.takeRecords()[0];
                seen.push(record.target === group, record.removedNodes[0] === old,
                    record.addedNodes[0] === choice, list[1] === choice, s.value);
                list[4] = new Option("D");
                const [fill, append] = observer.takeRecords();
                seen.push(fill.target === s, fill.addedNodes.length, append.addedNodes[0] === s[4]);
                list.length = 1;
                seen.push(group.parentNode === s, group.children.length, s.value);
                s[0] = null;
                seen.push(list.length, s.selectedIndex);
                document.title = seen.join();
                """
        )
        #expect(result == "0,true,true,true,true,true,c,true,2,true,true,0,A,0,-1")
    }

    @Test func optionMutationValidatesBeforeChangingTheTree() async throws {
        let result = try await run(
            "<select><option name=add>A</option></select>",
            script: """
                const s = document.querySelector("select"), list = s.options, a = s[0], seen = [];
                const b = new Option("B");
                for (const act of [
                  () => list.add(a, b), () => s.add(b, s), () => list.remove(),
                  () => { s[0] = document.createElement("optgroup"); }
                ]) {
                  try { act(); } catch (error) { seen.push(error.name); }
                }
                list["01"] = "ordinary";
                s.length = -1;
                list.length = 100001;
                seen.push(list["01"], s.length, s[0] === a, b.parentNode === null);
                document.title = seen.join();
                """
        )
        #expect(result == "NotFoundError,NotFoundError,TypeError,TypeError,ordinary,1,true,true")
    }

    @Test func singleSelectionTracksMutationsAndOptionText() async throws {
        let result = try await run(
            """
            <select><optgroup disabled><option>X</option></optgroup>
            <option> White   space </option><option value=z>Z</option></select>
            """,
            script: """
                const s = document.querySelector('select'), list = s.options, selected = s.selectedOptions;
                const [x, y, z] = list;
                const seen = [s.value, x.disabled, y.selected, y.defaultSelected];
                z.defaultSelected = true;
                seen.push(s.selectedIndex, selected[0] === z);
                y.selected = true;
                y.defaultSelected = true;
                y.defaultSelected = false;
                seen.push(list.selectedIndex, z.defaultSelected);
                s.value = 'missing';
                seen.push(s.selectedIndex, selected.length);
                list.selectedIndex = 2;
                z.remove();
                seen.push(s.selectedIndex, z.selected);
                y.text = ' A  B ';
                seen.push(s.value);
                y.value = '';
                seen.push(y.text, s.value === '');
                s.innerHTML = '<option>new<option selected>last';
                seen.push(list.length, selected[0] === list[1], s.value);
                document.title = seen.join();
                """
        )
        #expect(result == "White space,false,true,false,2,true,1,true,-1,0,1,true,A B,A B,true,2,true,last")
    }

    @Test func writtenAndImplicitlyClosedOptionsJoinTheList() async throws {
        let result = try await run(
            """
            <select><script>document.write('<option selected>A</option>')</script>
            <option>B<optgroup><option>C<optgroup><option>D</select>
            """,
            script: """
                const s = document.querySelector("select");
                document.title = [s.value, s.lastChild.tagName, ...[...s].map(o => o.value)].join();
                """
        )
        #expect(result == "A,OPTGROUP,A,B,C,D")
    }

    @Test func optionFactoryDistinguishesCurrentAndDefaultSelection() async throws {
        let result = try await run(
            "<select><option selected>A</option></select>",
            script: """
                const s = document.querySelector("select");
                const a = new Option("B", "b", true), b = new Option("C", "c", false, true);
                s.append(a);                s.insertBefore(b, s.firstChild);
                try { Option(); } catch (error) {
                  if (error instanceof TypeError && Option.prototype === HTMLOptionElement.prototype &&
                      a instanceof Option && b.constructor === HTMLOptionElement)
                    document.title = [a.defaultSelected, a.selected, b.defaultSelected, s.value].join();
                }
                """
        )
        #expect(result == "true,false,false,c")
    }

    @Test func multipleSelectionAndExplicitAssignment() async throws {
        let result = try await run(
            "<select multiple><option selected>A</option><option selected>B</option><option>B</option></select>",
            script: """
                const s = document.querySelector('select'), selected = s.selectedOptions;
                const seen = [s.multiple, s.value, selected.length];
                s.value = 'B';
                seen.push(s.selectedIndex, selected.length);
                s.options[0].selected = true;
                s.multiple = false;
                seen.push(s.value, selected.length);
                s.size = 2;
                s.options[0].selected = false;
                seen.push(s.selectedIndex);
                s.options[0].disabled = true;
                s.size = 1;
                seen.push(s.value);
                s.selectedIndex = -1;
                seen.push(s.value === '');
                document.title = seen.join();
                """
        )
        #expect(result == "true,A,2,1,1,A,1,-1,B,true")
    }
}
