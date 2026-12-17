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
