import CSS
import CoreGraphics
import DOM
import Testing

@Suite("Viewport media queries")
struct MediaQueryTests {
    @Test func defaultDisplayPreferences() {
        for feature in ["prefers-reduced-motion", "prefers-reduced-transparency", "prefers-contrast"] {
            #expect(MediaQuery("(\(feature): no-preference)").matches(viewportWidth: 360))
            #expect(MediaQuery("not (\(feature))").matches(viewportWidth: 360))
            #expect(!MediaQuery("not (\(feature): none)").matches(viewportWidth: 360))
        }
        #expect(
            MediaQuery("(prefers-color-scheme) and (prefers-color-scheme: light)").matches(viewportWidth: 360)
        )
        #expect(!MediaQuery("not (prefers-color-scheme: no-preference)").matches(viewportWidth: 360))
        #expect(MediaQuery("(forced-colors: none)").matches(viewportWidth: 360))
        #expect(MediaQuery("not (forced-colors)").matches(viewportWidth: 360))
        #expect(!MediaQuery("not (forced-colors: more)").matches(viewportWidth: 360))
        for value in ["less", "custom", "more"] {
            #expect(MediaQuery("not (prefers-contrast: \(value))").matches(viewportWidth: 360))
        }
        let contrast = MediaQuery(
            "(prefers-contrast) and (prefers-contrast: more) and (forced-colors: none)",
            preferences: .init(increasedContrast: true)
        )
        #expect(contrast.matches(viewportWidth: 360))
    }

    @Test("legacy minimum and maximum width conditions include their boundaries")
    func legacyBounds() {
        #expect(MediaQuery("(min-width: 40em)").matches(viewportWidth: 640))
        #expect(MediaQuery("(max-width: 40rem)").matches(viewportWidth: 640))
        #expect(!MediaQuery("(min-width: 641px)").matches(viewportWidth: 640))
        #expect(!MediaQuery("(max-width: 639px)").matches(viewportWidth: 640))
    }

    @Test("range comparisons and chained ranges preserve inclusive and exclusive bounds")
    func rangeComparisons() {
        #expect(MediaQuery("(width >= 700px)").matches(viewportWidth: 700))
        #expect(!MediaQuery("(width > 700px)").matches(viewportWidth: 700))
        #expect(MediaQuery("(400px <= width <= 700px)").matches(viewportWidth: 700))
        #expect(!MediaQuery("(400px <= width < 700px)").matches(viewportWidth: 700))
        #expect(MediaQuery("(900px > width > 600px)").matches(viewportWidth: 700))
    }

    @Test("comma alternatives, media types, only, not, and intersections are evaluated")
    func alternativesAndOperators() {
        #expect(MediaQuery(" ").matches(viewportWidth: 800))
        #expect(!MediaQuery("print, ").matches(viewportWidth: 800))
        #expect(MediaQuery("print, screen and (width >= 50em)").matches(viewportWidth: 800))
        #expect(!MediaQuery("print, screen and (width > 50em)").matches(viewportWidth: 800))
        #expect(MediaQuery("only screen and (min-width: 1px)").matches(viewportWidth: 800))
        #expect(MediaQuery("not print and (width >= 50em)").matches(viewportWidth: 800))
        #expect(!MediaQuery("not screen and (width >= 50em)").matches(viewportWidth: 800))
    }

    @Test("A desktop pointer retains its capabilities in narrow windows")
    func pointerCapabilities() {
        for width in [180.0, 960.0] {
            #expect(MediaQuery("screen and (hover) and (pointer: fine)").matches(viewportWidth: width))
            #expect(MediaQuery("(any-hover: hover) and (any-pointer)").matches(viewportWidth: width))
            #expect(MediaQuery("not (any-pointer: coarse)").matches(viewportWidth: width))
            #expect(!MediaQuery("(hover: none), (pointer: coarse)").matches(viewportWidth: width))
            #expect(!MediaQuery("not (hover: fine)").matches(viewportWidth: width))
            #expect(
                MediaQuery("(hover: hover) and (width > 200px)").matches(viewportWidth: width)
                    == (width > 200)
            )
        }
    }

    @Test("unknown conditions retain their result through boolean combinations")
    func unknownConditions() {
        #expect(!MediaQuery("(width 500px)").matches(viewportWidth: 800))
        #expect(!MediaQuery("(height >= 1px)").matches(viewportWidth: 800))
        #expect(!MediaQuery("(width >= 1qu)").matches(viewportWidth: 800))
        #expect(MediaQuery("(width 500px) or (min-width: 0)").matches(viewportWidth: 800))
        #expect(!MediaQuery("not (height >= 1px)").matches(viewportWidth: 800))
        #expect(!MediaQuery("not (unknown-feature)").matches(viewportWidth: 800))
        #expect(!MediaQuery("(unknown-feature) and (min-width: 0)").matches(viewportWidth: 800))
        #expect(MediaQuery("not ((unknown-feature) and (max-width: 0))").matches(viewportWidth: 800))
        #expect(!MediaQuery("not ((unknown-feature) and (min-width: 0))").matches(viewportWidth: 800))
        #expect(MediaQuery("probe(value) or (min-width: 0)").matches(viewportWidth: 800))
        #expect(!MediaQuery("not probe(value)").matches(viewportWidth: 800))
        #expect(CSSRule.parseMediaQueries("not (unknown-feature)") == ["not (unknown-feature)"])
        #expect(
            CSSRule.parseMediaQueries("(unknown-feature) or (min-width: 0)")
                == ["(unknown-feature) or (min-width: 0)"]
        )
    }

    @Test("conditions only mix and and or through nested parentheses")
    func conditionOperators() {
        #expect(!MediaQuery("(min-width: 0) and (hover) or (pointer: coarse)").matches(viewportWidth: 800))
        #expect(MediaQuery("((min-width: 0) and (hover)) or (pointer: coarse)").matches(viewportWidth: 800))
        #expect(!MediaQuery("not ((min-width: 0) or (pointer: coarse))").matches(viewportWidth: 800))
    }

    @Test("a true branch applies an at-rule with an unknown sibling")
    func unknownBranchCanBeEliminatedByOr() {
        let node = Node(tag: "div", attributes: ["class": "tile"])
        let sheet = StyleSheet(
            ".tile { color: red } @media (width 500px) or (min-width: 0) { .tile { color: green } }",
            viewportWidth: 320
        )

        #expect(sheet.style(for: sheet.match(node), inheriting: [:])["color"] == "green")
    }

    @Test("deeply nested conditions preserve the innermost feature")
    func nestedConditions() {
        let shallow = String(repeating: "(", count: 8) + "min-width: 0" + String(repeating: ")", count: 8)
        let deep = String(repeating: "(", count: 80) + "min-width: 0" + String(repeating: ")", count: 80)

        #expect(MediaQuery(shallow).matches(viewportWidth: 320))
        #expect(MediaQuery(deep).matches(viewportWidth: 320))
    }

    @Test("stylesheet resize reuses parsed conditions and recalculates matching rules")
    func stylesheetResize() {
        let node = Node(tag: "div", attributes: ["class": "tile"])
        let sheet = StyleSheet(
            ".tile { color: black } @media (30em <= width <= 50rem) { .tile { color: green } }",
            viewportWidth: 400
        )
        let matched = sheet.match(node)

        #expect(sheet.style(for: matched, inheriting: [:])["color"] == "black")
        let resized = sheet.resized(to: 640)
        #expect(resized.mediaChanges(at: 801))
        #expect(resized.style(for: matched, inheriting: [:])["color"] == "green")
        #expect(resized.resized(to: 960).style(for: matched, inheriting: [:])["color"] == "black")
    }

    @Test("width queries resolve absolute lengths and reject percentages")
    func mediaLengthUnits() {
        // 3in = 288px, 300pt = 400px
        #expect(MediaQuery("(min-width: 3in)").matches(viewportWidth: 300))
        #expect(!MediaQuery("(min-width: 300pt)").matches(viewportWidth: 300))
        #expect(MediaQuery("(min-width: 300pt)").matches(viewportWidth: 400))
        #expect(!MediaQuery("(min-width: 50%)").matches(viewportWidth: 400))
    }

    @Test("math functions and negative lengths evaluate in media features and ranges")
    func mediaMathFunctionsAndNegativeLengths() {
        // calc(), min(), max(), clamp() at default 16px root/initial font size
        #expect(MediaQuery("(min-width: calc(100px + 10em))").matches(viewportWidth: 260))
        #expect(!MediaQuery("(min-width: calc(100px + 10em))").matches(viewportWidth: 259))
        #expect(MediaQuery("(max-width: min(300px, 20rem))").matches(viewportWidth: 300))
        #expect(!MediaQuery("(max-width: min(300px, 20rem))").matches(viewportWidth: 301))
        #expect(MediaQuery("(width >= max(200px, 15em))").matches(viewportWidth: 240))
        #expect(!MediaQuery("(width >= max(200px, 15em))").matches(viewportWidth: 239))
        #expect(MediaQuery("(width = clamp(100px, 12em, 300px))").matches(viewportWidth: 192))
        #expect(
            MediaQuery("(calc(100px + 20px) <= width <= max(200px, 18em))").matches(viewportWidth: 250)
        )
        #expect(
            !MediaQuery("(calc(100px + 20px) <= width <= max(200px, 18em))").matches(viewportWidth: 119)
        )
        #expect(
            MediaQuery("(min-height: calc(10rem + 40px))").matches(viewport: CGSize(width: 400, height: 200))
        )

        // Negative lengths are syntactically valid (not unknown).
        #expect(MediaQuery("(min-width: -10px)").matches(viewportWidth: 0))
        #expect(!MediaQuery("(max-width: -1px)").matches(viewportWidth: 0))
        #expect(MediaQuery("not (max-width: -1px)").matches(viewportWidth: 0))
        #expect(MediaQuery("(min-width: calc(10px - 30px))").matches(viewportWidth: 0))
        #expect(!MediaQuery("(max-width: min(-5px, 10px))").matches(viewportWidth: 0))
        #expect(MediaQuery("not (max-width: min(-5px, 10px))").matches(viewportWidth: 0))

        #expect(MediaQuery("(min-width: calc(10px + 10vw))").matches(viewportWidth: 800))

        // Missing viewport height, percentages and non-length math remain unknown.
        for invalid in [
            "(min-width: calc(10px + 50%))",
            "(min-width: min(100px, 50%))",
            "(min-width: clamp(10px, 50%, 100px))",
            "(min-width: calc(10px + 10vh))",
            "(min-width: 10vmin)",
            "(min-width: calc(0))",
            "(min-width: calc(5))",
        ] {
            #expect(!MediaQuery(invalid).matches(viewportWidth: 800), "\(invalid)")
            #expect(!MediaQuery("not \(invalid)").matches(viewportWidth: 800), "not \(invalid)")
        }
    }

    @Test func viewportLengthsUseTheCurrentSizeWhenMatching() {
        let wide = CGSize(width: 720, height: 480)
        let narrow = CGSize(width: 360, height: 480)
        let query = MediaQuery("(min-width: calc(50vw + 240px))")
        #expect(query.matches(viewport: wide))
        #expect(!query.matches(viewport: narrow))
        #expect(MediaQuery("(1vw < width < 120vw)").matches(viewport: narrow))
        #expect(MediaQuery("(height: 100dvh)").matches(viewport: wide))
        #expect(MediaQuery("(width: 100vi)").matches(viewport: narrow))
        #expect(MediaQuery("(min-width: clamp(1px, 10vw, 200px))").matches(viewport: narrow))
        #expect(MediaQuery("(max-height: 100vmin)").matches(viewport: wide))
        #expect(!MediaQuery("(max-height: 100vmin)").matches(viewport: narrow))
        let device = MediaPreferences(deviceWidth: 1440, deviceHeight: 900)
        #expect(MediaQuery("(device-width: 200vw)", preferences: device).matches(viewport: wide))
    }

    @Test("height, orientation, and aspect-ratio queries evaluate against viewport CGSize")
    func heightOrientationAndAspectRatio() {
        let landscape = CGSize(width: 800, height: 600)
        let portrait = CGSize(width: 400, height: 800)
        let square = CGSize(width: 500, height: 500)

        #expect(MediaQuery("(min-height: 600px)").matches(viewport: landscape))
        #expect(!MediaQuery("(min-height: 601px)").matches(viewport: landscape))
        #expect(MediaQuery("(max-height: 600px)").matches(viewport: landscape))
        #expect(MediaQuery("(height: 600px)").matches(viewport: landscape))
        #expect(MediaQuery("(height >= 600px)").matches(viewport: landscape))
        #expect(MediaQuery("(400px <= height <= 900px)").matches(viewport: landscape))
        #expect(!MediaQuery("(400px <= height <= 900px)").matches(viewport: CGSize(width: 800, height: 300)))

        #expect(MediaQuery("(orientation: landscape)").matches(viewport: landscape))
        #expect(!MediaQuery("(orientation: portrait)").matches(viewport: landscape))
        #expect(MediaQuery("(orientation: portrait)").matches(viewport: portrait))
        #expect(MediaQuery("(orientation: portrait)").matches(viewport: square))
        #expect(!MediaQuery("(orientation: landscape)").matches(viewport: square))

        #expect(MediaQuery("(aspect-ratio: 4/3)").matches(viewport: landscape))
        #expect(MediaQuery("(min-aspect-ratio: 4 / 3)").matches(viewport: landscape))
        #expect(!MediaQuery("(min-aspect-ratio: 16/9)").matches(viewport: landscape))
        #expect(MediaQuery("(max-aspect-ratio: 16 / 9)").matches(viewport: landscape))
        #expect(MediaQuery("(1 / 1 <= aspect-ratio <= 16 / 9)").matches(viewport: landscape))
        #expect(!MediaQuery("(1 / 1 <= aspect-ratio <= 16 / 9)").matches(viewport: portrait))

        let node = Node(tag: "div", attributes: ["class": "panel"])
        let sheet = StyleSheet(
            """
            .panel { color: black; }
            @media (min-height: 500px) and (orientation: landscape) { .panel { color: green; } }
            """,
            viewport: landscape
        )
        #expect(sheet.style(for: node)["color"] == "green")
        #expect(sheet.mediaChanges(at: CGSize(width: 800, height: 400)))
        #expect(sheet.resized(to: CGSize(width: 800, height: 400)).style(for: node)["color"] == "black")
        #expect(sheet.resized(to: portrait).style(for: node)["color"] == "black")
    }

    @Test func displayFeaturesFollowTheScaleAndScripting() {
        let sharp = MediaPreferences().updated(fullscreen: false, scale: 2, scripting: false)
        for query in [
            "(resolution: 2dppx)", "(min-resolution: 192dpi)", "(1x < resolution <= 2x)", "(resolution)",
            "(-webkit-min-device-pixel-ratio: 1.5)", "(-webkit-device-pixel-ratio: 2)", "(scripting: none)",
            "not (scripting)", "(color-gamut: srgb)", "(inverted-colors: none)", "(update: fast)",
            "(overflow-block: scroll)", "(overflow-inline)", "(dynamic-range: standard)",
        ] {
            #expect(MediaQuery(query, preferences: sharp).matches(viewportWidth: 360), "\(query)")
        }
        for query in [
            "(max-resolution: 1dppx)", "(-webkit-max-device-pixel-ratio: 1)", "(scripting)",
            "(inverted-colors)",
            "(resolution: 2)", "not (resolution: 2)", "not (update: often)",
        ] {
            #expect(!MediaQuery(query, preferences: sharp).matches(viewportWidth: 360), "\(query)")
        }
        #expect(MediaQuery("(resolution: 1x) and (scripting: enabled)").matches(viewportWidth: 360))
    }

    @Test func deviceCapabilityFeaturesAndUnknownQueryLists() {
        let viewport = CGSize(width: 800, height: 600)
        #expect(MediaQuery("all and (min-color: 0)").matches(viewport: viewport))
        #expect(!MediaQuery("not all and (min-color: 0)").matches(viewport: viewport))
        #expect(MediaQuery("only all and (min-color: 0)").matches(viewport: viewport))
        #expect(MediaQuery("(color)").matches(viewport: viewport))
        #expect(MediaQuery("(color = 8)").matches(viewport: viewport))
        #expect(MediaQuery("(1 <= color <= 16)").matches(viewport: viewport))
        #expect(!MediaQuery("(monochrome)").matches(viewport: viewport))
        #expect(!MediaQuery("(color-index)").matches(viewport: viewport))
        #expect(MediaQuery("(min-color: 1), (min-monochrome: 1)").matches(viewport: viewport))
        #expect(!MediaQuery("(max-color: 0) and (max-monochrome: 0)").matches(viewport: viewport))
        #expect(MediaQuery("all and (min-color: 0) and (min-monochrome: 0)").matches(viewport: viewport))
        #expect(
            MediaQuery("not all and (min-color: 1), not all and (min-monochrome: 1)")
                .matches(viewport: viewport)
        )
        #expect(MediaQuery("(grid: 0)").matches(viewport: viewport))
        #expect(!MediaQuery("(grid)").matches(viewport: viewport))
        #expect(!MediaQuery("(grid: 2)").matches(viewport: viewport))
        #expect(MediaQuery("(scan) and (scan: progressive)").matches(viewport: viewport))
        #expect(!MediaQuery("(scan: interlace)").matches(viewport: viewport))
        #expect(!MediaQuery("(min-color: -1)").matches(viewport: viewport))
        #expect(!MediaQuery("(color: 1.5)").matches(viewport: viewport))

        // Unknown features evaluate to unknown, while a valid matching branch in a list still matches.
        #expect(!MediaQuery("(unknown-feature)").matches(viewport: viewport))
        #expect(!MediaQuery("not all and (unknown-feature)").matches(viewport: viewport))
        #expect(!MediaQuery("only all and (unknown-feature)").matches(viewport: viewport))
        #expect(MediaQuery("(unknown-feature), all").matches(viewport: viewport))
        #expect(MediaQuery("all, not all and (unknown-feature)").matches(viewport: viewport))
        #expect(!MediaQuery("all and color").matches(viewport: viewport))
        #expect(!MediaQuery("all and min-color: 0").matches(viewport: viewport))

        // Device dimensions evaluate against MediaPreferences, falling back to viewport when unset.
        let device = MediaPreferences(deviceWidth: 1440, deviceHeight: 900)
        #expect(MediaQuery("(device-width)", preferences: device).matches(viewport: viewport))
        #expect(MediaQuery("(device-width: 1440px)", preferences: device).matches(viewport: viewport))
        #expect(!MediaQuery("(device-width: 800px)", preferences: device).matches(viewport: viewport))
        #expect(MediaQuery("(min-device-width: 1200px)", preferences: device).matches(viewport: viewport))
        #expect(MediaQuery("(max-device-width: 1440px)", preferences: device).matches(viewport: viewport))
        #expect(
            MediaQuery("(1000px <= device-width <= 1500px)", preferences: device).matches(viewport: viewport)
        )
        #expect(MediaQuery("(device-height)", preferences: device).matches(viewport: viewport))
        #expect(MediaQuery("(device-height: 900px)", preferences: device).matches(viewport: viewport))
        #expect(
            MediaQuery("(800px < device-height < 1000px)", preferences: device).matches(viewport: viewport)
        )
        #expect(MediaQuery("(device-aspect-ratio)", preferences: device).matches(viewport: viewport))
        #expect(MediaQuery("(device-aspect-ratio: 16/10)", preferences: device).matches(viewport: viewport))
        #expect(
            MediaQuery("(min-device-aspect-ratio: 3/2)", preferences: device).matches(viewport: viewport)
        )
        #expect(
            MediaQuery("(max-device-aspect-ratio: 16/9)", preferences: device).matches(viewport: viewport)
        )
        #expect(
            MediaQuery("(4/3 < device-aspect-ratio < 16/9)", preferences: device).matches(viewport: viewport)
        )
        #expect(!MediaQuery("(device-aspect-ratio: 4/3)", preferences: device).matches(viewport: viewport))
        #expect(
            MediaQuery("(width: 800px) and (device-width: 1440px)", preferences: device).matches(
                viewport: viewport
            )
        )
        // Unset device dimensions fall back to the viewport size.
        #expect(MediaQuery("(device-width: 800px)").matches(viewport: viewport))
        #expect(MediaQuery("(device-height: 600px)").matches(viewport: viewport))
        #expect(MediaQuery("(device-aspect-ratio: 4/3)").matches(viewport: viewport))
        let zeroDevice = MediaPreferences(deviceWidth: 0, deviceHeight: 0)
        #expect(!MediaQuery("(device-width)", preferences: zeroDevice).matches(viewport: viewport))
        #expect(!MediaQuery("(device-aspect-ratio)", preferences: zeroDevice).matches(viewport: viewport))
    }
}
