import DOM
import Foundation
import Networking
import Testing

@testable import Web

/// HTML §4.13.7.
@Suite struct ElementInternalsTests {
    private let url = URL(string: "https://example.test/")!

    private func page(_ body: String) async throws -> Page {
        let page = Page(html: body, url: url)
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        return page
    }

    @Test func attachesOnceToDefinedElementsThatAllowIt() async throws {
        let page = try await page(
            """
            <x-early></x-early><x-late></x-late><script>
              const outcome = action => { try { return action(); } catch (error) { return error.name; } };
              const early = document.querySelector("x-early");
              const log = [outcome(() => early.attachInternals()), outcome(() => document.body.attachInternals())];
              customElements.define("x-early", class extends HTMLElement {
                constructor() { super(); this.internals = this.attachInternals(); }
              });
              log.push(early.internals instanceof ElementInternals, outcome(() => early.attachInternals()));
              log.push(outcome(() => early.internals.setFormValue("a")), outcome(() => early.internals.form));
              customElements.define("x-off", class extends HTMLElement {
                static disabledFeatures = ["internals"];
              });
              log.push(outcome(() => document.createElement("x-off").attachInternals()));
              const late = document.querySelector("x-late");
              late.attachShadow({ mode: "closed" });
              customElements.define("x-late", class extends HTMLElement {});
              log.push(late.attachInternals().shadowRoot === null);
              const closed = document.createElement("x-late");
              const root = closed.attachShadow({ mode: "closed" });
              log.push(closed.attachInternals().shadowRoot === root);
              document.title = log.join("|");
            </script>
            """
        )
        defer { page.close() }
        #expect(
            page.title
                == "NotSupportedError|NotSupportedError|true|NotSupportedError|NotSupportedError|"
                + "NotSupportedError|NotSupportedError|true|true"
        )
    }

    @Test func customStatesFormAnOrderedSetThatSelectorsMatch() async throws {
        let page = try await page(
            """
            <style>x-item:state(Open) { color: rgb(1, 2, 3) }</style><x-item></x-item><script>
              customElements.define("x-item", class extends HTMLElement {
                internals = this.attachInternals();
              });
              const item = document.querySelector("x-item");
              const { states } = item.internals;
              const color = () => getComputedStyle(item).color;
              const log = [states === item.internals.states, color() === "rgb(1, 2, 3)"];
              log.push(states.add("Open") === states, item.matches(":state(Open)"), item.matches(":state(open)"));
              log.push(color() === "rgb(1, 2, 3)");
              states.add("b").add("c").add("b");
              // Entries deleted before the iterator are skipped, and later additions are visited.
              const seen = [];
              for (const name of states) {
                seen.push(name);
                if (name === "b") { states.delete("Open"); states.delete("c"); states.add("d"); }
              }
              log.push(seen.join(""), states.size, [...states.entries()].join(";"));
              log.push(states.keys === states[Symbol.iterator], states.delete("x"));
              states.clear();
              log.push(states.size, item.matches(":state(d)"));
              const invalid = [":state()", ":state(1)", ":state(a b)"].filter(selector => {
                try { item.matches(selector); return false; } catch { return true; }
              });
              log.push(invalid.length);
              document.title = log.join("|");
            </script>
            """
        )
        defer { page.close() }
        #expect(page.title == "true|false|true|true|false|true|Openbd|2|b,b;d,d|true|false|0|false|3")
    }

    private static let control = """
        <script>
          const log = [];
          customElements.define("x-field", class extends HTMLElement {
            static formAssociated = true;
            internals = this.attachInternals();
            connectedCallback() { log.push("connected"); }
            formAssociatedCallback(form) { log.push("form:" + (form && form.id)); }
            formDisabledCallback(disabled) { log.push("disabled:" + disabled); }
            formResetCallback() { log.push("reset"); }
          });
        </script>
        """

    @Test func controlsSubmitTheirValue() async throws {
        let page = try await page(
            Self.control + """
                <form id="f"><x-field name="a"></x-field><x-field></x-field><x-field name="c"></x-field>
                <x-field name="d" disabled></x-field><x-field name="e"></x-field></form><script>
                  const form = document.querySelector("form");
                  const fields = [...form.querySelectorAll("x-field")];
                  fields[0].internals.setFormValue("text");
                  fields[1].internals.setFormValue("unnamed");
                  const data = new FormData();
                  data.append("x", "1");
                  data.append("y", new File(["abc"], "f.txt"));
                  fields[2].internals.setFormValue(data);
                  data.append("z", "later");
                  fields[3].internals.setFormValue("disabled");
                  fields[4].internals.setFormValue("gone");
                  fields[4].internals.setFormValue(null);
                  const entries = [...new FormData(form)].map(([name, value]) => name + "=" + (value.name ?? value));
                  document.title = entries.join("&") + "|" + form.elements.length + "|"
                    + (form.elements.a === fields[0]);
                </script>
                """
        )
        defer { page.close() }
        #expect(page.title == "a=text&x=1&y=f.txt|5|true")
        let form = try #require(page.document.descendants.first { $0.tag == "form" })
        let submission = try #require(FormSubmission(form: form, documentURL: url, baseURL: url))
        #expect(submission.url.query == "a=text&x=1&y=f.txt")
    }

    @Test func controlsTakePartInValidation() async throws {
        let page = try await page(
            Self.control + """
                <form id="f"><label for="a">Label</label><x-field id="a"><i></i></x-field></form><script>
                  const form = document.querySelector("form");
                  const field = document.querySelector("x-field");
                  const { internals } = field;
                  const outcome = action => { try { action(); return "none"; } catch (error) { return error.name; } };
                  const result = [internals.willValidate, form.checkValidity(), internals.validity.valid];
                  result.push(outcome(() => internals.setValidity({ valueMissing: true })));
                  result.push(outcome(() => internals.setValidity({ valueMissing: true }, "Fill in", form)));
                  internals.setValidity({ valueMissing: true, customError: false }, "Fill in", field.firstChild);
                  let invalid = 0;
                  field.addEventListener("invalid", () => invalid++);
                  result.push(internals.validity.valueMissing, internals.validity.customError);
                  result.push(internals.validationMessage, internals.checkValidity(), form.checkValidity(), invalid);
                  result.push(field.matches(":invalid"), form.matches(":invalid"));
                  field.setAttribute("readonly", "");
                  result.push(internals.willValidate, field.matches(":invalid"));
                  internals.setValidity({});
                  result.push(internals.validationMessage === "", internals.validity.valid);
                  result.push(internals.labels.length, internals.labels === internals.labels);
                  result.push(internals.form === form, document.querySelector("label").control === field);
                  document.title = result.join("|");
                </script>
                """
        )
        defer { page.close() }
        #expect(
            page.title
                == "true|true|true|TypeError|NotFoundError|true|false|Fill in|false|false|2|true|true|"
                + "false|false|true|true|1|true|true|true"
        )
    }

    @Test func callbacksFollowTheFormOwnerDisabledStateAndReset() async throws {
        let page = try await page(
            Self.control + """
                <form id="f"></form><form id="g"></form><fieldset></fieldset><script>
                  const [f, g] = document.forms;
                  const fieldset = document.querySelector("fieldset");
                  const field = document.createElement("x-field");
                  const step = action => { log.push("/"); action(); };
                  step(() => f.append(field));
                  step(() => field.setAttribute("form", "g"));
                  step(() => g.reset());
                  step(() => { g.id = "h"; });
                  step(() => field.removeAttribute("form"));
                  step(() => field.setAttribute("disabled", ""));
                  log.push(field.matches(":disabled"));
                  step(() => field.removeAttribute("disabled"));
                  log.push(field.matches(":enabled"));
                  step(() => fieldset.append(field));
                  step(() => { fieldset.disabled = true; });
                  step(() => field.remove());
                  document.title = log.join(" ");
                </script>
                """
        )
        defer { page.close() }
        #expect(
            page.title
                == "/ form:f connected / form:g / reset / form:null / form:f / disabled:true true "
                + "/ disabled:false true / form:null connected / disabled:true / disabled:false"
        )
    }
}
