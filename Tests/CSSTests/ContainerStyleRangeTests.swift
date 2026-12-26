import DOM
import Testing

@testable import CSS

@Suite("CSS Conditional 5 @container style() range syntax")
struct ContainerStyleRangeTests {
    private func match(
        _ query: String,
        properties: [String: String],
        width: Double? = nil,
        height: Double? = nil,
        fontSize: Double = 16,
        rootFontSize: Double = 16
    ) -> Bool {
        guard let parsed = ContainerQuery(query) else { return false }
        let container = ContainerSnapshot(
            names: [],
            width: width,
            height: height,
            fontSize: fontSize,
            customProperties: properties
        )
        return parsed.matches(in: [container], rootFontSize: rootFontSize)
    }

    @Test func evaluatesComparisonOperatorsAcrossNumericTypes() {
        // Numbers
        #expect(match("style(--n > 5)", properties: ["--n": "10"]))
        #expect(!match("style(--n > 10)", properties: ["--n": "10"]))
        #expect(match("style(--n >= 10)", properties: ["--n": "10"]))
        #expect(match("style(--n < 10)", properties: ["--n": "3.5"]))
        #expect(match("style(--n <= -2)", properties: ["--n": "-2"]))
        #expect(match("style(--n = 42)", properties: ["--n": "42"]))
        #expect(match("style(5 < --n)", properties: ["--n": "10"]))

        // Lengths (including em/rem and unit conversion)
        #expect(match("style(--gap >= 1in)", properties: ["--gap": "96px"]))
        #expect(match("style(--gap > 1em)", properties: ["--gap": "20px"], fontSize: 16))
        #expect(!match("style(--gap > 1em)", properties: ["--gap": "20px"], fontSize: 24))
        #expect(match("style(--gap = 2rem)", properties: ["--gap": "20px"], rootFontSize: 10))
        #expect(match("style(--gap > 10px)", properties: ["--gap": "calc(1em + 4px)"], fontSize: 12))

        // Percentages
        #expect(match("style(--pct >= 50%)", properties: ["--pct": "75%"]))
        #expect(!match("style(--pct < 50%)", properties: ["--pct": "50%"]))
        #expect(match("style(--pct = 50%)", properties: ["--pct": "calc(25% * 2)"]))

        // Angles (canonicalized to degrees)
        #expect(match("style(--rot = 0.25turn)", properties: ["--rot": "90deg"]))
        #expect(match("style(--rot = 100grad)", properties: ["--rot": "90deg"]))
        #expect(match("style(--rot > 45deg)", properties: ["--rot": "0.5turn"]))
        #expect(!match("style(--rot < 90deg)", properties: ["--rot": "0.5turn"]))
    }

    @Test func evaluatesChainedRangesAndRejectsIncompatibleChains() {
        #expect(match("style(10px <= --w <= 20px)", properties: ["--w": "10px"]))
        #expect(match("style(10px <= --w <= 20px)", properties: ["--w": "15px"]))
        #expect(match("style(10px <= --w <= 20px)", properties: ["--w": "20px"]))
        #expect(!match("style(10px < --w < 20px)", properties: ["--w": "10px"]))
        #expect(!match("style(10px <= --w <= 20px)", properties: ["--w": "25px"]))

        // Descending chain
        #expect(match("style(100% > --p >= 50%)", properties: ["--p": "50%"]))
        #expect(!match("style(100% > --p >= 50%)", properties: ["--p": "100%"]))

        // Mixed directions or chained '=' yield unknown (and not(unknown) is still false)
        #expect(!match("style(10px < --w > 5px)", properties: ["--w": "15px"]))
        #expect(!match("style(not (10px < --w > 5px))", properties: ["--w": "15px"]))
        #expect(!match("style(10px = --w = 10px)", properties: ["--w": "10px"]))
        #expect(!match("style(not (10px = --w = 10px))", properties: ["--w": "10px"]))
    }

    @Test func evaluatesVarReferencesFallbacksAndPropertyComparisons() {
        #expect(match("style(var(--x) > 10px)", properties: ["--x": "20px"]))
        #expect(!match("style(var(--x) > 10px)", properties: [:]))
        #expect(match("style(var(--x, 15px) > 10px)", properties: [:]))
        #expect(!match("style(var(--x, 15px) > 10px)", properties: ["--x": "5px"]))
        #expect(match("style(var(--a, var(--b, 12px)) >= 12px)", properties: [:]))
        #expect(match("style(var(--a) > var(--b))", properties: ["--a": "20px", "--b": "10px"]))
        #expect(match("style(--a < --b)", properties: ["--a": "10px", "--b": "20px"]))
        #expect(match("style(calc(var(--a) + 5px) = 15px)", properties: ["--a": "10px"]))

        // Cyclic custom properties resolve to unknown (not crashing)
        #expect(!match("style(--a > 0)", properties: ["--a": "var(--b)", "--b": "var(--a)"]))
        #expect(!match("style(not (--a > 0))", properties: ["--a": "var(--b)", "--b": "var(--a)"]))
    }

    @Test func appliesKleeneThreeValuedLogicOnMissingUnresolvableAndMismatched() {
        // Missing custom property -> unknown, so `not` does NOT turn it into true.
        #expect(!match("style(--missing > 10px)", properties: [:]))
        #expect(!match("style(not (--missing > 10px))", properties: [:]))
        #expect(match("style((--missing > 10px) or (--ok = 1))", properties: ["--ok": "1"]))
        #expect(!match("style((--missing > 10px) and (--ok = 1))", properties: ["--ok": "1"]))
        #expect(match("style(not ((--missing > 10px) and (--ok = 2)))", properties: ["--ok": "1"]))

        // Unresolvable value (keyword instead of number/dimension) -> unknown
        #expect(!match("style(--mode > 10px)", properties: ["--mode": "auto"]))
        #expect(!match("style(not (--mode > 10px))", properties: ["--mode": "auto"]))

        // Mismatched types -> unknown (even in chained range or negated)
        #expect(!match("style(--len > 10%)", properties: ["--len": "20px"]))
        #expect(!match("style(not (--len > 10%))", properties: ["--len": "20px"]))
        #expect(!match("style(--len > 10deg)", properties: ["--len": "20px"]))
        #expect(!match("style(not (--len > 10deg))", properties: ["--len": "20px"]))
        #expect(!match("style(--len > 0)", properties: ["--len": "20px"]))
        #expect(!match("style(not (--len > 0))", properties: ["--len": "20px"]))
        #expect(!match("style(not (10px < --len < 20deg))", properties: ["--len": "5px"]))

        // Defined & valid false negates to true
        #expect(match("style(not (--len > 30px))", properties: ["--len": "20px"]))
    }

    @Test func preservesExistingStyleQueriesAndConditionText() throws {
        // Classic boolean existence and exact match still work unchanged
        #expect(match("style(--theme)", properties: ["--theme": "dark"]))
        #expect(!match("style(--theme)", properties: [:]))
        #expect(match("style(--theme: dark)", properties: ["--theme": "dark"]))
        #expect(!match("style(--theme: dark)", properties: ["--theme": "light"]))
        #expect(match("style(--expr: 1 < 2)", properties: ["--expr": "1 < 2"]))

        // End-to-end StyleSheet + CSSContainerRule.conditionText preservation
        let css = """
            @container card style(10px <= --pad <= 24px) {
                p { color: green; }
            }
            """
        let rules = StyleSheet.cssRules(in: css, viewportWidth: 800)
        #expect(rules.count == 1)
        #expect(rules[0].conditionText == "card style(10px <= --pad <= 24px)")

        let sheet = StyleSheet(css, viewportWidth: 800)
        let node = Node(tag: "p")
        let matchingContainer = ContainerSnapshot(
            names: ["card"],
            width: 300,
            height: 200,
            customProperties: ["--pad": "16px"]
        )
        let tooSmallContainer = ContainerSnapshot(
            names: ["card"],
            width: 300,
            height: 200,
            customProperties: ["--pad": "4px"]
        )
        #expect(sheet.style(for: node, containers: [matchingContainer])["color"] == "green")
        #expect(sheet.style(for: node, containers: [tooSmallContainer])["color"] == nil)
    }
}
