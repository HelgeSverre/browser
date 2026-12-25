import Foundation
import Networking
import Testing
import Web

@Suite struct StyleRuleTests {
    private func run(_ html: String) async throws -> [String] {
        let page = Page(html: html, url: URL(string: "https://example.test/")!)
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 200, height: 100))
        )
        #expect(page.diagnostics.isEmpty)
        return page.title.components(separatedBy: " | ")
    }

    @Test func atRulesHaveTheirInterfaceTypeAndText() async throws {
        let results = try await run(
            """
            <style>
              @layer base, theme.dark;
              @layer base { p { color: red } }
              @supports (width: 1px) and (not (unknown: 1)) { p { top: 1px } }
              @property --gap { syntax: "<length>"; inherits: false; initial-value: 4px }
              @page wide:first { margin: 2px }
              @font-face { font-family: f; src: local(f); ascent-override: 90% }
            </style>
            <script>
              const rules = [...document.styleSheets[0].cssRules];
              const [statement, layer, supports, property, page, face] = rules;
              const lines = rules.map(rule => rule.constructor.name + " " + rule.type);
              lines.push(statement.nameList.join() + " " + Object.isFrozen(statement.nameList),
                statement.cssText, layer.name + " " + layer.cssRules[0].parentRule.name,
                supports.conditionText + " " + supports.matches + " " + supports.cssRules.length,
                [property.name, property.syntax, property.inherits, property.initialValue].join(),
                property.cssText, page.selectorText + " " + page.style.margin,
                face.style.constructor.name + " " + face.style.ascentOverride + " " +
                  Object.hasOwn(CSSFontFaceDescriptors.prototype, "ascentOverride"));
              page.selectorText = "narrow:left";
              page.selectorText = "narrow:wrong";
              lines.push(page.cssText);
              document.title = lines.join(" | ");
            </script>
            """
        )
        #expect(
            results == [
                "CSSLayerStatementRule 0", "CSSLayerBlockRule 0", "CSSSupportsRule 12", "CSSPropertyRule 0",
                "CSSPageRule 6", "CSSFontFaceRule 5", "base,theme.dark true", "@layer base, theme.dark;",
                "base base", "(width: 1px) and (not (unknown: 1)) true 1", "--gap,<length>,false,4px",
                "@property --gap { syntax: \"<length>\"; inherits: false; initial-value: 4px; }",
                "wide:first 2px", "CSSFontFaceDescriptors 90% true",
                "@page narrow:left { margin: 2px; }",
            ]
        )
    }

    @Test func editingAGroupRuleReachesTheCascade() async throws {
        let results = try await run(
            """
            <style>
              @layer low, high;
              @layer high { p { width: 1px } }
              @layer low { p { width: 2px } }
              @supports (width: 1px) { p { height: 3px } }
            </style><p></p>
            <script>
              const { cssRules } = document.styleSheets[0];
              const style = getComputedStyle(document.querySelector("p"));
              const read = () => style.width + " " + style.height;
              const values = [read()];
              cssRules[1].cssRules[0].style.width = "7px";
              cssRules[3].insertRule("p { height: 8px }", 1);
              values.push(read());
              cssRules[1].deleteRule(0);
              values.push(read());
              document.title = values.join(" | ");
            </script>
            """
        )
        #expect(results == ["1px 3px", "7px 8px", "2px 8px"])
    }

    @Test func disabledSheetsLeaveTheCascadeButKeepTheirRules() async throws {
        let results = try await run(
            """
            <style>p { width: 1px }</style><style>p { width: 2px }</style><p></p>
            <script>
              const element = document.querySelectorAll("style")[1];
              const detached = document.createElement("style");
              detached.disabled = true;
              const { sheet } = element;
              const style = getComputedStyle(document.querySelector("p"));
              const read = () => [style.width, element.disabled, sheet.disabled].join(" ");
              const values = [detached.disabled, read()];
              element.disabled = true;
              values.push(read(), document.styleSheets.length + " " + element.sheet.cssRules.length);
              sheet.insertRule("p { width: 3px }", 1);
              values.push(read());
              sheet.disabled = false;
              values.push(read());
              element.disabled = true;
              element.textContent = "p { width: 4px }";
              values.push(style.width + " " + element.disabled);
              document.title = values.join(" | ");
            </script>
            """
        )
        #expect(
            results == [
                "false", "2px false false", "1px true true", "2 1", "1px true true", "3px false false",
                "4px false",
            ]
        )
    }

    @Test func rulesOfRemovedElementsNoLongerApply() async throws {
        let results = try await run(
            """
            <style>p { width: 1px }</style><p></p>
            <script>
              const element = document.querySelector("style"), { sheet } = element;
              const style = getComputedStyle(document.querySelector("p"));
              sheet.cssRules[0].style.width = "2px";
              const values = [style.width];
              const holder = document.createElement("div");
              for (const parent of [null, holder]) {
                parent ? parent.append(element) : element.remove();
                sheet.cssRules[0].style.width = "3px";
                values.push(String(element.sheet), style.width);
              }
              document.title = values.join(" | ");
            </script>
            """
        )
        #expect(results == ["2px", "null", "184px", "null", "184px"])
    }

    @Test func ruleEditsCostTheSameInAnyDocument() async throws {
        func milliseconds(elements: Int) async throws -> Double {
            let results = try await run(
                """
                <style>p { width: 1px }</style>\(String(repeating: "<i></i>", count: elements))
                <script>
                  const { style } = document.styleSheets[0].cssRules[0];
                  let best = Infinity;
                  for (let round = 0; round < 5; ++round) {
                    const start = performance.now();
                    for (let width = 0; width < 40; ++width) style.width = width + "px";
                    best = Math.min(best, performance.now() - start);
                  }
                  document.title = best;
                </script>
                """
            )
            return try #require(Double(results[0]))
        }
        let small = try await milliseconds(elements: 10)
        let large = try await milliseconds(elements: 20_000)
        #expect(large < 5 * small + 5)
    }
}
