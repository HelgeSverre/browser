import Foundation
import Networking
import Testing
import Web

@Suite struct SelectTests {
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
                for (const tag of ['select', 'hr', 'option', 'datalist', 'selectedcontent', 'optgroup']) {
                  const parent = document.createElement(tag);
                  parent.append(document.createElement('option'));
                  group.append(parent);
                }
                const after = list === s.options && list.item(1) === null && !list.b &&
                    other.options[0] === b && b.index === 0 && other.length === 2;
                document.title = [initial, after, ...[...list].map(o => o.value)].join();
                """
        )
        #expect(result == "true,true,A")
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
