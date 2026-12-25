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

    @Test func scopeAndNamespaceRulesHaveInterfacesPrototypeChecksAndOrdering() async throws {
        let results = try await run(
            """
            <style>
              @namespace "http://www.w3.org/1999/xhtml";
              @namespace svg url("http://www.w3.org/2000/svg");
              @scope (.card) to (.inner) { p { color: red } }
              @scope (.card) { :scope { margin: 1px } }
              @scope to (.inner) { p { top: 2px } }
              @scope { p { left: 3px } }
              svg|rect { width: 10px }
            </style>
            <script>
              const sheet = document.styleSheets[0];
              const rules = [...sheet.cssRules];
              const [nsDefault, nsSvg, scopeBoth, scopeStartOnly, scopeEndOnly, scopeBare, svgRule] = rules;
              const checkBrand = fn => {
                try { fn(); return "ok"; } catch (e) { return e.name; }
              };
              const checkInsert = (target, text, index) => {
                try { target.insertRule(text, index); return "ok"; } catch (e) { return e.name; }
              };
              const lines = [
                CSSRule.NAMESPACE_RULE + " " + (nsDefault.constructor.name) + " " + nsDefault.type,
                nsDefault.prefix + "|" + nsDefault.namespaceURI,
                nsDefault.cssText,
                nsSvg.prefix + "|" + nsSvg.namespaceURI,
                nsSvg.cssText,
                scopeBoth.constructor.name + " " + scopeBoth.type + " " + (scopeBoth instanceof CSSGroupingRule),
                scopeBoth.start + "|" + scopeBoth.end + "|" + scopeBoth.cssRules.length,
                String(scopeBoth.cssText === "@scope (.card) to (.inner) {\\n  p { color: red; }\\n}"),
                scopeStartOnly.start + "|" + String(scopeStartOnly.end),
                String(scopeEndOnly.start) + "|" + scopeEndOnly.end,
                String(scopeBare.start) + "|" + String(scopeBare.end),
                Object.hasOwn(CSSScopeRule.prototype, "start") + " " +
                  Object.hasOwn(CSSScopeRule.prototype, "end") + " " +
                  Object.hasOwn(CSSNamespaceRule.prototype, "namespaceURI") + " " +
                  Object.hasOwn(CSSNamespaceRule.prototype, "prefix"),
                checkBrand(() => Object.getOwnPropertyDescriptor(CSSScopeRule.prototype, "start").get.call(nsSvg)),
                checkBrand(() => Object.getOwnPropertyDescriptor(CSSNamespaceRule.prototype, "prefix").get.call(scopeBoth)),
                svgRule.selectorText,
                // HierarchyRequestError ordering checks
                checkInsert(scopeBoth, '@namespace x "http://example.test/";', 0),
                checkInsert(sheet, '@namespace x "http://example.test/";', rules.length),
                checkInsert(sheet, 'div { color: blue }', 0),
                checkInsert(sheet, '@import url("other.css");', 2),
              ];
              document.title = lines.join(" | ");
            </script>
            """
        )
        #expect(
            results == [
                "10 CSSNamespaceRule 10",
                "|http://www.w3.org/1999/xhtml",
                "@namespace url(\"http://www.w3.org/1999/xhtml\");",
                "svg|http://www.w3.org/2000/svg",
                "@namespace svg url(\"http://www.w3.org/2000/svg\");",
                "CSSScopeRule 0 true",
                ".card|.inner|1",
                "true",
                ".card|null",
                "null|.inner",
                "null|null",
                "true true true true",
                "TypeError",
                "TypeError",
                "svg|rect",
                "HierarchyRequestError",
                "HierarchyRequestError",
                "HierarchyRequestError",
                "HierarchyRequestError",
            ]
        )
    }

    @Test func scopeDonutProximityAndImplicitStyleRootAffectCascade() async throws {
        let results = try await run(
            """
            <style>
              @scope (.inner) { p { width: 20px } }
              @scope (.outer) { p { width: 10px; height: 30px } }
              @scope (.card) to (.hole) {
                :scope { margin-top: 4px }
                > span { padding-top: 5px }
                b { border-top-width: 6px; border-top-style: solid }
              }
            </style>
            <div class="outer"><div class="inner"><p id="prox"></p></div></div>
            <div class="card" id="card">
              <span id="direct"></span>
              <div><span id="nested"></span><b id="in-card"></b></div>
              <div class="hole"><b id="in-hole"></b></div>
            </div>
            <div id="implicit-host">
              <style>@scope { i { width: 42px } }</style>
              <i id="inside-implicit"></i>
            </div>
            <i id="outside-implicit"></i>
            <script>
              const s = id => getComputedStyle(document.getElementById(id));
              document.title = [
                s("prox").width,
                s("prox").height,
                s("card").marginTop,
                s("direct").paddingTop,
                s("nested").paddingTop,
                s("in-card").borderTopWidth,
                s("in-hole").borderTopWidth,
                s("inside-implicit").width,
                s("outside-implicit").width,
              ].join(" | ");
            </script>
            """
        )
        #expect(
            results == ["20px", "30px", "4px", "5px", "0px", "6px", "0px", "42px", "auto"]
        )
    }

    @Test func namespaceSelectorsMatchHTMLAndSVGWithoutDefaultOnAttributes() async throws {
        let results = try await run(
            """
            <style>
              @namespace "http://www.w3.org/2000/svg";
              @namespace html "http://www.w3.org/1999/xhtml";
              a { width: 11px }
              html|a { width: 22px }
              *|a[data-tag="both"] { height: 33px }
              missing|a { width: 99px }
            </style>
            <a id="html-link" data-tag="both"></a>
            <svg><a id="svg-link" data-tag="both"></a></svg>
            <script>
              const h = getComputedStyle(document.getElementById("html-link"));
              const g = getComputedStyle(document.getElementById("svg-link"));
              document.title = [h.width, h.height, g.width, g.height].join(" | ");
            </script>
            """
        )
        #expect(results == ["22px", "33px", "11px", "33px"])
    }
}
