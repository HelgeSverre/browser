import DOM
import Foundation
import Networking
import Testing

@testable import Web

@Suite struct LabelTests {
    private let origin = URL(string: "https://example.org/")!

    private func check(_ markup: String, _ script: String) async throws {
        let page = Page(
            html: """
                \(markup)
                <script>
                  function check(ok, message) { if (!ok) throw new Error(message); }
                  try {
                    \(script)
                    document.title = "passed";
                  } catch (error) { document.title = String(error); }
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "passed")
    }

    @Test func labelsStayLiveAcrossChangesToTypeIDAndTree() async throws {
        try await check(
            """
            <form id=owner></form><div id=item></div><label for=item></label>
            <label><input type=hidden><input id=item form=owner><button></button></label>
            """,
            """
            const [outer, inner] = document.querySelectorAll("label");
            const [hidden, field] = document.querySelectorAll("input");
            const list = field.labels;
            check(outer.control === null, "first ID match is not labelable");
            check(inner.control === field && hidden.labels === null, "skip hidden inputs");
            check(inner.form === document.querySelector("form"), "control's form owner");
            check(list instanceof NodeList && list.length === 1, "live list");
            document.querySelector("div").remove();
            check(list[0] === outer && list.item(1) === inner, "tree order");
            field.type = "hidden";
            check(list.length === 0 && field.labels === null, "hidden control");
            check(inner.control.tagName === "BUTTON", "next labelable descendant");
            field.type = "text";
            outer.htmlFor = "";
            check(field.labels === list && list.length === 1, "retained list");
            check(outer.getAttribute("for") === "", "reflected htmlFor");
            outer.htmlFor = "item";
            inner.remove();
            check(list.length === 1 && list[0] === inner && outer.control === null, "detached tree");
            """
        )
    }

    @Test func nestedClickForwardsOnceAfterDispatchAndHonorsCancellation() async throws {
        try await check(
            "<label><span>Caption</span><input type=checkbox><button><b>Other</b></button></label>",
            """
            const label = document.querySelector("label"), box = document.querySelector("input");
            const span = document.querySelector("span"), log = [];
            document.addEventListener("click", e => log.push(e.target.tagName));
            for (const type of ["input", "change"]) box.addEventListener(type, e => log.push(type));
            box.addEventListener("click", e => {
              log.push(e.isTrusted, box.checked);
              label.click();
            });
            label.addEventListener("click", e => e.preventDefault(), {once:true});
            span.click();
            span.dispatchEvent(new MouseEvent("click"));
            document.querySelector("b").click();
            check(log.join() === "SPAN,B" && !box.checked, "canceled, nonbubbling and interactive clicks");
            log.length = 0;
            span.click();
            check(log.join() === "SPAN,false,true,LABEL,INPUT,input,change", "forwarded click");
            check(document.activeElement === box, "focus the activated control");
            log.length = 0;
            box.click();
            check(log.join() === "false,false,LABEL,INPUT,input,change", "direct control click");
            log.length = 0;
            label.remove();
            label.click();
            check(log.join() === "false,true" && box.checked, "detached click without input or change");
            """
        )
    }

    @Test func forwardedRadioClickHonorsDisabledFieldsetsAndRestoresCanceledSelection() async throws {
        try await check(
            """
            <input type=radio name=g checked>
            <fieldset disabled><legend><input id=a type=radio name=g></legend>
            <legend><input id=b type=radio name=g></legend></fieldset>
            <label for=b></label>
            """,
            """
            const [old, first, second] = document.querySelectorAll("input");
            const label = document.querySelector("label"), log = [];
            for (const type of ["click", "input", "change"])
              document.addEventListener(type, e => log.push(e.type));
            label.click();
            check(log.join() === "click" && !second.checked, "only first legend exempt");
            label.addEventListener("click", () => { label.htmlFor = "a"; }, {once:true});
            first.addEventListener("click", e => {
              log.push(old.checked, first.checked);
              e.preventDefault();
            }, {once:true});
            log.length = 0;
            label.click();
            check(log.join() === "click,false,true,click" && old.checked && !first.checked, "rollback");
            log.length = 0;
            label.click();
            check(log.join() === "click,click,input,change" && !old.checked && first.checked, "commit");
            """
        )
    }

    @Test func pointerFocusesControlBetweenLabelAndTrustedControlClicks() async throws {
        let page = Page(
            html: """
                <label for=field>Caption</label><input id=field>
                <script>
                  const fieldNode = document.querySelector("input"), log = [];
                  document.querySelector("label").addEventListener("click", () => log.push("label"));
                  fieldNode.addEventListener("focus", () => log.push("focus"));
                  fieldNode.addEventListener("click", e => {
                    log.push(e.isTrusted, e.shiftKey, e.detail, document.activeElement === fieldNode);
                    document.title = log.join();
                  });
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let label = try #require(page.document.descendants.first { $0.tag == "label" })
        var mouse = MouseEventDetails()
        mouse.modifiers.shiftKey = true
        mouse.detail = 1
        for phase in [DocumentInput.PointerPhase.down, .up] {
            let action = DocumentInput.Action.pointer(
                phase,
                target: ObjectIdentifier(label),
                focus: nil,
                mouse: mouse
            )
            _ = try await page.runDueTask(
                session: session,
                input: DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            )
        }
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "label,focus,true,true,1,true")
    }
}
