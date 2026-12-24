import Foundation
import Networking
import Testing

@testable import Web

/// WAI-ARIA §10 and HTML §2.6.2.
@Suite struct AriaReflectionTests {
    private func title(_ body: String) async throws -> String {
        let page = Page(html: body, url: URL(string: "https://example.test/")!)
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        return page.title
    }

    @Test func stringPropertiesReflectTheirAttributesAndNullRemovesThem() async throws {
        let result = try await title(
            """
            <p></p><script>
              const p = document.querySelector("p");
              const names = Object.getOwnPropertyNames(Element.prototype)
                .filter(name => name === "role" || /^aria.*(?<!Elements?)$/.test(name));
              const failures = [];
              for (const name of names) {
                const attribute = name === "role" ? name : "aria-" + name.slice(4).toLowerCase();
                if (p[name] !== null) failures.push(name + " starts as " + p[name]);
                p[name] = "Value";
                if (p.getAttribute(attribute) !== "Value") failures.push(name + " did not set " + attribute);
                p.setAttribute(attribute, "x");
                if (p[name] !== "x") failures.push(name + " did not read " + attribute);
                p[name] = null;
                if (p.hasAttribute(attribute)) failures.push(name + " was not removed");
              }
              const svg = document.createElementNS("http://www.w3.org/2000/svg", "g");
              svg.ariaLabel = "Shape";
              document.title = failures.join() || names.length + svg.getAttribute("aria-label");
            </script>
            """
        )
        #expect(result == "44Shape")
    }

    @Test func elementReferencesResolveIDsAndKeepExplicitElementsInScope() async throws {
        let result = try await title(
            """
            <i id="one"></i><i id="two"></i><p aria-labelledby="two missing one" aria-activedescendant="one"></p>
            <div></div><script>
              const p = document.querySelector("p");
              const [one, two] = document.querySelectorAll("i");
              const log = [];
              const check = value => log.push(+value);
              const same = (list, ...expected) =>
                list.length === expected.length && list.every((item, i) => item === expected[i]);
              check(same(p.ariaLabelledByElements, two, one));
              check(p.ariaLabelledByElements === p.ariaLabelledByElements);
              check(Object.isFrozen(p.ariaLabelledByElements));
              check(p.ariaActiveDescendantElement === one && p.ariaOwnsElements === null);
              const free = document.createElement("b");
              p.ariaLabelledByElements = [free, one];
              check(p.getAttribute("aria-labelledby") === "" && same(p.ariaLabelledByElements, one));
              document.body.append(free);
              check(same(p.ariaLabelledByElements, free, one));
              const shadow = document.querySelector("div").attachShadow({ mode: "open" });
              shadow.innerHTML = "<u></u><s></s>";
              p.ariaActiveDescendantElement = shadow.firstChild;
              check(p.ariaActiveDescendantElement === null);
              shadow.lastChild.ariaActiveDescendantElement = one;
              check(shadow.lastChild.ariaActiveDescendantElement === one);
              p.setAttribute("aria-labelledby", "two");
              check(same(p.ariaLabelledByElements, two));
              p.ariaLabelledByElements = null;
              check(!p.hasAttribute("aria-labelledby") && p.ariaLabelledByElements === null);
              try { p.ariaOwnsElements = [document]; } catch (error) { check(error instanceof TypeError); }
              document.title = log.join("");
            </script>
            """
        )
        #expect(result == String(repeating: "1", count: 11))
    }

    @Test func partReflectsTokensAndSelectsAcrossTheShadowBoundary() async throws {
        let result = try await title(
            """
            <style>div::part(label) { color: rgb(1, 2, 3) }</style><div></div><script>
              const root = document.querySelector("div").attachShadow({ mode: "open" });
              const label = root.appendChild(document.createElement("p"));
              const before = getComputedStyle(label).color;
              label.part.add("label", "wide");
              const after = getComputedStyle(label).color;
              label.part = "other";
              document.title = [before === after, after, label.getAttribute("part"),
                label.part.contains("other"), label.part === label.part].join("|");
            </script>
            """
        )
        #expect(result == "false|rgb(1, 2, 3)|other|true|true")
    }
}
