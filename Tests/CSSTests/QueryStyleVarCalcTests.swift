import CoreGraphics
import DOM
import Testing

@testable import CSS

@Suite("@container style() var()/keywords/computed equality & CSS Values 4 calc() in queries")
struct QueryStyleVarCalcTests {
    private func matchContainer(
        _ query: String,
        containers: [ContainerSnapshot],
        rootFontSize: Double = 16
    ) -> Bool {
        guard let parsed = ContainerQuery(query) else { return false }
        return parsed.matches(in: containers, rootFontSize: rootFontSize)
    }

    private func matchContainer(
        _ query: String,
        properties: [String: String],
        width: Double? = nil,
        height: Double? = nil,
        fontSize: Double = 16,
        rootFontSize: Double = 16
    ) -> Bool {
        matchContainer(
            query,
            containers: [
                ContainerSnapshot(
                    names: [],
                    width: width,
                    height: height,
                    fontSize: fontSize,
                    customProperties: properties
                )
            ],
            rootFontSize: rootFontSize
        )
    }

    @Test func expandsVarReferencesWithFallbacksAndCycleProtectionInStyleEquality() {
        // RHS var() substitution
        #expect(matchContainer("style(--a: var(--b))", properties: ["--a": "dark", "--b": "dark"]))
        #expect(!matchContainer("style(--a: var(--b))", properties: ["--a": "dark", "--b": "light"]))
        #expect(matchContainer("style(--a: var(--missing, dark))", properties: ["--a": "dark"]))
        #expect(!matchContainer("style(--a: var(--missing))", properties: ["--a": "dark"]))
        #expect(!matchContainer("style(--a: var(--missing))", properties: [:]))

        // LHS var() substitution (including chained and fallback)
        #expect(matchContainer("style(--a: dark)", properties: ["--a": "var(--b)", "--b": "dark"]))
        #expect(
            matchContainer(
                "style(--a: fallback-val)",
                properties: ["--a": "var(--missing, fallback-val)"]
            )
        )
        #expect(
            matchContainer(
                "style(--a: var(--c))",
                properties: ["--a": "var(--b)", "--b": "token", "--c": "token"]
            )
        )

        // Nested and partial var() expressions
        #expect(
            matchContainer(
                "style(--border: 1px solid var(--accent))",
                properties: ["--border": "1px solid blue", "--accent": "blue"]
            )
        )
        #expect(
            matchContainer(
                "style(--sum: calc(var(--base) + 4px))",
                properties: ["--sum": "20px", "--base": "16px"]
            )
        )

        // Cyclic custom properties fail substitution (act as unset / guaranteed-invalid)
        let cyclic = ["--a": "var(--b)", "--b": "var(--a)"]
        #expect(!matchContainer("style(--a)", properties: cyclic))
        #expect(!matchContainer("style(--a: var(--b))", properties: cyclic))
        #expect(matchContainer("style(--a: initial)", properties: cyclic))
    }

    @Test func handlesCSSWideKeywordsForCustomPropertiesInStyleQueries() {
        // Single container (no parent): unset custom property matches initial, unset, and inherit
        #expect(matchContainer("style(--unset: initial)", properties: [:]))
        #expect(matchContainer("style(--unset: unset)", properties: [:]))
        #expect(matchContainer("style(--unset: inherit)", properties: [:]))
        #expect(!matchContainer("style(not (--unset: initial))", properties: [:]))

        // Defined custom property does not match initial (or unset/inherit with no parent)
        #expect(!matchContainer("style(--set: initial)", properties: ["--set": "dark"]))
        #expect(!matchContainer("style(--set: unset)", properties: ["--set": "dark"]))
        #expect(!matchContainer("style(--set: inherit)", properties: ["--set": "dark"]))
        #expect(matchContainer("style(not (--set: initial))", properties: ["--set": "dark"]))

        // With parent container: inherit/unset compare against parent value, initial still checks unset
        let parent = ContainerSnapshot(
            names: ["outer"],
            width: 500,
            height: 400,
            customProperties: ["--theme": "dark", "--size": "16px"]
        )
        let childSame = ContainerSnapshot(
            names: ["inner"],
            width: 300,
            height: 200,
            customProperties: ["--theme": "dark", "--size": "1em"]
        )
        let childDifferent = ContainerSnapshot(
            names: ["inner"],
            width: 300,
            height: 200,
            customProperties: ["--theme": "light", "--size": "24px"]
        )

        #expect(!matchContainer("style(--theme: initial)", containers: [childSame, parent]))
        #expect(matchContainer("style(--theme: inherit)", containers: [childSame, parent]))
        #expect(matchContainer("style(--theme: unset)", containers: [childSame, parent]))
        #expect(matchContainer("style(--size: inherit)", containers: [childSame, parent]))
        #expect(!matchContainer("style(--theme: inherit)", containers: [childDifferent, parent]))
        #expect(!matchContainer("style(--theme: unset)", containers: [childDifferent, parent]))
        #expect(matchContainer("style(--missing: inherit)", containers: [childDifferent, parent]))
    }

    @Test func comparesComputedNumericValuesAndNormalizedTokensInStyleEquality() {
        // Lengths (em, rem, in, px, calc)
        #expect(matchContainer("style(--gap: 96px)", properties: ["--gap": "1in"]))
        #expect(matchContainer("style(--gap: 2em)", properties: ["--gap": "40px"], fontSize: 20))
        #expect(!matchContainer("style(--gap: 2em)", properties: ["--gap": "40px"], fontSize: 16))
        #expect(matchContainer("style(--gap: 2rem)", properties: ["--gap": "20px"], rootFontSize: 10))
        #expect(matchContainer("style(--gap: calc(10px + 6px))", properties: ["--gap": "1em"], fontSize: 16))

        // Numbers, percentages, angles
        #expect(matchContainer("style(--n: 1.5)", properties: ["--n": "01.50"]))
        #expect(matchContainer("style(--n: calc(1 + 2))", properties: ["--n": "3"]))
        #expect(matchContainer("style(--pct: 50%)", properties: ["--pct": "calc(25% * 2)"]))
        #expect(matchContainer("style(--rot: 90deg)", properties: ["--rot": "0.25turn"]))
        #expect(matchContainer("style(--rot: 100grad)", properties: ["--rot": "90deg"]))

        // Incompatible numeric types are not equal
        #expect(!matchContainer("style(--x: 10%)", properties: ["--x": "10px"]))
        #expect(!matchContainer("style(--x: 0px)", properties: ["--x": "0"]))
        #expect(!matchContainer("style(--x: 90deg)", properties: ["--x": "90"]))

        // Non-numeric token equality collapses unquoted whitespace, preserves case and quoted whitespace
        #expect(
            matchContainer("style(--phrase: black and white)", properties: ["--phrase": "black   and  white"])
        )
        #expect(!matchContainer("style(--Theme: dark)", properties: ["--Theme": "Dark"]))
        #expect(matchContainer("style(--label: \"a   b\")", properties: ["--label": "\"a   b\""]))
        #expect(!matchContainer("style(--label: \"a b\")", properties: ["--label": "\"a   b\""]))
    }

    @Test func evaluatesCalcAndMathFunctionsInMediaAndContainerRatios() {
        let wide = CGSize(width: 1600, height: 900)
        let standard = CGSize(width: 800, height: 600)

        // Standalone calc(16 / 9) and two-sided calc(...) / calc(...)
        #expect(MediaQuery("(aspect-ratio: calc(16 / 9))").matches(viewport: wide))
        #expect(!MediaQuery("(aspect-ratio: calc(16 / 9))").matches(viewport: standard))
        #expect(MediaQuery("(aspect-ratio: calc(8 * 2) / calc(3 * 3))").matches(viewport: wide))
        #expect(MediaQuery("(min-aspect-ratio: calc(4 / 3))").matches(viewport: wide))
        #expect(MediaQuery("(max-aspect-ratio: calc(16 / 9))").matches(viewport: standard))
        #expect(
            MediaQuery("(calc(4 / 3) <= aspect-ratio <= calc(8 * 2) / calc(3 * 3))").matches(viewport: wide)
        )
        #expect(MediaQuery("(aspect-ratio: max(4, 16) / min(9, 12))").matches(viewport: wide))

        // Invalid calc ratios yield unknown (so `not` stays false)
        for invalid in [
            "(aspect-ratio: calc(-16 / 9))",
            "(aspect-ratio: calc(-4) / 3)",
            "(aspect-ratio: 4 / calc(-3))",
            "(aspect-ratio: calc(0))",
            "(aspect-ratio: calc(0) / calc(0))",
            "(aspect-ratio: calc(16px) / 9)",
        ] {
            #expect(!MediaQuery(invalid).matches(viewport: wide), "\(invalid)")
            #expect(!MediaQuery("not \(invalid)").matches(viewport: wide), "not \(invalid)")
        }

        // Container query aspect-ratio shares parseMediaRatio
        let wideContainer = ContainerSnapshot(names: ["box"], width: 1600, height: 900)
        let squareContainer = ContainerSnapshot(names: ["box"], width: 500, height: 500)
        #expect(matchContainer("box (aspect-ratio: calc(16 / 9))", containers: [wideContainer]))
        #expect(!matchContainer("box (aspect-ratio: calc(16 / 9))", containers: [squareContainer]))
        #expect(
            matchContainer("box (aspect-ratio >= calc(8 * 2) / calc(3 * 3))", containers: [wideContainer])
        )
        #expect(
            matchContainer(
                "box (calc(1 / 1) < aspect-ratio <= calc(16 / 9))",
                containers: [wideContainer]
            )
        )
    }

    @Test func evaluatesCalcAndMathFunctionsInMediaResolutionsAndIntegers() {
        let retina = MediaPreferences().updated(fullscreen: false, scale: 2, scripting: true)

        // Resolution math (<resolution> and -webkit-device-pixel-ratio <number>)
        #expect(
            MediaQuery("(resolution: calc(1dppx + 1dppx))", preferences: retina).matches(viewportWidth: 400)
        )
        #expect(
            MediaQuery("(resolution: calc(1dppx + 96dpi))", preferences: retina).matches(viewportWidth: 400)
        )
        #expect(
            MediaQuery("(min-resolution: calc(96dpi * 2))", preferences: retina).matches(viewportWidth: 400)
        )
        #expect(
            MediaQuery("(max-resolution: min(3x, 192dpi))", preferences: retina).matches(viewportWidth: 400)
        )
        #expect(
            MediaQuery("(calc(0.5dppx * 2) < resolution <= calc(192dpi))", preferences: retina)
                .matches(viewportWidth: 400)
        )
        #expect(
            MediaQuery("(-webkit-device-pixel-ratio: calc(1 + 1))", preferences: retina)
                .matches(viewportWidth: 400)
        )
        #expect(
            MediaQuery("(-webkit-min-device-pixel-ratio: calc(3 / 2))", preferences: retina)
                .matches(viewportWidth: 400)
        )

        // Invalid resolution math -> unknown
        for invalid in [
            "(resolution: calc(2))",
            "(resolution: calc(-2dppx))",
            "(resolution: calc(2px))",
            "(-webkit-device-pixel-ratio: calc(-1))",
            "(-webkit-device-pixel-ratio: calc(2dppx))",
        ] {
            #expect(!MediaQuery(invalid, preferences: retina).matches(viewportWidth: 400), "\(invalid)")
            #expect(
                !MediaQuery("not \(invalid)", preferences: retina).matches(viewportWidth: 400),
                "not \(invalid)"
            )
        }

        // Media integer math (CSS Values 4 §10.10 half-towards-+∞ rounding, rejecting negative)
        #expect(MediaQuery("(color: calc(4 + 4))").matches(viewportWidth: 400))
        #expect(MediaQuery("(color: calc(15 / 2))").matches(viewportWidth: 400))  // 7.5 -> 8
        #expect(!MediaQuery("(color: calc(17 / 2))").matches(viewportWidth: 400))  // 8.5 -> 9
        #expect(MediaQuery("(min-color: max(4, 8))").matches(viewportWidth: 400))
        #expect(MediaQuery("(calc(1 + 1) <= color <= calc(4 * 4))").matches(viewportWidth: 400))
        #expect(MediaQuery("(grid: calc(1 - 1))").matches(viewportWidth: 400))
        #expect(MediaQuery("(monochrome: calc(-0.5))").matches(viewportWidth: 400))  // -0.5 rounds to 0

        // Negative rounded integers or non-number math -> unknown
        for invalid in [
            "(min-color: calc(2 - 5))",
            "(color: calc(-0.6))",
            "(color: calc(8px))",
            "(grid: calc(1 + 1))",
        ] {
            #expect(!MediaQuery(invalid).matches(viewportWidth: 400), "\(invalid)")
            #expect(!MediaQuery("not \(invalid)").matches(viewportWidth: 400), "not \(invalid)")
        }
    }
}
