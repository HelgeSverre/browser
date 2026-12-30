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

    @Test func pageRulesKeepMarginBoxesInALiveRuleList() async throws {
        let results = try await run(
            """
            <style>
              @page :first {
                margin: 2px;
                @TOP-LEFT { color: red }
                @unknown { color: blue }
                color: green;
              }
              @page { margin: 0 }
            </style>
            <script>
              const sheet = document.styleSheets[0];
              const [page, empty] = sheet.cssRules;
              const log = [page instanceof CSSGroupingRule, page.style.margin, page.style.color];
              if (page.cssRules?.length) {
                const list = page.cssRules;
                const child = list[0];
                log.push(page.cssRules === list, list.length, empty.cssRules.length,
                  child instanceof CSSMarginRule, child.type, CSSRule.MARGIN_RULE, child.name,
                  child.parentRule === page, child.parentStyleSheet === sheet, child.style.color);
                child.style.color = "blue";
                page.selectorText = ":left";
                log.push(page.insertRule("@bottom-right-corner { color: black }", 0),
                  list[1] === child, list[0].name, page.cssText);
                for (const [target, text] of [
                  [page, "p { color: red }"], [page, "@top-right extra {}"],
                  [page, "@top-center {} @bottom-center {}"], [sheet, "@top-left {}"]
                ]) {
                  try { target.insertRule(text); log.push("accepted"); }
                  catch (e) { log.push(e.name); }
                }
                page.deleteRule(1);
                log.push(list.length, child.parentRule === null, child.parentStyleSheet === null, child.cssText);
              }
              document.title = log.join(" | ");
            </script>
            """
        )
        #expect(
            results == [
                "true", "2px", "green", "true", "1", "0", "true", "9", "9", "top-left", "true", "true",
                "red", "0", "true", "bottom-right-corner",
                "@page :left { margin: 2px; color: green; @bottom-right-corner { color: black; } @top-left { color: blue; } }",
                "SyntaxError", "SyntaxError", "SyntaxError", "SyntaxError", "1", "true", "true",
                "@top-left { color: blue; }",
            ]
        )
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

    @Test func counterStyleRuleExposesDescriptorsCSSOMTextAndMutation() async throws {
        let results = try await run(
            """
            <style>
              @counter-style boxed {
                system: cyclic;
                symbols: "A" "B";
                negative: "(" ")";
                prefix: "[";
                suffix: "] ";
                range: 1 10;
                pad: 2 "0";
                speak-as: numbers;
                fallback: lower-alpha;
              }
            </style>
            <script>
              const sheet = document.styleSheets[0];
              const rule = sheet.cssRules[0];
              const initial = [
                rule instanceof CSSCounterStyleRule,
                rule.constructor.name,
                rule.type,
                rule.name,
                rule.system,
                rule.symbols,
                rule.additiveSymbols,
                rule.negative,
                rule.prefix,
                rule.suffix,
                rule.range,
                rule.pad,
                rule.speakAs,
                rule.fallback,
                rule.cssText,
              ].join(",");

              // Valid setters update descriptors and cssText; invalid setters are ignored.
              rule.name = "renamed";
              rule.name = "none";
              rule.prefix = '"<"';
              rule.suffix = '"> "';
              rule.pad = "invalid";
              rule.range = "10 1";
              rule.speakAs = "words";
              const updated = [rule.name, rule.prefix, rule.suffix, rule.pad, rule.range, rule.speakAs].join(",");

              // insertRule and deleteRule work with @counter-style.
              const idx = sheet.insertRule('@counter-style add { system: additive; additive-symbols: 10 X, 1 I; }', 1);
              const inserted = sheet.cssRules[idx];
              const insertedInfo = [inserted instanceof CSSCounterStyleRule, inserted.name, inserted.additiveSymbols].join("~");
              const countBefore = sheet.cssRules.length;
              sheet.deleteRule(idx);
              const countAfter = sheet.cssRules.length;

              document.title = [initial, updated, insertedInfo, countBefore + "->" + countAfter].join(" | ");
            </script>
            """
        )
        #expect(
            results == [
                #"true,CSSCounterStyleRule,0,boxed,cyclic,"A" "B",,"(" ")","[","] ",1 10,2 "0",numbers,lower-alpha,@counter-style boxed { system: cyclic; symbols: "A" "B"; negative: "(" ")"; prefix: "["; suffix: "] "; range: 1 10; pad: 2 "0"; speak-as: numbers; fallback: lower-alpha; }"#,
                #"renamed,"<","> ",2 "0",1 10,words"#,
                "true~add~10 X, 1 I",
                "2->1",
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

    @Test func fontFeatureValuesRuleAndMapBehavior() async throws {
        let results = try await run(
            """
            <style>
              @font-feature-values Alpha, 'Beta Sans', "serif" {
                @stylistic { alt: 1; neg: -1; multi: 1 2; initial: 3; }
                @historical-forms { hist: 2; }
                @styleset { setA: 1 2 3; empty: ; bad: 1.5; }
                @character-variant { cv1: 4; cv2: 5 6; cv3: 1 2 3; }
                @swash { curl: 7; two: 1 2; }
                @ornaments { leaf: 8; }
                @annotation { box: 9; }
                @styleset { setA: 10 11; }
                @unknown-block { ignored: 1; }
              }
              @font-feature-values serif { @swash { x: 1; } }
              @font-feature-values Alpha, sans-serif { @swash { x: 1; } }
              @font-feature-values { @swash { x: 1; } }
              @font-feature-values EmptyFont { }
            </style>
            <script>
              const catches = (fn) => {
                try { fn(); return "none"; } catch (e) { return e.name; }
              };
              const sheet = document.styleSheets[0];
              const rule = sheet.cssRules[0];
              const emptyRule = sheet.cssRules[1];
              const maps = [
                rule.stylistic, rule.historicalForms, rule.styleset,
                rule.characterVariant, rule.swash, rule.ornaments, rule.annotation,
              ];
              const got = rule.stylistic.get("alt");
              got.push(99);
              const forEachLog = [];
              rule.characterVariant.forEach((v, k, m) => forEachLog.push(k + "=" + v.join(",") + ":" + (m === rule.characterVariant)));
              const out = [
                sheet.cssRules.length,
                rule instanceof CSSFontFeatureValuesRule,
                rule instanceof CSSRule,
                rule.type,
                rule.fontFamily,
                maps.every(m => m instanceof CSSFontFeatureValuesMap),
                rule.stylistic === rule.stylistic,
                maps.map(m => m.size).join(","),
                rule.stylistic.get("alt").join(","),
                String(rule.stylistic.get("missing")),
                rule.styleset.get("setA").join(","),
                [...rule.characterVariant.keys()].join(","),
                [...rule.characterVariant.values()].map(v => v.join(".")).join(","),
                [...rule.characterVariant.entries()].map(([k, v]) => k + ":" + v.join(".")).join(","),
                [...rule.characterVariant].map(([k, v]) => k + ":" + v.join(".")).join(","),
                forEachLog.join(";"),
                catches(() => new CSSFontFeatureValuesRule()),
                catches(() => new CSSFontFeatureValuesMap()),
                catches(() => rule.stylistic.set("bad", [])),
                catches(() => rule.stylistic.set("bad", [1, 2])),
                catches(() => rule.stylistic.set("bad", -1)),
                catches(() => rule.swash.set("bad", [-2])),
                catches(() => rule.characterVariant.set("bad", [1, 2, 3])),
                catches(() => rule.styleset.set("bad", [])),
                catches(() => rule.ornaments.set("bad", 2 ** 32)),
                catches(() => rule.annotation.set("bad", 1.5)),
                catches(() => rule.annotation.set("bad", NaN)),
              ];
              const setRet = rule.stylistic.set("alt", 5);
              rule.styleset.set("setB", [1, 2, 3, 4]);
              rule.characterVariant.set("cv1", [12, 13]);
              const deleted = rule.ornaments.delete("leaf");
              const deletedAgain = rule.ornaments.delete("leaf");
              rule.annotation.clear();
              rule.fontFamily = "sans-serif";
              const afterInvalid = rule.fontFamily;
              rule.fontFamily = "Gamma, Delta Sans";
              const afterValid = rule.fontFamily;
              out.push(
                String(setRet),
                rule.stylistic.get("alt").join(","),
                rule.styleset.has("setB"),
                rule.characterVariant.get("cv1").join(","),
                deleted,
                deletedAgain,
                rule.ornaments.has("leaf"),
                rule.annotation.size,
                afterInvalid,
                afterValid,
                rule.cssText.replace(/\\n\\s*/g, " "),
                emptyRule.cssText,
              );
              document.title = out.join(" | ");
            </script>
            """
        )
        #expect(
            results == [
                "2", "true", "true", "0", "Alpha, \"Beta Sans\", \"serif\"", "true", "true",
                "1,1,1,2,1,1,1", "1", "undefined", "10,11", "cv1,cv2", "4,5.6", "cv1:4,cv2:5.6",
                "cv1:4,cv2:5.6", "cv1=4:true;cv2=5,6:true", "TypeError", "TypeError",
                "InvalidAccessError", "InvalidAccessError", "InvalidAccessError", "InvalidAccessError",
                "InvalidAccessError", "InvalidAccessError", "InvalidAccessError", "TypeError", "TypeError",
                "undefined", "5", "true", "12,13", "true", "false", "false", "0",
                "Alpha, \"Beta Sans\", \"serif\"", "Gamma, \"Delta Sans\"",
                "@font-feature-values Gamma, \"Delta Sans\" { @stylistic { alt: 5; } @historical-forms { hist: 2; } @styleset { setA: 10 11; setB: 1 2 3 4; } @character-variant { cv1: 12 13; cv2: 5 6; } @swash { curl: 7; } }",
                "@font-feature-values EmptyFont { }",
            ]
        )
    }

    @Test func positionTryRuleAndDescriptorsExposeCSSOMAndFilterDeclarations() async throws {
        let results = try await run(
            """
            <style>
              @position-try --flip {
                top: 10px;
                color: red;
                left: 20px !important;
                margin: 4px 8px;
                position-area: bottom span-right;
                position-anchor: --card;
                --custom: 1px;
              }
              @position-try --empty { }
              div { color: green; }
            </style>
            <script>
              const catches = (fn) => {
                try { fn(); return "none"; } catch (e) { return e.name; }
              };
              const sheet = document.styleSheets[0];
              const rule = sheet.cssRules[0];
              const emptyRule = sheet.cssRules[1];
              const styleRule = sheet.cssRules[2];
              const desc = rule.style;

              const initial = [
                sheet.cssRules.length,
                rule instanceof CSSPositionTryRule,
                rule instanceof CSSRule,
                rule.type,
                rule.name,
                desc instanceof CSSPositionTryDescriptors,
                desc instanceof CSSStyleDeclaration,
                rule.style === desc,
                desc.top,
                desc.margin,
                desc.positionArea,
                desc.positionAnchor,
                desc.getPropertyValue("color"),
                desc.getPropertyValue("left"),
                desc.getPropertyValue("--custom"),
                emptyRule.cssText,
              ];

              // Disallowed properties and !important are ignored.
              desc.setProperty("top", "30px", "important");
              desc.setProperty("color", "blue");
              desc.setProperty("--foo", "2px");
              desc.color = "purple";
              const afterRejected = [
                desc.top,
                desc.getPropertyPriority("top"),
                desc.getPropertyValue("color"),
                desc.getPropertyValue("--foo"),
              ];

              // Allowed mutations, PutForwards=cssText, and removeProperty.
              desc.top = "24px";
              desc.inlineSize = "120px";
              const afterSet = [desc.top, desc.inlineSize, desc.removeProperty("margin"), desc.margin];

              rule.style = "bottom: 6px; color: red; right: 5px !important; place-self: center start;";
              const afterForward = [
                rule.style === desc,
                desc.bottom,
                desc.alignSelf,
                desc.justifySelf,
                desc.getPropertyValue("color"),
                desc.getPropertyValue("right"),
                rule.cssText,
              ];

              // insertRule / deleteRule and invalid syntax checks.
              const insertedIndex = sheet.insertRule("@position-try --added { left: 12px; color: red; }", 1);
              const added = sheet.cssRules[1];
              const insertedInfo = [
                insertedIndex,
                added instanceof CSSPositionTryRule,
                added.name,
                added.cssText,
              ];
              sheet.deleteRule(1);
              const afterDeleteCount = sheet.cssRules.length;

              const errors = [
                catches(() => new CSSPositionTryRule()),
                catches(() => new CSSPositionTryDescriptors()),
                catches(() => Object.getOwnPropertyDescriptor(CSSPositionTryRule.prototype, "name").get.call(styleRule)),
                catches(() => Object.getOwnPropertyDescriptor(CSSPositionTryDescriptors.prototype, "positionArea").get.call(styleRule.style)),
                catches(() => sheet.insertRule("@position-try bad { top: 1px; }", 0)),
                catches(() => styleRule.insertRule("@position-try --nested { top: 1px; }", 0)),
              ];

              document.title = [
                ...initial,
                ...afterRejected,
                ...afterSet,
                ...afterForward,
                ...insertedInfo,
                afterDeleteCount,
                ...errors,
              ].map((v) => (v === "" ? "<empty>" : String(v))).join(" | ");
            </script>
            """
        )
        #expect(
            results == [
                "3", "true", "true", "0", "--flip", "true", "true", "true",
                "10px", "4px 8px", "bottom span-right", "--card", "<empty>", "<empty>", "<empty>",
                "@position-try --empty { }",
                "10px", "<empty>", "<empty>", "<empty>",
                "24px", "120px", "4px 8px", "<empty>",
                "true", "6px", "center", "start", "<empty>", "<empty>",
                "@position-try --flip { bottom: 6px; place-self: center start; }",
                "1", "true", "--added", "@position-try --added { left: 12px; }",
                "3",
                "TypeError", "TypeError", "TypeError", "TypeError", "SyntaxError", "SyntaxError",
            ]
        )
    }
}
