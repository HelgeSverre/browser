import CSS
import DOM
import Testing

@Suite("CSS Grid 2 subgrid shorthands and strict grid-template track validation")
struct GridSubgridShorthandTests {
    @Test func validatesAndNormalizesSubgridOnTemplateLonghands() {
        let valid: [(String, String)] = [
            ("subgrid", "subgrid"),
            ("SUBGRID", "subgrid"),
            ("subgrid [a]", "subgrid [a]"),
            ("subgrid [a b] [c]", "subgrid [a b] [c]"),
            ("subgrid [start] [] [end]", "subgrid [start] [] [end]"),
            ("subgrid repeat(2, [col])", "subgrid repeat(2, [col])"),
            ("subgrid [a] repeat(2, [b] [c]) [d]", "subgrid [a] repeat(2, [b] [c]) [d]"),
            ("subgrid repeat(auto-fill, [line])", "subgrid repeat(auto-fill, [line])"),
            ("subgrid [a] repeat(auto-fill, [b] [c]) [d]", "subgrid [a] repeat(auto-fill, [b] [c]) [d]"),
            ("subgrid REPEAT(AUTO-FILL, [Foo])", "subgrid repeat(auto-fill, [Foo])"),
            ("none", "none"),
            ("100px 1fr", "100px 1fr"),
            ("[a] minmax(0, 1fr) [b]", "[a] minmax(0, 1fr) [b]"),
            ("repeat(auto-fit, minmax(50px, 1fr))", "repeat(auto-fit, minmax(50px, 1fr))"),
            ("fit-content(120px) auto", "fit-content(120px) auto"),
        ]
        for property in ["grid-template-columns", "grid-template-rows"] {
            for (input, expected) in valid {
                #expect(
                    StyleSheet.propertyValue(input, for: property) == expected,
                    "\(property): \(input)"
                )
                #expect(StyleSheet.supports("(\(property): \(input))"), "\(property): \(input)")
            }
        }

        let invalid = [
            "subgrid 10px",
            "subgrid 1fr",
            "subgrid [a] 10px",
            "subgrid repeat(0, [a])",
            "subgrid repeat(-2, [a])",
            "subgrid repeat(1.5, [a])",
            "subgrid repeat(auto-fit, [a])",
            "subgrid repeat(2, )",
            "subgrid repeat(auto-fill, )",
            "subgrid repeat(2, [a] 10px)",
            "subgrid repeat(2, repeat(2, [a]))",
            "subgrid repeat(auto-fill, [a]) repeat(auto-fill, [b])",
            "subgrid [span]",
            "subgrid [auto]",
            "subgrid / subgrid",
            "10px / 20px",
            "-10px",
            "-1fr",
            "[a]",
            "[a] [b] 10px",
            "minmax(1fr, 10px)",
            "repeat(0, 10px)",
            "repeat(auto-fill, 1fr)",
            "repeat(auto-fill, 10px) repeat(auto-fit, 20px)",
            "repeat(auto-fill, 10px) 1fr",
            "auto-flow",
            "bogus",
        ]
        for property in ["grid-template-columns", "grid-template-rows"] {
            for value in invalid {
                #expect(
                    StyleSheet.propertyValue(value, for: property) == nil,
                    "\(property) should reject: \(value)"
                )
                #expect(
                    !StyleSheet.supports("(\(property): \(value))"),
                    "@supports should reject \(property): \(value)"
                )
            }
        }
    }

    @Test func cascadesFallbackWhenInvalidGridTemplateDeclarationFollowsValid() {
        let sheet = StyleSheet(
            """
            div {
                grid-template-columns: subgrid [a] repeat(auto-fill, [b]);
                grid-template-columns: subgrid repeat(auto-fit, [c]);
                grid-template-rows: 40px 60px;
                grid-template-rows: [only-names];
            }
            """,
            viewportWidth: 400
        )
        let style = sheet.style(for: Node(tag: "div"))
        #expect(style["grid-template-columns"] == "subgrid [a] repeat(auto-fill, [b])")
        #expect(style["grid-template-rows"] == "40px 60px")
    }

    @Test(
        "grid-template and grid shorthands accept subgrid on either or both axes",
        arguments: [
            ("grid-template: subgrid / subgrid", ["subgrid", "subgrid", "none"]),
            (
                "grid-template: subgrid [r1] [r2] / 100px 1fr",
                ["subgrid [r1] [r2]", "100px 1fr", "none"]
            ),
            (
                "grid-template: 50px / subgrid repeat(auto-fill, [c])",
                ["50px", "subgrid repeat(auto-fill, [c])", "none"]
            ),
            ("grid-template: none / subgrid [a]", ["none", "subgrid [a]", "none"]),
            (
                "grid: subgrid / subgrid",
                ["subgrid", "subgrid", "none", "row", "auto", "auto"]
            ),
            (
                "grid: subgrid [a] repeat(2, [b]) / 1fr 2fr",
                ["subgrid [a] repeat(2, [b])", "1fr 2fr", "none", "row", "auto", "auto"]
            ),
            (
                "grid: 100px / subgrid [x] [] [y]",
                ["100px", "subgrid [x] [] [y]", "none", "row", "auto", "auto"]
            ),
        ]
    )
    func expandsSubgridShorthands(css: String, expected: [String]) {
        let names = [
            "grid-template-rows", "grid-template-columns", "grid-template-areas",
            "grid-auto-flow", "grid-auto-rows", "grid-auto-columns",
        ]
        let sheet = StyleSheet("div { grid-auto-rows: 9px; \(css) }", viewportWidth: 400)
        let style = sheet.style(for: Node(tag: "div"))
        let defaults = ["none", "none", "none", "row", "auto", "auto"]
        let actual = zip(names, defaults).map { style[$0] ?? $1 }
        #expect(Array(actual.prefix(expected.count)) == expected)
    }

    @Test(
        "Rejects subgrid mixed with grid-template-areas, auto-flow, or bare shorthand",
        arguments: [
            "grid-template: subgrid",
            "grid: subgrid",
            "grid-template: 'a' 10px / subgrid",
            "grid: 'a' 10px / subgrid",
            "grid: auto-flow / subgrid",
            "grid: subgrid / auto-flow",
            "grid: auto-flow dense 20px / subgrid [a]",
            "grid: subgrid [a] / auto-flow 20px",
            "grid-template: subgrid repeat(auto-fit, [a]) / 1fr",
            "grid-template: 1fr / subgrid repeat(auto-fill, [a]) repeat(auto-fill, [b])",
        ]
    )
    func rejectsInvalidSubgridShorthands(declaration: String) {
        #expect(!StyleSheet.supports("(\(declaration))"), "\(declaration)")
    }

    @Test func serializesSubgridInGridTemplateAndGridShorthands() {
        let both = StyleSheet.inlineStyle("grid-template: subgrid [a] / subgrid repeat(auto-fill, [b]);")
        #expect(both.value(for: "grid-template") == "subgrid [a] / subgrid repeat(auto-fill, [b])")
        #expect(both.value(for: "grid-template-rows") == "subgrid [a]")
        #expect(both.value(for: "grid-template-columns") == "subgrid repeat(auto-fill, [b])")

        let gridBoth = StyleSheet.inlineStyle("grid: subgrid / 100px 200px;")
        #expect(gridBoth.value(for: "grid") == "subgrid / 100px 200px")
        #expect(gridBoth.value(for: "grid-template") == "subgrid / 100px 200px")

        // Cannot serialize `grid` when non-default auto-flow coexists with subgrid longhand
        let unserializableFlow = StyleSheet.inlineStyle(
            "grid-template-rows: subgrid; grid-template-columns: none; grid-template-areas: none; grid-auto-flow: column; grid-auto-rows: auto; grid-auto-columns: 40px;"
        )
        #expect(unserializableFlow.value(for: "grid") == "")

        // Cannot serialize `grid-template` when grid-template-areas coexists with subgrid longhand
        let unserializableAreas = StyleSheet.inlineStyle(
            "grid-template-rows: subgrid; grid-template-columns: 100px; grid-template-areas: \"a\";"
        )
        #expect(unserializableAreas.value(for: "grid-template") == "")
    }
}
