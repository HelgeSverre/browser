import Foundation
import Networking
import Testing
import Web

@Suite struct ControlValueTests {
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
