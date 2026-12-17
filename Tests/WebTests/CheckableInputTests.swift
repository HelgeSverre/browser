import DOM
import Foundation
import Layout
import Networking
import Testing

@testable import Web

@Suite struct CheckableInputTests {
    private let origin = URL(string: "https://example.org/")!

    @Test func pointerAndSpaceActivateAfterReleaseAndInvalidateCheckedStyles() async throws {
        let page = Page(
            html: """
                <style>input:checked { width: 42px }</style>
                <input type=checkbox>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let input = try #require(page.document.descendants.first { $0.tag == "input" })
        let id = ObjectIdentifier(input)
        let viewport = CGSize(width: 100, height: 80)
        var layout: LayoutEngine? = page.makeLayout(viewport: viewport)
        let space = KeyboardEventDetails(key: " ", code: "Space")
        for (action, width) in [
            (DocumentInput.Action.pointer(.down, target: id, focus: id, mouse: .init()), 13.0),
            (.pointer(.up, target: id, focus: id, mouse: .init()), 42.0),
            (.key(space, down: true), 42.0),
            (.key(space, down: false), 13.0),
        ] {
            let event = DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            let update = try await page.runDueTask(session: session, input: event)
            _ = update?.applyLayout(to: &layout)
            if layout == nil { layout = page.makeLayout(viewport: viewport) }
            #expect(layout?.paint(scroll: 0).frames[id]?.width == CGFloat(width))
            #expect(input["checked"] == nil)
        }
    }

    @Test func checkboxClickExposesTentativeStateAndRollsBackOnCancellation() async throws {
        let page = Page(
            html: """
                <input type=checkbox>
                <script>
                  const box = document.querySelector("input"), log = [];
                  box.indeterminate = true;
                  document.addEventListener("click", e => {
                    log.push(box.matches(":checked"), box.indeterminate);
                    box.click();
                    e.preventDefault();
                  }, { capture: true, once: true });
                  for (const type of ["click", "input", "change"])
                    document.addEventListener(type, e => log.push(e.type));
                  box.click();
                  log.push(box.checked, box.matches(":indeterminate"));
                  box.click();
                  box.defaultChecked = true;
                  box.defaultChecked = false;
                  log.push(box.checked, box.defaultChecked);
                  box.disabled = true;
                  box.click();
                  box.disabled = false;
                  box.remove();
                  box.addEventListener("input", () => log.push("detached"));
                  box.click();
                  log.push(box.checked);
                  document.title = log.join();
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,false,click,false,true,click,input,change,true,false,false")
    }

    @Test func checkednessFollowsTheDefaultUntilAssignedAndSurvivesCloning() async throws {
        let page = Page(
            html: """
                <fieldset disabled><legend><input type=checkbox></legend><input type=checkbox></fieldset>
                <script>
                  const [a,b] = document.querySelectorAll("input");
                  b.click();
                  a.defaultChecked = true;
                  const log = [b.matches(":disabled"), b.checked, a.matches(":enabled"), a.checked];
                  a.checked = true;
                  a.indeterminate = true;
                  const clone = a.cloneNode();
                  clone.defaultChecked = false;
                  log.push(clone.checked, clone.indeterminate, clone.matches("[checked]"));
                  document.title = log.join();
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,false,true,true,true,true,false")
    }

    @Test func radioGroupingFollowsNamesFormOwnershipAndCanceledClicks() async throws {
        let page = Page(
            html: """
                <form id=group><input id=a type=radio name=a checked><input id=b type=radio name=a checked></form>
                <input id=c type=radio name=A form=group checked><input id=d type=radio name=a checked>
                <script>
                  const [a, b, c, d] = document.querySelectorAll("input");
                  const log = [], state = () => log.push([a,b,c,d].filter(n => n.checked).map(n => n.id).join(""));
                  document.addEventListener("input", e => log.push("input"));
                  document.addEventListener("change", e => log.push("change"));
                  state();
                  a.addEventListener("click", e => { state(); e.preventDefault(); }, {once:true});
                  a.click();
                  state();
                  a.click();
                  a.click();
                  c.name = "a";
                  state();
                  a.form.id = "other";
                  a.checked = true;
                  a.defaultChecked = false;
                  state();
                  document.title = log.join();
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "bcd,acd,bcd,input,change,cd,ac")
    }
}
